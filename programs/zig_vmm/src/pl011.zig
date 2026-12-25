//! ARM's PL011 UART and PL031 clock, as their technical reference manuals (DDI 0183 and
//! DDI 0224) describe them, without modem lines, errors, DMA or timing.

const std = @import("std");

/// The identification registers of a PrimeCell, at the end of its page, where Linux's AMBA
/// bus looks for them.
fn identity(id: [8]u8, offset: u32) u32 {
    return if (offset >= 0xfe0 and offset < 0x1000 and offset % 4 == 0) id[(offset - 0xfe0) / 4] else 0;
}

pub const Pl011 = struct {
    ctx: *anyopaque,
    /// Where the guest's output goes. It is the guest's: escape sequences and all.
    write: *const fn (ctx: *anyopaque, bytes: []const u8) void,
    level: *const fn (ctx: *anyopaque, asserted: bool) void,

    integer_divisor: u16 = 0,
    fraction_divisor: u6 = 0,
    line_control: u8 = 0,
    control: u16 = 0x300,
    fifo_level: u6 = 0x12,
    mask: u11 = 0,
    /// The transmitter's interrupt, set when it became empty.
    sent: bool = false,
    asserted: bool = false,
    /// More than the chip's 16 or 32 bytes, so that typing survives a slow guest.
    input: [256]u8 = undefined,
    first: u8 = 0,
    held: u16 = 0,

    const int_receive = 1 << 4;
    const int_transmit = 1 << 5;
    const int_timeout = 1 << 6;
    const loop = 1 << 7;

    fn raw(p: *const Pl011) u11 {
        // What is received has waited long enough at once.
        return @as(u11, if (p.held > 0) int_receive | int_timeout else 0) | @as(u11, if (p.sent) int_transmit else 0);
    }

    pub fn in(p: *Pl011, offset: u32) u32 {
        const v: u32 = switch (offset) {
            0x000 => p.take(),
            0x018 => 0x80 | @as(u32, if (p.held == 0) 0x10 else 0) | @as(u32, if (p.room() == 0) 0x40 else 0),
            0x024 => p.integer_divisor,
            0x028 => p.fraction_divisor,
            0x02c => p.line_control,
            0x030 => p.control,
            0x034 => p.fifo_level,
            0x038 => p.mask,
            0x03c => p.raw(),
            0x040 => p.raw() & p.mask,
            else => identity(.{ 0x11, 0x10, 0x14, 0x00, 0x0d, 0xf0, 0x05, 0xb1 }, offset),
        };
        p.update();
        return v;
    }

    pub fn out(p: *Pl011, offset: u32, v: u32) void {
        switch (offset) {
            0x000 => {
                const b: u8 = @truncate(v);
                if (p.control & loop != 0) _ = p.receive(&.{b}) else p.write(p.ctx, &.{b});
                p.sent = true;
            },
            0x024 => p.integer_divisor = @truncate(v),
            0x028 => p.fraction_divisor = @truncate(v),
            0x02c => p.line_control = @truncate(v),
            0x030 => p.control = @truncate(v),
            0x034 => p.fifo_level = @truncate(v),
            0x038 => p.mask = @truncate(v),
            0x044 => if (v & int_transmit != 0) {
                p.sent = false;
            },
            else => {},
        }
        p.update();
    }

    fn take(p: *Pl011) u8 {
        if (p.held == 0) return 0;
        const v = p.input[p.first];
        p.first +%= 1;
        p.held -= 1;
        return v;
    }

    fn update(p: *Pl011) void {
        const want = p.raw() & p.mask != 0;
        if (want == p.asserted) return;
        p.asserted = want;
        p.level(p.ctx, want);
    }

    /// How many bytes `receive` would take now.
    pub fn room(p: *const Pl011) usize {
        return p.input.len - p.held;
    }

    /// Input for the guest. Returns how much of it was taken.
    pub fn receive(p: *Pl011, bytes: []const u8) usize {
        const n = @min(bytes.len, p.room());
        for (bytes[0..n]) |b| {
            p.input[p.first +% @as(u8, @truncate(p.held))] = b;
            p.held += 1;
        }
        p.update();
        return n;
    }
};

/// The clock. It cannot be set, and its alarm never rings.
pub const Pl031 = struct {
    pub fn in(offset: u32, unix_seconds: u64) u32 {
        return switch (offset) {
            0x000 => @truncate(unix_seconds),
            0x00c => 1, // it runs
            else => identity(.{ 0x31, 0x10, 0x04, 0x00, 0x0d, 0xf0, 0x05, 0xb1 }, offset),
        };
    }
};

const testing = std.testing;

const Probe = struct {
    sent: [16]u8 = undefined,
    len: usize = 0,
    line: bool = false,

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        @memcpy(p.sent[p.len..][0..bytes.len], bytes);
        p.len += bytes.len;
    }
    fn level(ctx: *anyopaque, asserted: bool) void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        std.debug.assert(p.line != asserted);
        p.line = asserted;
    }
};

test "pl011: output, input and the interrupt" {
    var probe: Probe = .{};
    var u: Pl011 = .{ .ctx = &probe, .write = Probe.write, .level = Probe.level };
    try testing.expectEqual(@as(u32, 0x90), u.in(0x18)); // both FIFOs empty
    u.out(0x38, 0x70);
    try testing.expect(!probe.line);
    u.out(0, 'a');
    try testing.expectEqualStrings("a", probe.sent[0..probe.len]);
    try testing.expectEqual(@as(u32, 0x20), u.in(0x40));
    try testing.expect(probe.line);
    u.out(0x44, 0x20);
    try testing.expect(!probe.line);

    var many: [300]u8 = undefined;
    for (&many, 0..) |*b, i| b.* = @truncate(i);
    try testing.expectEqual(@as(usize, 256), u.receive(&many));
    try testing.expectEqual(@as(u32, 0xc0), u.in(0x18)); // receive FIFO full
    try testing.expectEqual(@as(u32, 0x50), u.in(0x40));
    u.out(0x44, 0x7ff); // what is there stays until it is read
    try testing.expect(probe.line);
    for (0..256) |i| try testing.expectEqual(@as(u32, @intCast(i)), u.in(0));
    try testing.expect(!probe.line);
    try testing.expectEqual(@as(u32, 0), u.in(0));
    u.out(0x38, 0);
    try testing.expectEqual(@as(usize, 1), u.receive("x"));
    try testing.expect(!probe.line); // masked
}

test "the PrimeCells say what they are" {
    var probe: Probe = .{};
    var u: Pl011 = .{ .ctx = &probe, .write = Probe.write, .level = Probe.level };
    // Part number, designer (0x41: ARM) and the PrimeCell number, from the two manuals.
    var uart_id: u32 = 0;
    var clock_id: u32 = 0;
    var cell: u32 = 0;
    for (0..4) |i| {
        const at: u32 = @intCast(0xfe0 + 4 * i);
        uart_id |= u.in(at) << @intCast(8 * i);
        clock_id |= Pl031.in(at, 0) << @intCast(8 * i);
        cell |= u.in(at + 16) << @intCast(8 * i);
    }
    try testing.expectEqual(@as(u32, 0x41011), uart_id & 0xfffff);
    try testing.expectEqual(@as(u32, 0x41031), clock_id & 0xfffff);
    try testing.expectEqual(@as(u32, 0xb105f00d), cell);
    try testing.expectEqual(@as(u32, 0), u.in(0xfe2));
    try testing.expectEqual(@as(u32, 1766689200), Pl031.in(0, 1766689200));
}
