//! A second xHCI controller for the tests, written from the specification during the audit and
//! independent of `xhci_model.zig`. It works a packet at a time and is strict where the other is
//! not: data toggles are kept on both sides, each 32-bit register write takes effect by itself,
//! a transfer is seen half done, commands take time and can be aborted in the middle, and every
//! access must fall in memory the driver holds at that moment.
//!
//! `World` puts honest and hostile devices on it, plugs and pulls them, uses the disks, and
//! checks what must always hold (`src/test_adversary.zig`, `zig build adversary`).

const std = @import("std");
const usb = @import("../root.zig");
const devices = @import("adversary_devices.zig");
const Dev = devices.Dev;
pub const Device = Dev;
const Temper = devices.Temper;
const Trb = usb.xhci.Trb;
const canary = devices.canary;

pub const Memory = struct {
    gpa: std.mem.Allocator,
    blocks: std.ArrayList(Block) = .empty,
    /// Which block each 64 KiB of bus address belongs to.
    chunks: std.ArrayList(u32) = .empty,
    now: u64 = 5_000_000_000,
    live: usize = 0,
    r: ?std.Random = null,
    /// One allocation in this many fails; 0 for none.
    fail_one_in: u32 = 0,
    /// The next allocations succeed this often, then one fails.
    fail_after: ?usize = null,

    // Above 4 GiB, so an address that loses its high half points at nothing.
    const base: u64 = 0x7_0000_0000;
    const Block = struct { bytes: []align(4096) u8, phys: u64, live: bool };

    pub fn platform(self: *Memory) usb.Platform {
        return .{ .ctx = self, .vtable = &.{ .dmaAlloc = alloc, .dmaFree = free, .nowNs = nowNs, .relax = relax } };
    }

    pub fn deinit(self: *Memory) void {
        for (self.blocks.items) |b| if (b.live) self.gpa.free(b.bytes);
        self.blocks.deinit(self.gpa);
        self.chunks.deinit(self.gpa);
    }

    fn alloc(ctx: *anyopaque, len: usize, _: usize) ?usb.Dma {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        if (self.fail_one_in != 0) if (self.r) |r| if (r.uintLessThan(u32, self.fail_one_in) == 0) return null;
        if (self.fail_after) |*n| {
            if (n.* == 0) {
                self.fail_after = null;
                return null;
            }
            n.* -= 1;
        }
        const bytes = self.gpa.alignedAlloc(u8, .fromByteUnits(4096), len) catch return null;
        @memset(bytes, 0);
        const phys = base + self.chunks.items.len * 65536;
        for (0..len / 65536 + 1) |_| self.chunks.append(self.gpa, @intCast(self.blocks.items.len)) catch @panic("oom");
        self.blocks.append(self.gpa, .{ .bytes = bytes, .phys = phys, .live = true }) catch @panic("oom");
        self.live += 1;
        return .{ .bytes = bytes, .phys = phys };
    }

    fn free(ctx: *anyopaque, mem: usb.Dma) void {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        const b = self.find(mem.phys) orelse @panic("dmaFree of memory that was never given out");
        if (!b.live or b.phys != mem.phys or b.bytes.ptr != mem.bytes.ptr) @panic("dmaFree twice, or of something else");
        b.live = false;
        self.live -= 1;
        self.gpa.free(b.bytes);
    }

    fn find(self: *Memory, phys: u64) ?*Block {
        if (phys < base) return null;
        const c = (phys - base) / 65536;
        if (c >= self.chunks.items.len) return null;
        return &self.blocks.items[self.chunks.items[@intCast(c)]];
    }

    pub fn at(self: *Memory, phys: u64, len: usize) []u8 {
        const b = self.find(phys) orelse std.debug.panic("DMA to 0x{x}: nobody's memory", .{phys});
        if (!b.live) std.debug.panic("DMA to 0x{x}: memory already given back", .{phys});
        if (phys + len > b.phys + b.bytes.len) std.debug.panic("DMA to 0x{x}+{d}: past the end", .{ phys, len });
        return b.bytes[@intCast(phys - b.phys)..][0..len];
    }

    fn nowNs(ctx: *anyopaque) u64 {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        return self.now;
    }

    fn relax(ctx: *anyopaque) void {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        self.now += 200_000;
    }
};

const op = 0x80;
const portsc = op + 0x400;
const runtime = 0x2000;
const doorbells = 0x3000;
const window = 0x4000;
pub const port_count = 6;
/// The first SuperSpeed port.
pub const first_super = 5;
const slot_count = 32;

const State = enum(u3) { disabled = 0, running = 1, halted = 2, stopped = 3, broken = 4 };

const Pipe = struct {
    state: State = .disabled,
    dequeue: u64 = 0,
    cycle: u32 = 0,
    mps: u32 = 0,
    kind: u32 = 0,
    toggle: u1 = 0,
    rung: bool = false,
    // The transfer descriptor under way.
    n: usize = 0,
    trbs: [40]Trb = undefined,
    at: [40]u64 = undefined,
    after: u64 = 0,
    after_cycle: u32 = 0,
    total: usize = 0,
    moved: usize = 0,

    fn forget(self: *Pipe) void {
        self.n = 0;
        self.moved = 0;
    }
};

const Slot = struct { enabled: bool = false, context: u64 = 0, root: u8 = 0, route: u20 = 0, dev: ?*Dev = null, pipes: [32]Pipe = @splat(.{}) };

const RootPort = struct { dev: ?*Dev = null, sc: u32 = 1 << 9, reset_done: u64 = 0 };

