//! A 16550A UART, as the PC16550D data sheet describes it, without modem lines or timing:
//! a byte written is sent at once.

const std = @import("std");

pub const Serial = struct {
    ctx: *anyopaque,
    /// Where the guest's output goes. It is the guest's: escape sequences and all.
    write: *const fn (ctx: *anyopaque, bytes: []const u8) void,
    /// The interrupt line.
    level: *const fn (ctx: *anyopaque, asserted: bool) void,

    enable: u8 = 0,
    line_control: u8 = 0,
    modem_control: u8 = 0,
    scratch: u8 = 0,
    divisor: u16 = 12,
    fifo: bool = false,
    /// The transmitter became empty and nobody has been told yet.
    empty_event: bool = false,
    asserted: bool = false,
    /// More than the chip's 16 bytes, so that typing survives a slow guest.
    input: [256]u8 = undefined,
    first: u8 = 0,
    held: u16 = 0,

    const Enable = struct {
        const received: u8 = 1;
        const empty: u8 = 2;
    };
    const loop: u8 = 0x10;
    const out2: u8 = 0x08;

    /// `reg`: 0 to 7.
    pub fn in(s: *Serial, reg: u3) u8 {
        const latch = s.line_control & 0x80 != 0;
        const v: u8 = switch (reg) {
            0 => if (latch) @truncate(s.divisor) else s.take(),
            1 => if (latch) @truncate(s.divisor >> 8) else s.enable,
            2 => s.identify(),
            3 => s.line_control,
            4 => s.modem_control,
            // Transmitter empty; data ready.
            5 => @as(u8, 0x60) | @intFromBool(s.held > 0),
            6 => if (s.modem_control & loop != 0)
                // RTS to CTS, DTR to DSR, OUT1 to RI, OUT2 to DCD.
                (s.modem_control & 2) << 3 | (s.modem_control & 1) << 5 | (s.modem_control & 0x0c) << 4
            else
                0xb0,
            7 => s.scratch,
        };
        s.update();
        return v;
    }

    pub fn out(s: *Serial, reg: u3, v: u8) void {
        const latch = s.line_control & 0x80 != 0;
        switch (reg) {
            0 => if (latch) {
                s.divisor = (s.divisor & 0xff00) | v;
            } else {
                if (s.modem_control & loop != 0) _ = s.receive(&.{v}) else s.write(s.ctx, &.{v});
                s.empty_event = true;
            },
            1 => if (latch) {
                s.divisor = (s.divisor & 0xff) | @as(u16, v) << 8;
            } else {
                // Asking for it while the transmitter is empty tells at once.
                if (v & Enable.empty != 0 and s.enable & Enable.empty == 0) s.empty_event = true;
                s.enable = v & 0x0f;
            },
            2 => {
                s.fifo = v & 1 != 0;
                if (v & 2 != 0) s.held = 0;
            },
            3 => s.line_control = v,
            4 => s.modem_control = v & 0x1f,
            5, 6 => {},
            7 => s.scratch = v,
        }
        s.update();
    }

    fn take(s: *Serial) u8 {
        if (s.held == 0) return 0;
        const v = s.input[s.first];
        s.first +%= 1;
        s.held -= 1;
        return v;
    }

    fn cause(s: *const Serial) u8 {
        if (s.enable & Enable.received != 0 and s.held > 0) return 4;
        if (s.enable & Enable.empty != 0 and s.empty_event) return 2;
        return 1;
    }

    fn identify(s: *Serial) u8 {
        const c = s.cause();
        if (c == 2) s.empty_event = false;
        return c | if (s.fifo) @as(u8, 0xc0) else 0;
    }

    fn update(s: *Serial) void {
        const want = s.cause() != 1 and s.modem_control & out2 != 0 and s.modem_control & loop == 0;
        if (want == s.asserted) return;
        s.asserted = want;
        s.level(s.ctx, want);
    }

    /// How many bytes `receive` would take now.
    pub fn room(s: *const Serial) usize {
        return s.input.len - s.held;
    }

    /// Input for the guest. Returns how much of it was taken.
    pub fn receive(s: *Serial, bytes: []const u8) usize {
        const n = @min(bytes.len, s.room());
        for (bytes[0..n]) |b| {
            s.input[s.first +% @as(u8, @truncate(s.held))] = b;
            s.held += 1;
        }
        s.update();
        return n;
    }
};

const testing = std.testing;

const Probe = struct {
    sent: [16]u8 = undefined,
    len: usize = 0,
    line: bool = false,
    edges: usize = 0,

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        @memcpy(p.sent[p.len..][0..bytes.len], bytes);
        p.len += bytes.len;
    }
    fn level(ctx: *anyopaque, asserted: bool) void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        p.line = asserted;
        p.edges += 1;
    }
    fn serial(p: *Probe) Serial {
        return .{ .ctx = p, .write = write, .level = level };
    }
};

// PC16550D data sheet, tables II and III: register bits, reset by DLAB, interrupt priorities.
test "received data outranks an empty transmitter, and each is reset its own way" {
    var p: Probe = .{};
    var s = p.serial();
    s.out(2, 1);
    s.out(4, 0x08);
    s.out(1, 3);
    try testing.expect(p.line);
    _ = s.receive("ab");
    try testing.expectEqual(@as(u8, 0xc4), s.in(2));
    try testing.expectEqual(@as(u8, 0x61), s.in(5));
    try testing.expectEqual(@as(u8, 'a'), s.in(0));
    try testing.expectEqual(@as(u8, 0xc4), s.in(2));
    try testing.expectEqual(@as(u8, 'b'), s.in(0));
    try testing.expectEqual(@as(u8, 0xc2), s.in(2)); // reading it resets it
    try testing.expectEqual(@as(u8, 0xc1), s.in(2));
    try testing.expect(!p.line);
    s.out(0, 'x');
    try testing.expect(p.line);
    try testing.expectEqualStrings("x", p.sent[0..p.len]);
}

test "the divisor latch hides data and interrupt enable" {
    var p: Probe = .{};
    var s = p.serial();
    s.out(1, 1);
    s.out(3, 0x80);
    s.out(0, 0x34);
    s.out(1, 0x12);
    try testing.expectEqual(@as(u8, 0x34), s.in(0));
    try testing.expectEqual(@as(u8, 0x12), s.in(1));
    s.out(3, 3);
    try testing.expectEqual(@as(u8, 1), s.in(1));
    try testing.expectEqual(@as(usize, 0), p.len);
}

test "in loopback the modem control lines come back as modem status, and data as data" {
    var p: Probe = .{};
    var s = p.serial();
    s.out(4, 0x10 | 0x0a); // what Linux's 8250 driver writes to probe
    try testing.expectEqual(@as(u8, 0x90), s.in(6) & 0xf0);
    s.out(0, 'z');
    try testing.expectEqual(@as(usize, 0), p.len);
    try testing.expectEqual(@as(u8, 'z'), s.in(0));
}

test "input past the buffer is not taken" {
    var p: Probe = .{};
    var s = p.serial();
    const many: [300]u8 = @splat('k');
    try testing.expectEqual(@as(usize, 256), s.receive(&many));
    try testing.expectEqual(@as(usize, 0), s.receive("z"));
    for (0..256) |_| try testing.expectEqual(@as(u8, 'k'), s.in(0));
    try testing.expectEqual(@as(u8, 0x60), s.in(5));
}
