//! virtio over memory mapped registers (virtio 1.3, section 4.2). A slot speaks either
//! version 2, or version 1, the legacy interface of section 4.2.4, which is the only one
//! Zigix's arm64 drivers know. The interrupt is a level.

const std = @import("std");
const memory = @import("memory.zig");
const virtio = @import("virtio.zig");
const virtq = @import("virtq.zig");
const Core = virtio.Core;

pub const size = 0x200;
const config_at = 0x100;

pub const Line = struct {
    ctx: *anyopaque,
    level: *const fn (ctx: *anyopaque, slot: u5, asserted: bool) void,
};

pub const Slot = struct {
    core: Core,
    line: Line,
    number: u5,
    legacy: bool,
    isr: u32 = 0,
    asserted: bool = false,
    device_select: u32 = 0,
    driver_select: u32 = 0,
    queue_select: u32 = 0,
    page_size: u32 = 0,
    alignment: u32 = 0,

    /// Make the slot in place: it is pointed to from then on.
    pub fn init(s: *Slot, device: virtio.Device, mem: *const memory.Memory, line: Line, number: u5, legacy: bool) void {
        s.* = .{ .core = undefined, .line = line, .number = number, .legacy = legacy };
        s.core = .init(device, mem, .{ .ctx = s, .raise = raise });
    }

    fn raise(ctx: *anyopaque, queue: ?u16) void {
        const s: *Slot = @ptrCast(@alignCast(ctx));
        s.isr |= if (queue == null) 2 else 1;
        s.update();
    }

    fn update(s: *Slot) void {
        const want = s.isr != 0;
        if (want == s.asserted) return;
        s.asserted = want;
        s.line.level(s.line.ctx, s.number, want);
    }

    /// What is in a slot without a device: device type 0 (section 4.2.3.1.1).
    pub fn readEmpty(offset: u32, out: []u8) void {
        @memset(out, 0);
        if (out.len != 4) return;
        std.mem.writeInt(u32, out[0..4], switch (offset) {
            0x000 => magic,
            0x004 => 2,
            else => 0,
        }, .little);
    }

    const magic = 0x74726976;

    /// `out` is 1, 2, 4 or 8 bytes, wholly inside the slot.
    pub fn read(s: *Slot, offset: u32, out: []u8) void {
        if (offset >= config_at) return s.core.readConfig(offset - config_at, out);
        @memset(out, 0);
        // Registers are 32 bits wide and read whole (section 4.2.2.2).
        if (out.len != 4) return;
        const q = s.core.queue(s.queue_select);
        const v: u32 = switch (offset) {
            0x000 => magic,
            0x004 => if (s.legacy) 1 else 2,
            0x008 => @backingInt(s.core.device.type),
            0x00c => 0x4d4d565a, // "ZVMM"
            0x010 => half(if (s.legacy) s.core.offered() & 0xffff_ffff else s.core.offered(), s.device_select),
            0x034 => if (q != null) s.core.device.queues[s.queue_select] else 0,
            0x040 => if (s.legacy and q != null and q.?.enabled and s.page_size != 0) @truncate(q.?.desc_addr / s.page_size) else 0,
            0x044 => if (!s.legacy and q != null) @intFromBool(q.?.enabled) else 0,
            0x060 => s.isr,
            0x070 => s.core.status,
            // No shared memory: its length is all ones (section 4.2.2).
            0x0b0, 0x0b4, 0x0b8, 0x0bc => if (s.legacy) 0 else 0xffff_ffff,
            else => 0,
        };
        std.mem.writeInt(u32, out[0..4], v, .little);
    }

    fn half(v: u64, select: u32) u32 {
        return switch (select) {
            0 => @truncate(v),
            1 => @truncate(v >> 32),
            else => 0,
        };
    }

    /// Returns a queue that was notified and has more requests than were served.
    pub fn write(s: *Slot, offset: u32, in: []const u8) ?u16 {
        if (in.len != 4 or offset >= config_at) return null;
        const v = std.mem.readInt(u32, in[0..4], .little);
        const c = &s.core;
        switch (offset) {
            0x014 => s.device_select = v,
            0x020 => if (s.driver_select < @as(u32, if (s.legacy) 1 else 2)) c.setDriverFeatures(s.driver_select == 1, v),
            0x024 => s.driver_select = v,
            0x030 => s.queue_select = v,
            0x038 => c.setQueueSize(s.queue_select, std.math.cast(u16, v) orelse 0),
            0x050 => return if (std.math.cast(u16, v)) |q| s.notify(q) else null,
            0x064 => {
                s.isr &= ~v;
                s.update();
            },
            0x070 => {
                c.setStatus(@truncate(v), s.legacy);
                if (v & 0xff == 0) s.clear();
            },
            else => if (s.legacy) s.writeLegacy(offset, v) else s.writeModern(offset, v),
        }
        return null;
    }

    pub fn notify(s: *Slot, queue: u16) ?u16 {
        return if (s.core.notify(queue)) queue else null;
    }

    fn clear(s: *Slot) void {
        s.isr = 0;
        s.device_select = 0;
        s.driver_select = 0;
        s.queue_select = 0;
        // Not the page size: Linux writes it once, before the reset it begins with.
        s.alignment = 0;
        s.update();
    }

    fn writeModern(s: *Slot, offset: u32, v: u32) void {
        const q = s.core.queue(s.queue_select) orelse return;
        if (offset == 0x044) {
            if (v == 1) s.core.enableQueue(s.queue_select) else q.enabled = false;
            return;
        }
        // Of a queue in use, new addresses count when it is next enabled.
        const address = switch (offset) {
            0x080, 0x084 => &q.desc_addr,
            0x090, 0x094 => &q.avail_addr,
            0x0a0, 0x0a4 => &q.used_addr,
            else => return,
        };
        address.* = if (offset & 4 != 0)
            (address.* & 0xffff_ffff) | @as(u64, v) << 32
        else
            (address.* & ~@as(u64, 0xffff_ffff)) | v;
    }

    fn writeLegacy(s: *Slot, offset: u32, v: u32) void {
        const power = v != 0 and std.math.isPowerOfTwo(v) and v <= 0x1_0000;
        switch (offset) {
            0x028 => s.page_size = if (power) v else 0,
            0x03c => s.alignment = if (power) v else 0,
            0x040 => {
                if (v != 0 and (s.page_size == 0 or s.alignment == 0)) return;
                s.core.placeLegacyQueue(s.queue_select, @as(u64, v) * s.page_size, s.alignment);
            },
            else => {},
        }
    }
};