pub const Xhc = struct {
    mem: *Memory,
    r: std.Random,
    big: bool = false,
    scratch: u32 = 0,

    cmd: u32 = 0,
    halted: bool = true,
    fatal: bool = false,
    pending: bool = false,
    iman: u32 = 0,
    interrupts: usize = 0,
    dcbaa: u64 = 0,
    config: u32 = 0,
    erstba: u64 = 0,
    erdp: u64 = 0,
    event_at: u32 = 0,
    event_cycle: u32 = 1,

    command_ring: u64 = 0,
    command_cycle: u32 = 0,
    command_running: bool = false,
    /// When the command under way ends; null when none is.
    command_ends: ?u64 = null,

    ports: [port_count + 1]RootPort = @splat(.{}),
    slots: [slot_count + 1]Slot = @splat(.{}),

    /// The next commands of this type take until they are aborted.
    hang_kind: u6 = 0,
    hang_count: usize = 0,
    /// Every Enable Slot names slot 1.
    one_slot: bool = false,
    /// Failed transfers are announced without saying which.
    blind: bool = false,
    commands: [64]usize = @splat(0),
    resets: usize = 0,
    /// Packets dropped because the two sides' toggles disagreed.
    toggle_losses: usize = 0,

    pub fn mmio(self: *Xhc) usb.Mmio {
        return .{ .ctx = self, .len = window, .read32Fn = read, .write32Fn = write };
    }

    // ---- registers ----

    fn read(ctx: *anyopaque, o: usize) u32 {
        const self: *Xhc = @ptrCast(@alignCast(ctx));
        return switch (o) {
            0x00 => 0x0120_0000 | op,
            0x04 => slot_count | 1 << 8 | port_count << 24,
            0x08 => (self.scratch & 31) << 27 | (self.scratch >> 5) << 21,
            0x10 => 1 | (if (self.big) @as(u32, 4) else 0) | 8 | (0x600 / 4) << 16,
            0x14 => doorbells,
            0x18 => runtime,
            0x600 => 2 | 4 << 8 | 2 << 24,
            0x608 => 1 | (first_super - 1) << 8,
            0x610 => 2 | 3 << 24,
            0x618 => first_super | (port_count + 1 - first_super) << 8,
            op => self.cmd,
            op + 4 => @as(u32, @intFromBool(self.halted)) | @as(u32, @intFromBool(self.fatal)) << 2 | @as(u32, @intFromBool(self.pending)) << 3,
            op + 8 => 1,
            op + 0x18 => @as(u32, @intFromBool(self.command_running)) << 3,
            op + 0x38 => self.config,
            runtime + 0x20 => self.iman,
            else => if (o >= portsc and o < portsc + port_count * 16 and o % 16 == 0) self.ports[(o - portsc) / 16 + 1].sc else 0,
        };
    }

    fn low(v: *u64, x: u32) void {
        v.* = v.* & 0xffffffff_00000000 | x;
    }
    fn high(v: *u64, x: u32) void {
        v.* = v.* & 0xffffffff | @as(u64, x) << 32;
    }

    fn write(ctx: *anyopaque, o: usize, v: u32) void {
        const self: *Xhc = @ptrCast(@alignCast(ctx));
        switch (o) {
            op => {
                if (v & 2 != 0) return self.reset();
                self.cmd = v;
                self.halted = v & 1 == 0;
            },
            op + 4 => if (v & 8 != 0) {
                self.pending = false;
            },
            // §5.4.5: while the ring runs only stop and abort are heard; otherwise each half
            // sets its half of the pointer.
            op + 0x18 => if (self.command_running) {
                if (v & 6 != 0) self.stopCommands();
            } else {
                low(&self.command_ring, v & ~@as(u32, 63));
                self.command_cycle = v & 1;
            },
            op + 0x1c => if (!self.command_running) high(&self.command_ring, v),
            op + 0x30 => low(&self.dcbaa, v),
            op + 0x34 => high(&self.dcbaa, v),
            op + 0x38 => self.config = v,
            runtime + 0x20 => self.iman = (v & 2) | (self.iman & ~v & 1),
            runtime + 0x30 => low(&self.erstba, v),
            runtime + 0x34 => {
                high(&self.erstba, v);
                self.event_at = 0;
                self.event_cycle = 1;
            },
            runtime + 0x38 => low(&self.erdp, v & ~@as(u32, 15)),
            runtime + 0x3c => high(&self.erdp, v),
            else => {
                if (o >= doorbells and o < doorbells + 1024) return self.ring((o - doorbells) / 4, v);
                if (o >= portsc and o < portsc + port_count * 16 and o % 16 == 0) self.writePort((o - portsc) / 16 + 1, v);
            },
        }
    }

    fn reset(self: *Xhc) void {
        self.resets += 1;
        self.cmd = 0;
        self.halted = true;
        self.fatal = false;
        self.pending = false;
        self.command_running = false;
        self.command_ends = null;
        self.slots = @splat(.{});
        for (self.ports[1..], 1..) |*p, n| {
            const d = p.dev;
            p.* = .{ .sc = 0 };
            if (d) |x| self.attach(n, x);
        }
    }

    fn attach(self: *Xhc, n: usize, d: *Dev) void {
        const p = &self.ports[n];
        d.busReset();
        p.dev = d;
        const id: u32 = switch (d.speed) {
            .full => 1,
            .low => 2,
            .high => 3,
            .super => 4,
            .super_plus => 5,
        };
        p.sc = p.sc & ~@as(u32, 0x3c03) | 1 | id << 10 | 1 << 17;
        if (d.speed.isSuper()) p.sc |= 2;
        self.portEvent(n);
    }

    pub fn plug(self: *Xhc, n: usize, d: ?*Dev) void {
        const p = &self.ports[n];
        if (d) |x| return self.attach(n, x);
        p.dev = null;
        p.reset_done = 0;
        p.sc = p.sc & ~@as(u32, 0x3c13) | 1 << 17;
        self.portEvent(n);
    }

    fn portEvent(self: *Xhc, n: usize) void {
        if (!self.halted) self.event(.{ .parameter = @as(u64, n) << 24, .status = 1 << 24, .control = 34 << 10 });
    }

    fn writePort(self: *Xhc, n: usize, v: u32) void {
        const p = &self.ports[n];
        p.sc &= ~(v & 0x00fe0000);
        p.sc = p.sc & ~@as(u32, 1 << 9) | (v & 1 << 9);
        if (v & 2 != 0) p.sc &= ~@as(u32, 2);
        if (v & (1 << 4 | 1 << 31) != 0 and p.dev != null and p.sc & 1 << 9 != 0) {
            p.sc = p.sc & ~@as(u32, 2) | 1 << 4;
            p.reset_done = self.mem.now + 12_000_000;
        }
    }

    // ---- events ----

    pub fn event(self: *Xhc, t: Trb) void {
        const table = self.mem.at(self.erstba, 16);
        const base = std.mem.readInt(u64, table[0..8], .little);
        const size = std.mem.readInt(u32, table[8..12], .little);
        const next = (self.event_at + 1) % size;
        if (base + @as(u64, next) * 16 == self.erdp) @panic("the event ring filled up");
        const b = self.mem.at(base + @as(u64, self.event_at) * 16, 16);
        std.mem.writeInt(u64, b[0..8], t.parameter, .little);
        std.mem.writeInt(u32, b[8..12], t.status, .little);
        std.mem.writeInt(u32, b[12..16], t.control | self.event_cycle, .little);
        self.event_at = next;
        if (next == 0) self.event_cycle ^= 1;
        self.pending = true;
        if (self.iman & 2 != 0 and self.cmd & 4 != 0) {
            self.iman |= 1;
            self.interrupts += 1;
        }
    }

    fn readTrb(self: *Xhc, at: u64) Trb {
        const b = self.mem.at(at, 16);
        return .{
            .parameter = std.mem.readInt(u64, b[0..8], .little),
            .status = std.mem.readInt(u32, b[8..12], .little),
            .control = std.mem.readInt(u32, b[12..16], .little),
        };
    }

    /// Steps over links; null when the ring has nothing valid at `at`.
    fn fetch(self: *Xhc, at: *u64, cycle: *u32) ?Trb {
        while (true) {
            const t = self.readTrb(at.*);
            if (t.control & 1 != cycle.*) return null;
            if (t.kind() != Trb.Type.link) return t;
            at.* = t.parameter & ~@as(u64, 15);
            if (t.control & 2 != 0) cycle.* ^= 1;
        }
    }

    // ---- commands ----

    fn commandEvent(self: *Xhc, at: u64, code: u32, slot: u32) void {
        self.event(.{ .parameter = at, .status = code << 24, .control = 33 << 10 | slot << 24 });
    }

    /// §4.6.1.2: what was under way is undone, not half done.
    fn stopCommands(self: *Xhc) void {
        if (self.command_ends != null) {
            self.commandEvent(self.command_ring, 25, 0);
            self.command_ring += 16;
            self.command_ends = null;
        }
        self.command_running = false;
        self.commandEvent(self.command_ring, 24, 0);
    }

    fn runCommands(self: *Xhc) void {
        for (0..4) |_| {
            if (!self.command_running) return;
            const t = self.fetch(&self.command_ring, &self.command_cycle) orelse return;
            if (self.command_ends == null) {
                self.command_ends = self.mem.now + self.r.uintLessThan(u64, 400_000);
                if (self.hang_count > 0 and self.hang_kind == t.kind()) {
                    self.hang_count -= 1;
                    self.command_ends = std.math.maxInt(u64);
                }
                // A device that never acknowledges SET_ADDRESS holds the command up (§4.6.1.2).
                if (t.kind() == 11) if (self.lookup(@truncate(self.context(t.parameter, 1)[1] >> 16), @truncate(self.context(t.parameter, 1)[0]))) |d| if (d.temper) |x| {
                    if (self.r.int(u8) < x.mute) self.command_ends = std.math.maxInt(u64);
                };
            }
            if (self.mem.now < self.command_ends.?) return;
            self.command_ends = null;
            self.commands[t.kind()] += 1;
            var slot: u32 = t.control >> 24;
            const code = self.command(t, &slot);
            self.commandEvent(self.command_ring, code, slot);
            self.command_ring += 16;
        }
    }

    fn context(self: *Xhc, base: u64, i: usize) *align(1) [8]u32 {
        return @ptrCast(self.mem.at(base + i * @as(usize, if (self.big) 64 else 32), 32).ptr);
    }

    fn setState(self: *Xhc, slot: usize, dci: usize, s: State) void {
        const p = &self.slots[slot].pipes[dci];
        p.state = s;
        const c = self.context(self.slots[slot].context, dci);
        c[0] = c[0] & ~@as(u32, 7) | @intFromEnum(s);
        if (s != .running) {
            const d = p.dequeue | p.cycle;
            c[2] = @truncate(d);
            c[3] = @truncate(d >> 32);
        }
    }

    fn load(self: *Xhc, slot: usize, input: u64, dci: usize) void {
        const in = self.context(input, dci + 1);
        self.context(self.slots[slot].context, dci).* = in.*;
        const d = @as(u64, in[3]) << 32 | in[2];
        if (in[1] >> 16 == 0 or in[4] & 0xffff == 0) @panic("endpoint context without sizes");
        self.slots[slot].pipes[dci] = .{ .dequeue = d & ~@as(u64, 15), .cycle = @truncate(d & 1), .mps = in[1] >> 16, .kind = in[1] >> 3 & 7 };
        self.setState(slot, dci, .running);
    }

    fn lookup(self: *Xhc, root: u8, route_in: u20) ?*Dev {
        if (root == 0 or root > port_count) return null;
        const p = &self.ports[root];
        if (p.sc & 2 == 0) return null;
        var d = p.dev orelse return null;
        var route = route_in;
        while (route != 0) : (route >>= 4) {
            if (!d.hubLike()) return null;
            const h = &d.ports[route & 15];
            if (!h.enabled) return null;
            d = h.child orelse return null;
        }
        return d;
    }

    fn command(self: *Xhc, t: Trb, slot: *u32) u32 {
        if (t.kind() == 9) {
            if (self.one_slot and self.slots[1].enabled) {
                slot.* = 1;
                return 1;
            }
            for (self.slots[1..], 1..) |*s, i| if (!s.enabled) {
                s.* = .{ .enabled = true };
                slot.* = @intCast(i);
                return 1;
            };
            return 9;
        }
        const n = slot.*;
        if (n == 0 or n > slot_count or !self.slots[n].enabled) return 11;
        const s = &self.slots[n];
        const dci = t.control >> 16 & 31;
        const p = &s.pipes[dci];
        switch (t.kind()) {
            10 => {
                s.* = .{};
                return 1;
            },
            11 => {
                const c = self.context(t.parameter, 1);
                s.context = std.mem.readInt(u64, self.mem.at(self.dcbaa + n * 8, 8)[0..8], .little);
                s.root = @truncate(c[1] >> 16);
                s.route = @truncate(c[0]);
                self.context(s.context, 0).* = c.*;
                self.load(n, t.parameter, 1);
                const d = self.lookup(s.root, s.route) orelse return 4;
                if (d.mute or d.slot != 0) return 4;
                if (d.temper) |x| if (self.r.int(u8) < x.err) return 4;
                d.slot = @intCast(n);
                s.dev = d;
                return 1;
            },
            12 => {
                if (s.dev == null) return 19;
                const drop = self.context(t.parameter, 0)[0];
                const add = self.context(t.parameter, 0)[1];
                const c = self.context(t.parameter, 1);
                if (add & 1 == 0 or drop & 3 != 0) @panic("Configure Endpoint flags");
                for (2..32) |i| {
                    const bit = @as(u32, 1) << @intCast(i);
                    if (drop & bit != 0) {
                        if (s.pipes[i].state == .running and s.pipes[i].n != 0) @panic("a busy endpoint was dropped");
                        if (s.pipes[i].state == .disabled) @panic("an endpoint that is not there was dropped");
                        s.pipes[i] = .{};
                    }
                    if (add & bit != 0) {
                        if (s.pipes[i].state != .disabled) @panic("an endpoint was added twice");
                        if (i > c[0] >> 27) @panic("Context Entries does not reach the last endpoint");
                        self.load(n, t.parameter, i);
                    }
                }
                @memcpy(self.context(s.context, 0)[0..3], c[0..3]);
                return 1;
            },
            13 => {
                s.pipes[1].mps = self.context(t.parameter, 2)[1] >> 16;
                return 1;
            },
            14 => {
                if (p.state != .halted) return 19;
                p.toggle = 0;
                p.forget();
                self.setState(n, dci, .stopped);
                return 1;
            },
            15 => {
                if (p.state != .running) return 19;
                self.setState(n, dci, .stopped);
                p.rung = false;
                self.transferEvent(n, dci, p.dequeue, if (p.n == 0) 27 else 26, 0);
                return 1;
            },
            16 => {
                if (p.state != .stopped and p.state != .broken) return 19;
                p.dequeue = t.parameter & ~@as(u64, 15);
                p.cycle = @truncate(t.parameter & 1);
                p.forget();
                self.setState(n, dci, .stopped);
                return 1;
            },
            else => return 5,
        }
    }

    // ---- transfers ----

    fn ring(self: *Xhc, slot: usize, target: u32) void {
        if (self.halted) return;
        if (slot == 0) {
            self.command_running = true;
            return;
        }
        const p = &self.slots[slot].pipes[target];
        if (p.state == .disabled) @panic("doorbell of a disabled endpoint");
        if (p.state != .running and p.state != .stopped) return;
        self.setState(slot, target, .running);
        p.rung = true;
    }

    fn transferEvent(self: *Xhc, slot: usize, dci: usize, at: u64, code: u32, residue: usize) void {
        self.event(.{ .parameter = at, .status = code << 24 | @as(u32, @intCast(residue)), .control = 32 << 10 | @as(u32, @intCast(slot)) << 24 | @as(u32, @intCast(dci)) << 16 });
    }

    pub fn tick(self: *Xhc) void {
        if (self.halted) return;
        self.runCommands();
        for (self.ports[1..], 1..) |*p, n| if (p.reset_done != 0 and self.mem.now >= p.reset_done) {
            p.reset_done = 0;
            p.sc &= ~@as(u32, 1 << 4);
            if (p.dev) |d| {
                d.busReset();
                p.sc |= 2;
            }
            p.sc |= 1 << 21;
            self.portEvent(n);
        };
        for (self.slots[1..], 1..) |*s, n| if (s.enabled) for (1..32) |dci| {
            const p = &s.pipes[dci];
            // Sometimes everything at once, sometimes a transfer is caught in the middle.
            var budget: usize = if (p.kind == 7 or p.kind == 3) 1 else self.r.uintLessThan(usize, 200);
            while (budget > 0 and p.rung and p.state == .running) : (budget -= 1) if (!self.packet(n, dci)) break;
        };
    }

    /// Reads in the next transfer descriptor. False when the ring is empty.
    fn begin(self: *Xhc, p: *Pipe, control: bool) bool {
        var at = p.dequeue;
        var cycle = p.cycle;
        var n: usize = 0;
        var total: usize = 0;
        while (true) {
            const t = self.fetch(&at, &cycle) orelse {
                if (n != 0) @panic("half a transfer was handed over");
                p.rung = false;
                return false;
            };
            if (n == 0) p.dequeue, p.cycle = .{ at, cycle };
            p.trbs[n] = t;
            p.at[n] = at;
            n += 1;
            total += t.status & 0x1ffff;
            at += 16;
            if (control or t.control & 1 << 4 == 0) break;
        }
        p.n = n;
        p.after = at;
        p.after_cycle = cycle;
        p.total = total;
        p.moved = 0;
        return true;
    }

    fn end(_: *Xhc, p: *Pipe) void {
        p.dequeue = p.after;
        p.cycle = p.after_cycle;
        p.forget();
    }

    fn halt(self: *Xhc, slot: usize, dci: usize, at: u64, code: u32, residue: usize) bool {
        self.slots[slot].pipes[dci].rung = false;
        self.setState(slot, dci, .halted);
        self.transferEvent(slot, dci, if (self.blind) 0 else at, code, @min(residue, 0xffffff));
        return false;
    }

    /// The TRB that byte `offset` of the transfer falls in, and what is left of it from there.
    fn locate(p: *const Pipe, offset: usize) struct { i: usize, at: u64, left: usize } {
        var o = offset;
        for (p.trbs[0..p.n], 0..) |t, i| {
            const len = t.status & 0x1ffff;
            if (o < len or i == p.n - 1) return .{ .i = i, .at = t.parameter + o, .left = len - o };
            o -= len;
        }
        unreachable;
    }

    /// Moves one packet. False when the pipe has nothing more to do for now.
    fn packet(self: *Xhc, slot: usize, dci: usize) bool {
        const s = &self.slots[slot];
        const p = &s.pipes[dci];
        const control = dci == 1;
        if (p.n == 0 and !self.begin(p, control)) return false;
        // Pulled out, reset, or addressed anew: nobody answers.
        const dev: ?*Dev = if (self.lookup(s.root, s.route)) |d| (if (d == s.dev and d.slot == slot) d else null) else null;
        const d = dev orelse return self.halt(slot, dci, p.at[0], 4, p.total);
        const first = p.trbs[0];
        if (control and first.kind() == Trb.Type.setup) {
            if (d.onSetup(.decode(@bitCast(first.parameter))) != .ack) return self.halt(slot, dci, p.at[0], 4, 0);
            self.end(p);
            return true;
        }
        if (control and first.kind() == Trb.Type.status) switch (d.ctlStatus()) {
            .nak => return false,
            .stall => return self.halt(slot, dci, p.at[0], 6, 0),
            .err => return self.halt(slot, dci, p.at[0], 4, 0),
            else => {
                const at = p.at[0];
                self.end(p);
                self.transferEvent(slot, dci, at, 1, 0);
                return true;
            },
        };
        const is_in = if (control) first.control & 1 << 16 != 0 else dci % 2 == 1;
        const where = locate(p, p.moved);
        const want = @min(p.mps, p.total - p.moved);
        const ep: u4 = @intCast(dci / 2);
        if (is_in) {
            const reply = if (control) d.ctlIn(p.mps) else d.in(ep, p.mps);
            const data = switch (reply) {
                .nak => return false,
                .stall => return self.halt(slot, dci, p.at[where.i], 6, where.left),
                .err, .ack => return self.halt(slot, dci, p.at[where.i], 4, where.left),
                .data => |b| b,
            };
            if (!control) {
                const mine = p.toggle;
                const theirs: u1 = @truncate(d.toggle[1] >> ep);
                d.toggle[1] ^= @as(u16, 1) << ep; // it was acknowledged either way
                if (mine != theirs) {
                    // Taken for a repeat of the last packet and thrown away (USB 2.0 §8.6).
                    self.toggle_losses += 1;
                    return true;
                }
                p.toggle ^= 1;
            }
            if (data.len > want) return self.halt(slot, dci, p.at[where.i], 3, where.left);
            var done: usize = 0;
            while (done < data.len) {
                const w = locate(p, p.moved + done);
                const n = @min(w.left, data.len - done);
                @memcpy(self.mem.at(w.at, n), data[done..][0..n]);
                done += n;
            }
            p.moved += data.len;
            if (data.len < p.mps and p.moved < p.total) {
                const w = locate(p, p.moved);
                const last = p.at[p.n - 1];
                const several = p.n - 1 != w.i and self.r.boolean();
                const at = p.at[w.i];
                self.end(p);
                self.transferEvent(slot, dci, at, 13, w.left);
                if (several) self.transferEvent(slot, dci, last, 13, 0);
                return true;
            }
        } else {
            var buf: [1024]u8 = undefined;
            var done: usize = 0;
            while (done < want) {
                const w = locate(p, p.moved + done);
                const n = @min(w.left, want - done);
                @memcpy(buf[done..][0..n], self.mem.at(w.at, n));
                done += n;
            }
            const mine = p.toggle;
            const theirs: u1 = @truncate(d.toggle[0] >> ep);
            // A packet the device takes for a repeat is acknowledged and dropped.
            const reply: devices.Packet = if (control) d.ctlOut(buf[0..want]) else if (mine != theirs and d.halted[0] >> ep & 1 == 0) blk: {
                self.toggle_losses += 1;
                d.toggle[0] ^= @as(u16, 1) << ep; // undone below: a repeat does not move it on
                break :blk .ack;
            } else d.out(ep, buf[0..want], p.mps);
            switch (reply) {
                .nak => return false,
                .stall => return self.halt(slot, dci, p.at[where.i], 6, where.left),
                .err, .data => return self.halt(slot, dci, p.at[where.i], 4, where.left),
                .ack => {},
            }
            if (!control) {
                d.toggle[0] ^= @as(u16, 1) << ep;
                p.toggle ^= 1;
            }
            p.moved += want;
        }
        if (p.moved < p.total) return true;
        const last = p.at[p.n - 1];
        const said = p.trbs[p.n - 1].control & 1 << 5 != 0;
        self.end(p);
        if (said) self.transferEvent(slot, dci, last, 1, 0);
        return true;
    }
};

