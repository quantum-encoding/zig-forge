//! A bare-metal test image: finds the xHCI controller, runs the stack on it, and prints every
//! event on the serial port, where tools/qemu_test.py reads them. When a disk appears it is
//! read, written and read again, and a network card gets its frames back. Between events the CPU sleeps until the controller interrupts.

const std = @import("std");
const builtin = @import("builtin");
const usb = @import("zig_usb");
const arch = switch (builtin.cpu.arch) {
    .x86_64 => @import("x86_64.zig"),
    .aarch64 => @import("aarch64.zig"),
    else => @compileError("no image for this architecture"),
};

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch "(line too long)\n";
    for (text) |c| {
        if (c == '\n') arch.putByte('\r');
        arch.putByte(c);
    }
}

pub const panic = std.debug.FullPanic(struct {
    fn call(msg: []const u8, at: ?usize) noreturn {
        print("PANIC: {s} at {x}\n", .{ msg, at orelse 0 });
        arch.halt();
    }
}.call);

// ---- the platform ----

const page = 4096;
const pages = 2048;
var pool: [pages * page]u8 align(65536) = undefined;
var taken: std.StaticBitSet(pages) = .empty;
var heap: [512 * 1024]u8 = undefined;

/// Whole pages, aligned to the size rounded up to a power of two, so a block of up to 64 KiB
/// never crosses a 64 KiB boundary.
fn dmaAlloc(_: *anyopaque, len: usize, _: usize) ?usb.Dma {
    const n = (len + page - 1) / page;
    const step = std.math.ceilPowerOfTwo(usize, n) catch return null;
    var at: usize = 0;
    next: while (at + n <= pages) : (at += step) {
        for (at..at + n) |i| if (taken.isSet(i)) continue :next;
        for (at..at + n) |i| taken.set(i);
        const bytes = pool[at * page ..][0 .. n * page];
        @memset(bytes, 0);
        return .{ .bytes = bytes, .phys = @intFromPtr(bytes.ptr) };
    }
    return null;
}

fn dmaFree(_: *anyopaque, mem: usb.Dma) void {
    const at = (@intFromPtr(mem.bytes.ptr) - @intFromPtr(&pool)) / page;
    for (at..at + (mem.bytes.len + page - 1) / page) |i| taken.unset(i);
}

fn nowNs(_: *anyopaque) u64 {
    return arch.nowNs();
}
fn relax(_: *anyopaque) void {
    arch.relax();
}

var nothing: u8 = 0;
const platform: usb.Platform = .{ .ctx = &nothing, .vtable = &.{ .dmaAlloc = dmaAlloc, .dmaFree = dmaFree, .nowNs = nowNs, .relax = relax } };

// ---- PCI ----

const Function = struct {
    slot: u8,

    fn read(self: Function, offset: u8) u32 {
        return arch.configRead(0, self.slot, 0, offset);
    }
    fn write(self: Function, offset: u8, v: u32) void {
        arch.configWrite(0, self.slot, 0, offset, v);
    }

    /// Class 0C, subclass 03, interface 30.
    fn find() ?Function {
        for (0..32) |slot| {
            const f: Function = .{ .slot = @intCast(slot) };
            if (f.read(0) != 0xffffffff and f.read(8) >> 8 == 0x0c0330) return f;
        }
        return null;
    }

    fn start(self: Function) usb.Mmio {
        self.write(4, self.read(4) & ~@as(u32, 7));
        const low = self.read(0x10);
        const wide = low >> 1 & 3 == 2;
        self.write(0x10, 0xffffffff);
        const size: u32 = ~(self.read(0x10) & 0xfffffff0) +% 1;
        self.write(0x10, low);
        if (arch.bar_window) |at| {
            self.write(0x10, @intCast(at));
            if (wide) self.write(0x14, 0);
        }
        const base = @as(u64, if (wide) self.read(0x14) else 0) << 32 | (self.read(0x10) & 0xfffffff0);
        self.write(4, self.read(4) | 6); // memory, bus master
        self.routeInterrupt(base);
        return .direct(base, size);
    }

    fn routeInterrupt(self: Function, base: u64) void {
        var at: u8 = @truncate(self.read(0x34) & 0xfc);
        var steps: usize = 0;
        while (at != 0 and steps < 48) : (steps += 1) {
            const head = self.read(at);
            if (head & 0xff == 0x11) { // MSI-X: first table entry, table in BAR 0
                const table = self.read(at + 4);
                if (table & 7 != 0) return;
                const entry: [*]volatile u32 = @ptrFromInt(base + (table & 0xfffffff8));
                entry[0] = @truncate(arch.msi_address);
                entry[1] = @intCast(arch.msi_address >> 32);
                entry[2] = arch.msi_data;
                entry[3] = 0;
                self.write(at, head | 1 << 31);
                return print("interrupt: MSI-X\n", .{});
            }
            if (head & 0xff == 0x05) { // MSI, 64-bit form
                self.write(at + 4, @truncate(arch.msi_address));
                self.write(at + 8, @intCast(arch.msi_address >> 32));
                self.write(at + (if (head >> 23 & 1 != 0) @as(u8, 12) else 8), arch.msi_data);
                self.write(at, head & ~@as(u32, 7 << 20) | 1 << 16);
                return print("interrupt: MSI\n", .{});
            }
            at = @truncate(head >> 8 & 0xfc);
        }
    }
};

