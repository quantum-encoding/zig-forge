//! virtio over PCI (virtio 1.3, section 4.1), as a transitional device: BAR 0 is the
//! interface from before 1.0, which Zigix's drivers use, BAR 4 the one of 1.x, and BAR 1
//! the MSI-X table. Without MSI-X the interrupt is INTA#, a level.

const std = @import("std");
const memory = @import("memory.zig");
const pci = @import("pci.zig");
const virtio = @import("virtio.zig");
const virtq = @import("virtq.zig");
const Core = virtio.Core;

/// How a function interrupts the guest.
pub const Lines = struct {
    ctx: *anyopaque,
    /// INTA# of `slot`: asserted or not.
    level: *const fn (ctx: *anyopaque, slot: u5, asserted: bool) void,
    /// A message signalled interrupt.
    message: *const fn (ctx: *anyopaque, address: u64, data: u32) void,
};

pub const legacy_size = 64;
pub const msix_size = 0x1000;
pub const modern_size = 0x4000;
const common_at = 0x0000;
const isr_at = 0x1000;
const device_at = 0x2000;
const notify_at = 0x3000;
const pba_at = 0x800;
const common_size = 0x40;

const vectors = virtio.max_queues + 1;
const no_vector = 0xffff;

const Vector = struct { address: u64 = 0, data: u32 = 0, masked: bool = true, pending: bool = false };