/// The stack on the controller above, and the checks on everything it reports.
pub const Rig = struct {
    gpa: std.mem.Allocator,
    mem: Memory,
    xhc: Xhc,
    xhci: usb.xhci.Controller = undefined,
    host: usb.Host = undefined,

    attached: [256]bool = @splat(false),
    keys_down: [16]std.StaticBitSet(256) = @splat(.empty),
    disks: [64]?usb.storage.DiskInfo = @splat(null),
    keyboards: usize = 0,
    key_events: usize = 0,
    refused: usize = 0,
    restarts: usize = 0,
    failed: bool = false,
    emitted: usize = 0,
    /// Vendor and product of what came and has not gone.
    products: [256]u16 = @splat(0),
    cards: [max_networks]bool = @splat(false),
    /// Frames as `netFrame` makes them, and others.
    frames_good: usize = 0,
    frames_other: usize = 0,
    links: usize = 0,

    pub const max_networks = 2;

    pub fn init(self: *Rig, gpa: std.mem.Allocator, r: std.Random, big: bool, scratch: u32) !void {
        self.* = .{ .gpa = gpa, .mem = .{ .gpa = gpa, .r = r }, .xhc = undefined };
        self.xhc = .{ .mem = &self.mem, .r = r, .big = big, .scratch = scratch };
        self.xhci = try .init(gpa, self.mem.platform(), self.xhc.mmio(), .{});
        self.host = try .init(gpa, self.mem.platform(), self.xhci.controller(), .{ .ctx = self, .call = sink }, .{ .max_networks = max_networks });
    }

    pub fn deinit(self: *Rig) void {
        self.xhci.deinit();
        self.host.deinit();
        if (self.mem.live != 0) std.debug.panic("{d} DMA blocks never given back", .{self.mem.live});
        self.mem.deinit();
    }

    fn sink(ctx: *anyopaque, e: usb.Event) void {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        self.emitted += 1;
        switch (e) {
            .attached => |d| {
                if (self.attached[d.device]) @panic("attached twice");
                self.attached[d.device] = true;
                self.products[d.device] = d.product;
                if (!std.unicode.utf8ValidateSlice(d.name)) @panic("a name that is not UTF-8");
            },
            .detached => |d| {
                if (!self.attached[d.device]) @panic("detached, but never attached");
                self.attached[d.device] = false;
            },
            .refused => self.refused += 1,
            .input_added => self.keyboards += 1,
            .key => |k| {
                self.key_events += 1;
                if (k.usage >> 16 != 7) return;
                const set = &self.keys_down[k.source];
                if (set.isSet(k.usage & 0xff) == k.down) @panic("a key went the way it already was");
                set.setValue(k.usage & 0xff, k.down);
            },
            .pointer => {},
            .disk_added => |d| {
                if (self.disks[d.disk] != null) @panic("disk added twice");
                self.disks[d.disk] = d;
            },
            .disk_removed => |d| {
                if (self.disks[d.disk] == null) @panic("disk removed, but never added");
                self.disks[d.disk] = null;
            },
            .network_added => |c| {
                if (self.cards[c.card] or !self.attached[c.device]) @panic("a card was added twice, or without its device");
                if (c.address[0] & 1 != 0) @panic("a card with a group's address");
                self.cards[c.card] = true;
            },
            .network_frame => |f| {
                if (!self.cards[f.card]) @panic("a frame from no card");
                if (f.bytes.len < 14 or f.bytes.len > 1518) @panic("a frame of no length Ethernet has");
                if (devices.isNetFrame(f.bytes)) self.frames_good += 1 else self.frames_other += 1;
            },
            .network_link => |l| {
                if (!self.cards[l.card]) @panic("the link of no card");
                self.links += 1;
            },
            .network_ready => |c| {
                if (!self.cards[c.card]) @panic("room at no card");
                var buf: [1518]u8 = undefined;
                self.host.sendFrame(c.card, devices.netFrame(1, &buf)) catch |err| if (err == error.Busy) @panic("told of room, and there is none");
            },
            .network_removed => |c| {
                if (!self.cards[c.card]) @panic("a card went that was not there");
                self.cards[c.card] = false;
                if (self.host.sendFrame(c.card, &@as([60]u8, @splat(0)))) |_| @panic("a card that is gone took a frame") else |_| {}
            },
            .controller_restarted => self.restarts += 1,
            .controller_failed => self.failed = true,
        }
    }

    pub fn step(self: *Rig, ns: u64) void {
        const before = self.emitted;
        _ = self.host.poll();
        if (self.emitted - before > 20_000) @panic("one poll said too much");
        self.xhc.tick();
        self.mem.now += ns;
    }

    pub fn run(self: *Rig, ms: u64) void {
        for (0..ms * 2) |_| self.step(500_000);
    }

    /// Runs until `done` says so. False when `ms` went by first.
    pub fn until(self: *Rig, ms: u64, ctx: anytype, done: fn (@TypeOf(ctx)) bool) bool {
        for (0..ms * 2) |_| {
            if (done(ctx)) return true;
            self.step(500_000);
        }
        return done(ctx);
    }

    pub fn find(self: *const Rig, product: u16) ?u8 {
        for (self.attached, self.products, 0..) |a, p, i| if (a and p == product) return @intCast(i);
        return null;
    }

    /// Nothing held for devices: only what the controller and the host keep for themselves.
    pub fn idleBlocks(self: *const Rig) usize {
        return 5 + self.xhc.scratch + @intFromBool(self.xhc.scratch > 0);
    }
};