// ---- the disk exercise ----

const Exercise = struct {
    active: bool = false,
    disk: u8 = 0,
    info: usb.storage.DiskInfo = undefined,
    step: enum { read, write, flush, verify, bad } = .read,
    at: u64 = 0,
    request: usb.DiskRequest = .{ .op = .read },
    hash: std.crypto.hash.sha2.Sha256 = .init(.{}),
    buffer: usb.Dma = undefined,

    /// The whole disk is read in uneven pieces and its hash printed; then the first 192 KiB,
    /// each byte inverted, are written to the last 192 KiB and flushed; then the disk is read again.
    const window = 192 * 1024;

    fn begin(self: *Exercise, info: usb.storage.DiskInfo) void {
        self.* = .{ .active = true, .disk = info.disk, .info = info, .buffer = self.buffer };
        self.next();
    }

    fn count(self: *const Exercise) u32 {
        const most: u64 = window / self.info.block_size;
        return @intCast(@min(most - self.at % 7, self.info.blocks - self.at));
    }

    fn submit(self: *Exercise, op: usb.storage.Operation, lba: u64, blocks: u32) void {
        self.request = .{ .op = op, .lba = lba, .blocks = blocks, .buffer = self.buffer.phys, .done = done };
        host.submitDisk(self.disk, &self.request) catch |e| {
            print("disk {d}: refused {t}\n", .{ self.disk, e });
            self.active = false;
        };
    }

    fn next(self: *Exercise) void {
        const blocks = self.info.blocks;
        const n: u32 = window / self.info.block_size;
        switch (self.step) {
            .read, .verify => self.submit(.read, self.at, self.count()),
            .bad => self.submit(.read, 0, n),
            .write => self.submit(.write, blocks - n, n),
            .flush => self.submit(.flush, 0, 0),
        }
    }

    fn done(r: *usb.DiskRequest) void {
        const self: *Exercise = @alignCast(@fieldParentPtr("request", r));
        if (r.result != .ok) {
            print("disk {d}: {t} at block {d}: {t}\n", .{ self.disk, r.op, r.lba + r.completed, r.result });
            self.active = false;
            return;
        }
        switch (self.step) {
            .read, .verify => {
                self.hash.update(self.buffer.bytes[0 .. r.blocks * self.info.block_size]);
                self.at += r.blocks;
                if (self.at == self.info.blocks) {
                    var digest: [32]u8 = undefined;
                    self.hash.final(&digest);
                    print("disk {d}: sha256 {x}\n", .{ self.disk, &digest });
                    self.hash = .init(.{});
                    self.at = 0;
                    if (self.step == .verify or self.info.write_protected) {
                        self.active = false;
                        return print("disk {d}: done\n", .{self.disk});
                    }
                    self.step = .bad;
                }
            },
            .bad => {
                for (self.buffer.bytes[0..window]) |*b| b.* = ~b.*;
                self.step = .write;
            },
            .write => self.step = .flush,
            .flush => self.step = .verify,
        }
        self.next();
    }
};