pub const Function = struct {
    core: Core,
    config: pci.Config,
    lines: Lines,
    slot: u5,
    isr: u8 = 0,
    asserted: bool = false,
    device_select: u32 = 0,
    driver_select: u32 = 0,
    queue_select: u16 = 0,
    config_vector: u16 = no_vector,
    queue_vector: [virtio.max_queues]u16 = @splat(no_vector),
    msix_cap: u8,
    window_cap: u8,
    table: [vectors]Vector = @splat(.{}),

    pub const Place = struct { slot: u5, irq: u8, io: u32, table: u32, modern: u32 };

    /// Make the function in place: it is pointed to from then on.
    pub fn init(f: *Function, device: virtio.Device, mem: *const memory.Memory, lines: Lines, at: Place) void {
        const Kind = struct { id: u16, class: [3]u8 };
        const kind: Kind = switch (device.type) {
            .net => .{ .id = 0x1000, .class = .{ 0x02, 0x00, 0x00 } },
            .block => .{ .id = 0x1001, .class = .{ 0x01, 0x00, 0x00 } },
            .console => .{ .id = 0x1003, .class = .{ 0x07, 0x80, 0x00 } },
            .entropy => .{ .id = 0x1005, .class = .{ 0x00, 0xff, 0x00 } },
        };
        var c: pci.Config = .init(.{
            .vendor = 0x1af4,
            .device = kind.id,
            .subsystem_vendor = 0x1af4,
            .subsystem = @backingInt(device.type),
            .class = kind.class,
        });
        c.addBar(0, legacy_size, true, at.io);
        c.addBar(1, msix_size, false, at.table);
        c.addBar(4, modern_size, false, at.modern);
        c.bytes[0x3c] = at.irq;
        c.bytes[0x3d] = 1; // INTA#
        const msix = c.addCap(0x11, &.{ vectors - 1, 0, 1, 0, 0, 0, 1, pba_at >> 8, 0, 0 });
        c.writable[msix + 3] = 0xc0; // enable, and mask all
        _ = c.addCap(0x09, &capability(1, 4, common_at, common_size, 16));
        _ = c.addCap(0x09, &capability(3, 4, isr_at, 1, 16));
        _ = c.addCap(0x09, &capability(4, 4, device_at, 0x1000, 16));
        // Queue n is notified at n * 4.
        _ = c.addCap(0x09, &(capability(2, 4, notify_at, 0x1000, 20) ++ [4]u8{ 4, 0, 0, 0 }));
        const window = c.addCap(0x09, &(capability(5, 0, 0, 0, 20) ++ @as([4]u8, @splat(0))));
        c.writable[window + 4] = 0xff; // bar
        @memset(c.writable[window + 8 ..][0..12], 0xff); // offset, length, data
        f.* = .{
            .core = undefined,
            .config = c,
            .lines = lines,
            .slot = at.slot,
            .msix_cap = msix,
            .window_cap = window,
        };
        f.core = .init(device, mem, .{ .ctx = f, .raise = raise });
    }

    fn capability(kind: u8, bar: u8, offset: u32, len: u32, size: u8) [14]u8 {
        var b: [14]u8 = @splat(0);
        b[0] = size;
        b[1] = kind;
        b[2] = bar;
        std.mem.writeInt(u32, b[6..10], offset, .little);
        std.mem.writeInt(u32, b[10..14], len, .little);
        return b;
    }

    // Interrupts

    fn msixControl(f: *const Function) u16 {
        return f.config.get(u16, f.msix_cap + 2);
    }

    fn msixOn(f: *const Function) bool {
        return f.msixControl() & 0x8000 != 0;
    }

    fn raise(ctx: *anyopaque, queue: ?u16) void {
        const f: *Function = @ptrCast(@alignCast(ctx));
        if (f.msixOn()) return f.send(if (queue) |q| f.queue_vector[q] else f.config_vector);
        f.isr |= if (queue == null) 2 else 1;
        f.updateLine();
    }

    fn send(f: *Function, vector: u16) void {
        if (vector >= vectors) return;
        const v = &f.table[vector];
        if (v.masked or f.msixControl() & 0x4000 != 0) {
            v.pending = true;
        } else {
            v.pending = false;
            f.lines.message(f.lines.ctx, v.address, v.data);
        }
    }

    fn sendPending(f: *Function) void {
        if (!f.msixOn()) return;
        for (0..vectors) |i| if (f.table[i].pending) f.send(@intCast(i));
    }

    fn updateLine(f: *Function) void {
        const want = f.isr != 0 and !f.msixOn() and f.config.get(u16, 0x04) & pci.Command.no_intx == 0;
        if (want == f.asserted) return;
        f.asserted = want;
        f.lines.level(f.lines.ctx, f.slot, want);
    }

    fn readIsr(f: *Function) u8 {
        const v = f.isr;
        f.isr = 0;
        f.updateLine();
        return v;
    }

    pub const readIsrForTest = if (@import("builtin").is_test) readIsr else {};

    fn setStatus(f: *Function, v: u8, legacy: bool) void {
        f.core.setStatus(v, legacy);
        if (v != 0) return;
        f.isr = 0;
        f.config_vector = no_vector;
        f.queue_vector = @splat(no_vector);
        f.device_select = 0;
        f.driver_select = 0;
        f.queue_select = 0;
        f.updateLine();
    }

    // Configuration space

    pub fn readConfig(f: *Function, at: u8, out: []u8) void {
        if (f.windowAccess(at, out.len)) |w| {
            var data: [4]u8 = @splat(0xff);
            _ = f.readBar(w.bar, w.offset, data[0..w.len]);
            @memcpy(f.config.bytes[f.window_cap + 16 ..][0..4], &data);
        }
        f.config.read(at, out);
        // The status register says whether INTA# is wanted.
        if (at <= 6 and at + out.len > 6 and f.isr != 0 and !f.msixOn()) out[6 - at] |= 8;
    }

    /// True: a queue was notified and has more; call `notify` for it.
    pub fn writeConfig(f: *Function, at: u8, in: []const u8) ?u16 {
        f.config.write(at, in);
        f.updateLine();
        f.sendPending();
        const w = f.windowAccess(at, in.len) orelse return null;
        var data: [4]u8 = undefined;
        @memcpy(&data, f.config.bytes[f.window_cap + 16 ..][0..4]);
        return f.writeBar(w.bar, w.offset, data[0..w.len]);
    }

    const Window = struct { bar: u3, offset: u32, len: u8 };

    /// Whether an access touches pci_cfg_data, through which BARs are reached without
    /// mapping them (section 4.1.4).
    fn windowAccess(f: *const Function, at: u8, len: usize) ?Window {
        const data = f.window_cap + 16;
        if (at + len <= data or at >= data + 4) return null;
        const bar = f.config.bytes[f.window_cap + 4];
        const offset = f.config.get(u32, f.window_cap + 8);
        const n = f.config.get(u32, f.window_cap + 12);
        if (bar >= pci.max_bars or (n != 1 and n != 2 and n != 4) or offset % n != 0) return null;
        const size = f.config.bars[bar].size;
        if (offset >= size or n > size - offset) return null;
        return .{ .bar = @intCast(bar), .offset = offset, .len = @intCast(n) };
    }

    // BARs. An access is `out.len` or `in.len` bytes, at most 8, wholly inside the BAR.

    pub fn readBar(f: *Function, bar: u3, offset: u32, out: []u8) bool {
        @memset(out, 0);
        switch (bar) {
            0 => f.readLegacy(offset, out),
            1 => f.readTable(offset, out),
            4 => switch (offset & 0x3000) {
                common_at => f.readCommon(offset, out),
                isr_at => if (offset == isr_at) {
                    out[0] = f.readIsr();
                },
                device_at => f.core.readConfig(offset - device_at, out),
                else => {},
            },
            else => return false,
        }
        return true;
    }

    /// Returns a queue that was notified and has more requests than were served.
    pub fn writeBar(f: *Function, bar: u3, offset: u32, in: []const u8) ?u16 {
        switch (bar) {
            0 => return f.writeLegacy(offset, in),
            1 => f.writeTable(offset, in),
            4 => switch (offset & 0x3000) {
                common_at => f.writeCommon(offset, in),
                notify_at => if (offset % 4 == 0) return f.notify(@intCast((offset - notify_at) / 4)),
                else => {},
            },
            else => {},
        }
        return null;
    }

    pub fn notify(f: *Function, queue: u16) ?u16 {
        return if (f.core.notify(queue)) queue else null;
    }

    fn vectorOf(v: u16) u16 {
        return if (v < vectors) v else no_vector;
    }

    fn readCommon(f: *Function, offset: u32, out: []u8) void {
        var r: [common_size]u8 = @splat(0);
        const c = &f.core;
        const offered = c.offered();
        const half = struct {
            fn of(v: u64, select: u32) u32 {
                return switch (select) {
                    0 => @truncate(v),
                    1 => @truncate(v >> 32),
                    else => 0,
                };
            }
        }.of;
        std.mem.writeInt(u32, r[0..4], f.device_select, .little);
        std.mem.writeInt(u32, r[4..8], half(offered, f.device_select), .little);
        std.mem.writeInt(u32, r[8..12], f.driver_select, .little);
        std.mem.writeInt(u32, r[12..16], half(c.driver_features, f.driver_select), .little);
        std.mem.writeInt(u16, r[16..18], f.config_vector, .little);
        std.mem.writeInt(u16, r[18..20], @intCast(c.device.queues.len), .little);
        r[20] = c.status;
        std.mem.writeInt(u16, r[22..24], f.queue_select, .little);
        if (c.queue(f.queue_select)) |q| {
            std.mem.writeInt(u16, r[24..26], q.size, .little);
            std.mem.writeInt(u16, r[26..28], f.queue_vector[f.queue_select], .little);
            std.mem.writeInt(u16, r[28..30], @intFromBool(q.enabled), .little);
            std.mem.writeInt(u16, r[30..32], f.queue_select, .little);
            std.mem.writeInt(u64, r[32..40], q.desc_addr, .little);
            std.mem.writeInt(u64, r[40..48], q.avail_addr, .little);
            std.mem.writeInt(u64, r[48..56], q.used_addr, .little);
        }
        if (offset >= r.len) return;
        const n = @min(out.len, r.len - offset);
        @memcpy(out[0..n], r[offset..][0..n]);
    }

    fn writeCommon(f: *Function, offset: u32, in: []const u8) void {
        const c = &f.core;
        // Fields are written whole (section 4.1.3), a 64-bit one also as two halves.
        switch (in.len) {
            1 => if (offset == 20) f.setStatus(in[0], false),
            2 => {
                const v = std.mem.readInt(u16, in[0..2], .little);
                switch (offset) {
                    16 => f.config_vector = vectorOf(v),
                    22 => f.queue_select = v,
                    24 => c.setQueueSize(f.queue_select, v),
                    26 => if (f.queue_select < c.device.queues.len) {
                        f.queue_vector[f.queue_select] = vectorOf(v);
                    },
                    28 => if (v == 1) c.enableQueue(f.queue_select),
                    else => {},
                }
            },
            4 => {
                const v = std.mem.readInt(u32, in[0..4], .little);
                switch (offset) {
                    0 => f.device_select = v,
                    8 => f.driver_select = v,
                    12 => if (f.driver_select < 2) c.setDriverFeatures(f.driver_select == 1, v),
                    32, 36, 40, 44, 48, 52 => {
                        const q = c.queue(f.queue_select) orelse return;
                        if (q.enabled) return;
                        setHalf(address(q, offset), offset % 8 == 4, v);
                    },
                    else => {},
                }
            },
            8 => switch (offset) {
                32, 40, 48 => {
                    f.writeCommon(offset, in[0..4]);
                    f.writeCommon(offset + 4, in[4..8]);
                },
                else => {},
            },
            else => {},
        }
    }

    fn address(q: *virtq.Queue, offset: u32) *u64 {
        return switch (offset) {
            32, 36 => &q.desc_addr,
            40, 44 => &q.avail_addr,
            else => &q.used_addr,
        };
    }

    fn setHalf(a: *u64, high: bool, v: u32) void {
        a.* = if (high) (a.* & 0xffff_ffff) | @as(u64, v) << 32 else (a.* & ~@as(u64, 0xffff_ffff)) | v;
    }

    fn readTable(f: *Function, offset: u32, out: []u8) void {
        var r: [16 * vectors]u8 = undefined;
        var pending: [8]u8 = @splat(0);
        for (f.table, 0..) |v, i| {
            const e = r[16 * i ..][0..16];
            std.mem.writeInt(u64, e[0..8], v.address, .little);
            std.mem.writeInt(u32, e[8..12], v.data, .little);
            std.mem.writeInt(u32, e[12..16], @intFromBool(v.masked), .little);
            if (v.pending) pending[0] |= @as(u8, 1) << @intCast(i);
        }
        const from: []const u8, const at = if (offset >= pba_at) .{ &pending, offset - pba_at } else .{ &r, offset };
        if (at >= from.len) return;
        const n = @min(out.len, from.len - at);
        @memcpy(out[0..n], from[at..][0..n]);
    }

    fn writeTable(f: *Function, offset: u32, in: []const u8) void {
        if (in.len == 8) {
            f.writeTable(offset, in[0..4]);
            return f.writeTable(offset + 4, in[4..8]);
        }
        if (in.len != 4 or offset % 4 != 0 or offset / 16 >= vectors) return;
        const v = &f.table[offset / 16];
        const value = std.mem.readInt(u32, in[0..4], .little);
        switch (offset % 16) {
            0 => setHalf(&v.address, false, value & ~@as(u32, 3)),
            4 => setHalf(&v.address, true, value),
            8 => v.data = value,
            else => {
                v.masked = value & 1 != 0;
                f.sendPending();
            },
        }
    }

    // The interface from before 1.0 (section 4.1.4).

    fn legacyConfigAt(f: *const Function) u32 {
        return if (f.msixOn()) 24 else 20;
    }

    fn readLegacy(f: *Function, offset: u32, out: []u8) void {
        const config_at = f.legacyConfigAt();
        if (offset >= config_at) return f.core.readConfig(offset - config_at, out);
        const c = &f.core;
        const q = c.queue(f.queue_select);
        const v: u32 = switch (offset) {
            0 => @truncate(c.offered()),
            4 => @truncate(c.driver_features),
            8 => if (q != null and q.?.enabled) @truncate(q.?.desc_addr >> 12) else 0,
            12 => if (q) |x| x.size else 0,
            14 => f.queue_select,
            18 => c.status,
            19 => f.readIsr(),
            20 => f.config_vector,
            22 => if (q != null) f.queue_vector[f.queue_select] else no_vector,
            else => 0,
        };
        var b: [8]u8 = @splat(0);
        std.mem.writeInt(u32, b[0..4], v, .little);
        @memcpy(out, b[0..out.len]);
    }

    fn writeLegacy(f: *Function, offset: u32, in: []const u8) ?u16 {
        if (offset >= f.legacyConfigAt()) return null;
        const c = &f.core;
        switch (in.len) {
            1 => if (offset == 18) f.setStatus(in[0], true),
            2 => {
                const v = std.mem.readInt(u16, in[0..2], .little);
                switch (offset) {
                    14 => f.queue_select = v,
                    16 => return f.notify(v),
                    20 => f.config_vector = vectorOf(v),
                    22 => if (f.queue_select < c.device.queues.len) {
                        f.queue_vector[f.queue_select] = vectorOf(v);
                    },
                    else => {},
                }
            },
            4 => {
                const v = std.mem.readInt(u32, in[0..4], .little);
                switch (offset) {
                    4 => c.setDriverFeatures(false, v),
                    8 => f.placeLegacyQueue(v),
                    else => {},
                }
            },
            else => {},
        }
        return null;
    }

    /// Page number `pfn` of a queue whose areas follow each other; 0 takes it away.
    fn placeLegacyQueue(f: *Function, pfn: u32) void {
        const c = &f.core;
        const q = c.queue(f.queue_select) orelse return;
        if (pfn == 0) {
            q.* = .{ .size = c.device.queues[f.queue_select] };
            return;
        }
        if (q.enabled) return;
        const n: u64 = q.size;
        q.desc_addr = @as(u64, pfn) << 12;
        q.avail_addr = q.desc_addr + 16 * n;
        q.used_addr = std.mem.alignForward(u64, q.avail_addr + 6 + 2 * n, 4096);
        c.enableQueue(f.queue_select);
    }
};