pub fn make(gpa: std.mem.Allocator, r: std.Random, now: *const u64, kind: devices.Kind, speed: usb.hcd.Speed, temper: ?Temper) !*Dev {
    const d = try gpa.create(Dev);
    d.* = .{ .gpa = gpa, .r = r, .kind = kind, .speed = speed, .temper = temper, .now = now };
    d.capacity_last = 1023;
    if (kind == .disk and temper == null) {
        d.store = try gpa.alloc(u8, 1024 * 512);
        for (d.store) |*x| x.* = r.uintLessThan(u8, canary);
    }
    try d.describe();
    return d;
}

pub fn destroy(gpa: std.mem.Allocator, d: *Dev) void {
    d.deinit();
    gpa.destroy(d);
}

/// One disk request with its buffer, watched after it has come back.
const Job = struct {
    q: usb.DiskRequest = .{ .op = .read },
    mem: usb.Dma = undefined,
    busy: bool = false,
    bytes: usize = 0,
    /// Set when it came back: the buffer is ours, and nobody may touch it.
    print: ?u64 = null,
    honest: ?*Dev = null,
    ok: usize = 0,
    failed: usize = 0,

    fn done(q: *usb.DiskRequest) void {
        const self: *Job = @ptrCast(@alignCast(q.context.?));
        if (!self.busy) @panic("a request came back twice");
        self.busy = false;
        const b = self.mem.bytes[0..self.bytes];
        if (q.result == .ok) self.ok += 1 else self.failed += 1;
        if (q.result == .ok) {
            if (q.op != .flush and q.completed != q.blocks) @panic("ok, but not complete");
            if (q.op == .read and std.mem.indexOfScalar(u8, b, canary) != null) @panic("a read said ok and bytes are missing");
            if (self.honest) |d| if (q.op != .flush) {
                if (!std.mem.eql(u8, b, d.store[@intCast(q.lba * 512)..][0..b.len])) @panic("a transfer said ok and the data is wrong");
            };
        }
        self.print = std.hash.Wyhash.hash(0, self.mem.bytes);
    }
};