var exercise: Exercise = .{};

/// What has the test's own Ethernet type goes back to who sent it.
fn echo(card: u8, bytes: []const u8) void {
    var buf: [1518]u8 = undefined;
    const frame = buf[0..bytes.len];
    @memcpy(frame, bytes);
    if (std.mem.readInt(u16, frame[12..14], .big) != 0x88b5) return;
    std.mem.swap([6]u8, frame[0..6], frame[6..12]);
    host.sendFrame(card, frame) catch |e| print("card {d}: {t}\n", .{ card, e });
}
var host: usb.Host = undefined;

fn onEvent(_: *anyopaque, e: usb.Event) void {
    switch (e) {
        .attached => |d| print("+ {x:0>4}:{x:0>4} port {d} route {x} {t} {s}\n", .{ d.vendor, d.product, d.root_port, d.route, d.speed, d.name }),
        .detached => print("-\n", .{}),
        .refused => |r| print("refused port {d} route {x}: {t}\n", .{ r.root_port, r.route, r.why }),
        .input_added => |i| print("input: device {d}{s}{s}\n", .{ i.device, if (i.keyboard) " keyboard" else "", if (i.pointer) " pointer" else "" }),
        .key => |k| {
            print("key {x} {s}\n", .{ k.usage, if (k.down) "down" else "up" });
            if (k.usage == 0x70039 and k.down) host.setLeds(k.source, .{ .caps_lock = true });
        },
        .pointer => |p| if (p.absolute) |a| {
            print("at {d},{d} of {d},{d} buttons {x} wheel {d}\n", .{ a.x, a.y, a.max_x, a.max_y, p.buttons, p.wheel });
        } else print("move {d},{d} buttons {x} wheel {d}\n", .{ p.dx, p.dy, p.buttons, p.wheel }),
        .disk_added => |d| {
            print("disk {d}: {d} x {d}{s} {s} {s}\n", .{ d.disk, d.blocks, d.block_size, if (d.write_protected) " ro" else "", d.vendor[0..d.vendor_len], d.product[0..d.product_len] });
            if (!exercise.active) exercise.begin(d);
        },
        .disk_removed => |d| print("disk {d} gone\n", .{d.disk}),
        .network_added => |n| print("card {d}: {x}\n", .{ n.card, &n.address }),
        .network_frame => |f| echo(f.card, f.bytes),
        .network_link => |l| print("card {d}: link {s}\n", .{ l.card, if (l.up) "up" else "down" }),
        .network_ready => {},
        .network_removed => |n| print("card {d} gone\n", .{n.card}),
        .controller_restarted => print("restarted\n", .{}),
        .controller_failed => print("failed\n", .{}),
    }
}

export fn kmain() noreturn {
    arch.init();
    run() catch |e| print("PANIC: {t}\n", .{e});
    arch.halt();
}

fn run() !void {
    const function = Function.find() orelse return error.NoController;
    const mmio = function.start();
    var fixed: std.heap.FixedBufferAllocator = .init(&heap);
    const gpa = fixed.allocator();
    var controller: usb.xhci.Controller = try .init(gpa, platform, mmio, .{});
    exercise.buffer = try platform.dmaAlloc(Exercise.window, page);
    host = try .init(gpa, platform, controller.controller(), .{ .ctx = &nothing, .call = onEvent }, .{ .max_networks = 1, .rndis_first = @import("options").rndis_first });
    print("ready: {d} ports, {d} slots\n", .{ controller.ports, controller.slots });
    var idle = false;
    while (true) {
        const seen = @as(*volatile u32, &arch.interrupt_count).*;
        if (host.poll() != null) {
            idle = false;
            arch.relax();
            continue;
        }
        if (!idle and !exercise.active) {
            print("idle\n", .{});
            idle = true;
        }
        // Nothing left to time: only the controller's interrupt can bring news.
        arch.sleep(seen);
    }
}