pub const Totals = struct {
    worlds: usize = 0,
    refused: usize = 0,
    keyboards: usize = 0,
    frames_in: usize = 0,
    frames_sent: usize = 0,
    links: usize = 0,
    jobs_ok: usize = 0,
    jobs_failed: usize = 0,
    restarts: usize = 0,
    commands: usize = 0,
    toggle_losses: usize = 0,
    polls: usize = 0,
    slowest_find_ms: u64 = 0,
};

/// One life: a keyboard and a disk that behave, among devices that do not. `flaky` lets the
/// controller itself hang commands, and memory run out.
pub fn life(gpa: std.mem.Allocator, seed: u64, totals: *Totals) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const flaky = seed % 8 == 7;
    const g = try gpa.create(Rig);
    defer gpa.destroy(g);
    try g.init(gpa, r, r.boolean(), ([_]u32{ 0, 3, 40 })[r.uintLessThan(usize, 3)]);

    var all: std.ArrayList(*Dev) = .empty;
    defer {
        for (all.items) |d| destroy(gpa, d);
        all.deinit(gpa);
    }
    const now = &g.mem.now;
    const victim = try make(gpa, r, now, .keyboard, .low, null);
    try all.append(gpa, victim);
    victim.device[10] = 0x77;
    const disk = try make(gpa, r, now, .disk, .high, null);
    try all.append(gpa, disk);
    disk.device[10] = 0x78;

    // Hostile devices, some behind hubs, hubs themselves hostile or not.
    var evil: [8]*Dev = undefined;
    for (&evil) |*d| {
        const kind = std.enums.values(devices.Kind)[r.uintLessThan(usize, 5)];
        const speed: usb.hcd.Speed = switch (r.uintLessThan(u8, 6)) {
            0 => .low,
            1, 2 => .full,
            3, 4 => .high,
            else => .super,
        };
        d.* = try make(gpa, r, now, kind, speed, if (r.uintLessThan(u8, 5) == 0 and kind == .hub) null else .random(r));
        d.*.port_count = r.intRangeAtMost(u8, 1, 15);
        try all.append(gpa, d.*);
    }
    var jobs: [4]Job = @splat(.{});
    for (&jobs) |*j| {
        j.mem = try g.mem.platform().dmaAlloc(200 * 1024, 4096);
        j.q.done = Job.done;
        j.q.context = j;
    }
    if (flaky) g.mem.fail_one_in = r.intRangeAtMost(u32, 4, 60);

    const victim_port: usize = r.intRangeAtMost(usize, 1, 4);
    const disk_port: usize = victim_port % 4 + 1;
    g.xhc.plug(victim_port, victim);
    g.xhc.plug(disk_port, disk);
    var free_ports: [4]usize = undefined;
    var n: usize = 0;
    for (1..port_count + 1) |p| if (p != victim_port and p != disk_port) {
        free_ports[n] = p;
        n += 1;
    };

    var parent: [8]?struct { hub: ?*Dev, port: usize } = @splat(null);
    const steps = r.intRangeAtMost(usize, 4_000, 24_000);
    for (0..steps) |_| {
        g.step(([_]u64{ 125_000, 500_000, 1_000_000, 4_000_000 })[r.uintLessThan(usize, 4)]);
        totals.polls += 1;
        if (r.uintLessThan(u16, 150) == 0) {
            const i = r.uintLessThan(usize, evil.len);
            unplug(g, evil[i], &parent[i]);
            // Whatever hung below it hangs there still; a tree never loops, since only later
            // devices hang below earlier ones.
            if (r.uintLessThan(u8, 4) != 0) {
                const below = r.uintLessThan(u8, 3) != 0 and i > 0;
                const hub: ?*Dev = if (below) evil[r.uintLessThan(usize, i)] else null;
                if (hub) |h| {
                    const p = r.intRangeAtMost(usize, 1, 15);
                    if (h.hubLike() and h.ports[p].child == null) {
                        h.plug(p, evil[i]);
                        parent[i] = .{ .hub = h, .port = p };
                    }
                } else {
                    const p = free_ports[r.uintLessThan(usize, 4)];
                    if (g.xhc.ports[p].dev == null and (p >= first_super) == evil[i].speed.isSuper()) {
                        g.xhc.plug(p, evil[i]);
                        parent[i] = .{ .hub = null, .port = p };
                    }
                }
            }
        }
        if (r.uintLessThan(u16, 6) == 0) submit(g, r, disk, &jobs[r.uintLessThan(usize, jobs.len)]);
        if (r.uintLessThan(u16, 4) == 0) {
            var buf: [1600]u8 = undefined;
            const f = buf[0..if (r.uintLessThan(u8, 8) == 0) r.uintLessThan(usize, 1600) else 512];
            @memset(f, 0x5a);
            const card = r.uintLessThan(u8, Rig.max_networks + 1);
            if (g.host.sendFrame(card, f)) |_| {
                totals.frames_sent += 1;
                if (f.len < 14 or f.len > 1518 or !g.cards[card]) @panic("a frame was taken that nobody can send");
            } else |_| {}
        }
        if (r.uintLessThan(u16, 64) == 0) g.host.setLeds(r.uintLessThan(u8, 17), @bitCast(r.int(u8)));
        if (r.uintLessThan(u16, 2000) == 0) disk.lose_data = 1;
        if (r.uintLessThan(u16, 4000) == 0) disk.bad_status = r.intRangeAtMost(usize, 1, 2);
        if (disk.bot_resets > 0) disk.lose_data = 0;
        disk.bot_resets = 0;
        if (flaky and r.uintLessThan(u16, 3000) == 0) {
            g.xhc.hang_kind = r.intRangeAtMost(u6, 9, 16);
            g.xhc.hang_count = 1;
        }
    }
    g.mem.fail_one_in = 0;
    g.xhc.hang_count = 0;
    disk.lose_data = 0;
    if (!flaky and g.restarts != 0) @panic("a device brought the controller down");

    // The keyboard is plugged anew while the hostile ones carry on.
    if (!g.failed) {
        g.xhc.plug(victim_port, null);
        g.run(50);
        const from = now.*;
        g.xhc.plug(victim_port, victim);
        const Found = struct {
            fn f(x: *Rig) bool {
                for (x.attached, x.products) |a, p| if (a and p == 0x77) return true;
                return false;
            }
        };
        if (!g.until(240_000, g, Found.f)) @panic("hostile devices kept a keyboard from being found");
        totals.slowest_find_ms = @max(totals.slowest_find_ms, (now.* - from) / 1_000_000);
    }

    for (&evil, 0..) |d, i| unplug(g, d, &parent[i]);
    for (1..port_count + 1) |p| if (g.xhc.ports[p].dev != null) g.xhc.plug(p, null);
    g.run(200);
    const Idle = struct {
        fn f(x: *Rig) bool {
            for (x.host.devices) |d| if (d.state != .free) return false;
            return x.host.busFree() or x.failed;
        }
    };
    if (!g.until(40_000, g, Idle.f)) @panic("everything is unplugged and the host is not idle");
    for (g.attached) |a| if (a) @panic("a device that was unplugged never detached");
    for (g.cards) |c| if (c) @panic("a card is there without its device");
    for (g.keys_down) |k| if (k.count() != 0) @panic("a key stayed down");
    for (&jobs) |*j| {
        if (j.busy) @panic("a request never came back");
        if (j.print) |h| if (h != std.hash.Wyhash.hash(0, j.mem.bytes)) @panic("a buffer changed after it was given back");
        g.mem.platform().dmaFree(j.mem);
    }
    if (g.mem.live != g.idleBlocks()) std.debug.panic("{d} DMA blocks held when idle, not {d}", .{ g.mem.live, g.idleBlocks() });

    totals.worlds += 1;
    totals.refused += g.refused;
    totals.keyboards += g.keyboards;
    totals.frames_in += g.frames_good + g.frames_other;
    totals.links += g.links;
    totals.restarts += g.restarts;
    totals.toggle_losses += g.xhc.toggle_losses;
    for (g.xhc.commands) |c| totals.commands += c;
    for (&jobs) |*j| {
        totals.jobs_ok += j.ok;
        totals.jobs_failed += j.failed;
    }
    g.deinit();
}

fn unplug(g: *Rig, d: *Dev, parent: anytype) void {
    const p = parent.* orelse return;
    if (p.hub) |h| h.plug(p.port, null) else g.xhc.plug(p.port, null);
    _ = d;
    parent.* = null;
}

fn submit(g: *Rig, r: std.Random, disk: *Dev, j: *Job) void {
    if (j.busy) return;
    if (j.print) |h| if (h != std.hash.Wyhash.hash(0, j.mem.bytes)) @panic("a buffer changed after it was given back");
    j.print = null;
    var known: [64]u8 = undefined;
    var n: usize = 0;
    for (g.disks, 0..) |d, i| if (d != null) {
        known[n] = @intCast(i);
        n += 1;
    };
    if (n == 0) return;
    const id = known[r.uintLessThan(usize, n)];
    const d = g.disks[id].?;
    j.honest = if (g.products[d.device] == 0x78) disk else null;
    const blocks = r.intRangeAtMost(u32, 1, @intCast(@min(d.blocks, 200 * 1024 / d.block_size)));
    j.q.op = std.enums.values(usb.storage.Operation)[r.uintLessThan(usize, 3)];
    j.q.lba = r.uintAtMost(u64, d.blocks - blocks);
    j.q.blocks = blocks;
    j.q.buffer = j.mem.phys;
    j.bytes = @as(usize, blocks) * d.block_size;
    if (j.q.op == .read) @memset(j.mem.bytes, canary) else for (j.mem.bytes[0..j.bytes]) |*x| {
        x.* = r.uintLessThan(u8, canary);
    }
    g.host.submitDisk(id, &j.q) catch return;
    j.busy = true;
}
