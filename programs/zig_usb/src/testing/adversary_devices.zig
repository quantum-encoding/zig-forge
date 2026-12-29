//! Devices for the adversary (`adversary.zig`), one packet at a time: data toggles, halts, NAKs
//! and packet sizes are the device's own, as on a wire. Honest devices follow their
//! specifications. A device with a `Temper` lies: its descriptors are built from valid parts and
//! then bent, and each reply may be withheld, refused, cut, stretched or replaced.

const std = @import("std");
const usb = @import("../root.zig");
const hcd = usb.hcd;

/// No simulated device ever sends this byte in the data of a disk read, so finding it in a
/// buffer whose read "succeeded" means bytes were never delivered.
pub const canary: u8 = 0xc5;

pub const Packet = union(enum) {
    ack,
    data: []const u8,
    nak,
    stall,
    /// No answer, or garbage, three times over.
    err,
};

/// Chances in 256 that a reply goes wrong in each way.
pub const Temper = struct {
    mute: u8 = 0,
    stall: u8 = 0,
    err: u8 = 0,
    short: u8 = 0,
    long: u8 = 0,
    garble: u8 = 0,
    /// Wrong in meaning rather than in transport.
    lie: u8 = 0,

    pub fn random(r: std.Random) Temper {
        const few = struct {
            fn f(x: std.Random) u8 {
                return if (x.uintLessThan(u8, 3) == 0) x.uintLessThan(u8, 24) else 0;
            }
        }.f;
        return .{
            .mute = if (r.uintLessThan(u8, 6) == 0) r.uintLessThan(u8, 6) else 0,
            .stall = few(r),
            .err = few(r),
            .short = few(r),
            .long = few(r),
            .garble = few(r),
            .lie = r.uintLessThan(u8, 160),
        };
    }
};

/// The string "020000000007".
const net_address = blk: {
    var b: [26]u8 = @splat(0);
    b[0..2].* = .{ 26, 3 };
    for ("020000000007", 0..) |c, i| b[2 + 2 * i] = c;
    break :blk b;
};

pub const Kind = enum { keyboard, disk, hub, composite, network };

/// The frame number `n`, both ways: whoever gets one can tell whether it is whole.
pub fn netFrame(n: u8, buf: *[1518]u8) []u8 {
    const len = 60 + @as(usize, n) * 97 % 1459;
    for (buf[0..len], 0..) |*b, i| b.* = n +% @as(u8, @truncate(i * 3));
    return buf[0..len];
}

pub fn isNetFrame(bytes: []const u8) bool {
    var buf: [1518]u8 = undefined;
    return bytes.len > 0 and std.mem.eql(u8, bytes, netFrame(bytes[0], &buf));
}

pub const HubPort = struct {
    child: ?*Dev = null,
    powered: bool = false,
    enabled: bool = false,
    change: u16 = 0,
    reset_done: u64 = 0,
};

pub const Dev = struct {
    gpa: std.mem.Allocator,
    r: std.Random,
    kind: Kind,
    speed: hcd.Speed,
    temper: ?Temper = null,
    now: *const u64,

    device: [18]u8 = undefined,
    config: std.ArrayList(u8) = .empty,
    report: std.ArrayList(u8) = .empty,

    /// Set by Address Device; 0 while at the default address.
    slot: u8 = 0,
    configured: u8 = 0,
    mute: bool = false,

    // One bit per endpoint number, in and out.
    toggle: [2]u16 = .{ 0, 0 },
    halted: [2]u16 = .{ 0, 0 },

    // Control pipe.
    setup: hcd.Setup = undefined,
    ctl: [70000]u8 = undefined,
    ctl_len: usize = 0,
    ctl_at: usize = 0,
    ctl_stall: bool = false,
    ctl_nak: bool = false,
    ctl_err: bool = false,

    // Keyboard.
    keys: [32][8]u8 = undefined,
    keys_head: usize = 0,
    keys_tail: usize = 0,

    // Disk.
    store: []u8 = &.{},
    phase: enum { command, data_in, data_out, status, wedged } = .command,
    buf: [70000]u8 = undefined,
    buf_len: usize = 0,
    buf_at: usize = 0,
    /// Stall once this much of the data has gone.
    stall_at: usize = std.math.maxInt(usize),
    tag: u32 = 0,
    length: u32 = 0,
    write_at: usize = 0,
    status: u8 = 0,
    residue_lie: ?u32 = null,
    sense: [3]u8 = .{ 0, 0, 0 },
    capacity_last: u64 = 0,
    block_size: u32 = 512,
    /// Goes quiet for the next data stage, as a disk that lost its place does.
    lose_data: usize = 0,
    /// The next status wrapper answers another command.
    bad_status: usize = 0,
    bot_resets: usize = 0,
    bus_resets: usize = 0,

    // Hub.
    ports: [16]HubPort = @splat(.{}),
    port_count: u8 = 4,

    // Network card: frames still to be sent, where it is in this one, and what came.
    net_send: usize = 0,
    net_next: u8 = 0,
    net_at: usize = 0,
    net_buf: [4096]u8 = undefined,
    net_len: usize = 0,
    net_good: usize = 0,
    net_bad: usize = 0,
    /// What goes wrong with the next packet out and in.
    net_fault: [2]enum { none, stall, err } = .{ .none, .none },
    /// RNDIS: how many questions came, how many have had their answer, and whether it asked one itself.
    phone: bool = false,
    net_asked: u32 = 0,
    net_answered: u32 = 0,
    net_asks: bool = false,

    // What went by, for the tests.
    lost_out: usize = 0,

    pub fn deinit(self: *Dev) void {
        self.config.deinit(self.gpa);
        self.report.deinit(self.gpa);
        if (self.store.len > 0) self.gpa.free(self.store);
    }

    fn chance(self: *Dev, n: u8) bool {
        return n != 0 and self.r.int(u8) < n;
    }
    fn lies(self: *Dev) bool {
        return if (self.temper) |t| self.chance(t.lie) else false;
    }

    /// A reset on the port: back to the default address, everything forgotten.
    pub fn busReset(self: *Dev) void {
        self.slot = 0;
        self.configured = 0;
        self.toggle = .{ 0, 0 };
        self.halted = .{ 0, 0 };
        self.phase = .command;
        self.lose_data = 0;
        self.net_at = 0;
        self.net_len = 0;
        self.bus_resets += 1;
        if (self.temper != null and self.chance(200)) self.mute = false;
        if (self.kind == .hub) for (&self.ports) |*p| {
            p.powered = false;
            p.enabled = false;
            p.change = 0;
        };
    }

    pub fn hubLike(self: *const Dev) bool {
        return self.kind == .hub or self.temper != null;
    }

    pub fn plug(self: *Dev, n: usize, child: ?*Dev) void {
        const p = &self.ports[n];
        if (child) |c| c.busReset();
        p.child = child;
        p.enabled = child != null and self.speed.isSuper() and p.powered;
        p.change |= 1;
    }

    // ---- descriptors ----

    fn le(v: u16) [2]u8 {
        return .{ @truncate(v), @truncate(v >> 8) };
    }

    pub fn describe(self: *Dev) !void {
        const r = self.r;
        const mps0: u8 = switch (self.speed) {
            .low => 8,
            .full => ([_]u8{ 8, 16, 32, 64 })[r.uintLessThan(usize, 4)],
            .high => 64,
            else => 9,
        };
        const version: u16 = if (self.speed.isSuper()) 0x320 else 0x200;
        self.device = .{ 18, 1, @truncate(version), @truncate(version >> 8), 0, 0, 0, mps0, 0x34, 0x12, @intFromEnum(self.kind), 0, 0, 1, 1, 2, 0, 1 };
        self.config.clearRetainingCapacity();
        try self.config.appendSlice(self.gpa, &.{ 9, 2, 0, 0, 0, 1, 0, 0x80, 50 });
        self.report.clearRetainingCapacity();
        var n: u8 = 0;
        switch (self.kind) {
            .keyboard => {
                try self.report.appendSlice(self.gpa, &usb.hid_report.boot_keyboard);
                try self.interface(0, .keyboard, 1);
                n = 1;
            },
            .disk => {
                try self.interface(0, .disk, 1);
                n = 1;
            },
            .hub => {
                self.device[4] = 9;
                try self.interface(0, .hub, 1);
                n = 1;
            },
            .network => {
                try self.networkInterfaces();
                n = 2;
            },
            .composite => {
                n = r.intRangeAtMost(u8, 1, 10);
                try self.randomReport();
                for (0..n) |i| {
                    const k: Kind = switch (r.uintLessThan(u8, 8)) {
                        0, 1, 2, 3 => .keyboard,
                        4, 5 => .disk,
                        6 => .hub,
                        else => .composite,
                    };
                    try self.interface(@intCast(i), k, @intCast(1 + i % 15));
                }
            },
        }
        self.config.items[4] = n;
        self.config.items[2..4].* = le(@intCast(self.config.items.len));
        if (self.temper != null) self.bend();
    }

    fn interface(self: *Dev, number: u8, kind: Kind, ep: u8) !void {
        const c = &self.config;
        const eps: u8 = if (kind == .disk) 2 else if (kind == .composite) 0 else 1;
        const class: [3]u8 = switch (kind) {
            .keyboard => .{ 3, if (self.r.boolean()) 1 else 0, self.r.uintLessThan(u8, 3) },
            .disk => .{ 8, 6, 0x50 },
            .hub => .{ 9, 0, 0 },
            .composite => .{ 255, 0, 0 },
            .network => unreachable,
        };
        try c.appendSlice(self.gpa, &.{ 9, 4, number, 0, eps, class[0], class[1], class[2], 0 });
        if (kind == .keyboard) try c.appendSlice(self.gpa, &([_]u8{ 9, 0x21, 0x11, 1, 0, 1, 0x22 } ++ le(@intCast(self.report.items.len))));
        const interrupt = kind != .disk;
        const mps: u16 = switch (self.speed) {
            .low => 8,
            .full => if (interrupt) 16 else 64,
            .high => if (interrupt) 64 else 512,
            else => if (interrupt) 64 else 1024,
        };
        for (0..eps) |i| {
            const address = if (i == 0) ep | 0x80 else ep;
            try c.appendSlice(self.gpa, &([_]u8{ 7, 5, address, if (interrupt) 3 else 2 } ++ le(mps) ++ [_]u8{4}));
            if (self.speed.isSuper()) try c.appendSlice(self.gpa, &.{ 6, 0x30, 0, 0, @truncate(mps), @truncate(mps >> 8) });
        }
    }

    fn networkInterfaces(self: *Dev) !void {
        const c = &self.config;
        const g = self.gpa;
        const ss = self.speed.isSuper();
        const mps: u16 = switch (self.speed) {
            .low => 8,
            .full => 64,
            .high => 512,
            else => 1024,
        };
        self.phone = self.temper != null and self.r.boolean();
        if (self.phone) {
            try c.appendSlice(g, &.{ 9, 4, 0, 0, 1, 0xe0, 1, 3, 0 });
        } else try c.appendSlice(g, &.{ 9, 4, 0, 0, 1, 2, 6, 0, 0, 5, 0x24, 0, 0x10, 1, 5, 0x24, 6, 0, 1, 13, 0x24, 15, 4, 0, 0, 0, 0, 0xea, 5, 0, 0, 0 });
        try c.appendSlice(g, &.{ 7, 5, 0x83, 3, 16, 0, 4 });
        if (ss) try c.appendSlice(g, &.{ 6, 0x30, 0, 0, 16, 0 });
        if (!self.phone) try c.appendSlice(g, &.{ 9, 4, 1, 0, 0, 10, 0, 0, 0 });
        try c.appendSlice(g, &.{ 9, 4, 1, @intFromBool(!self.phone), 2, 10, 0, 0, 0 });
        for ([_]u8{ 0x81, 2 }) |address| {
            try c.appendSlice(g, &([_]u8{ 7, 5, address, 2 } ++ le(mps) ++ [_]u8{0}));
            if (ss) try c.appendSlice(g, &.{ 6, 0x30, 0, 0, 0, 0 });
        }
    }

    const interesting = [_]u8{ 0, 1, 2, 3, 7, 8, 9, 0x0f, 0x10, 0x3f, 0x40, 0x7f, 0x80, 0x81, 0x8f, 0xfe, 0xff };

    /// Bends valid descriptors where it hurts: lengths, counts, addresses, packet sizes.
    fn bend(self: *Dev) void {
        const r = self.r;
        if (r.uintLessThan(u8, 8) == 0) self.device[r.uintLessThan(usize, 18)] = self.byte();
        if (r.uintLessThan(u8, 3) != 0) return;
        for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
            const i = r.uintLessThan(usize, self.config.items.len);
            self.config.items[i] = self.byte();
        }
        if (self.report.items.len > 0 and r.boolean()) self.report.items[r.uintLessThan(usize, self.report.items.len)] = self.byte();
    }

    fn byte(self: *Dev) u8 {
        return if (self.r.boolean()) interesting[self.r.uintLessThan(usize, interesting.len)] else self.r.int(u8);
    }

    /// Report descriptors out of well-formed items in an order that mostly makes sense.
    pub fn randomReport(self: *Dev) !void {
        const r = self.r;
        const items = &self.report;
        const g = self.gpa;
        try items.appendSlice(g, &.{ 5, 1, 9, ([_]u8{ 1, 2, 6 })[r.uintLessThan(usize, 3)], 0xa1, 1 });
        var depth: usize = 1;
        for (0..r.intRangeAtMost(usize, 1, 40)) |_| switch (r.uintLessThan(u8, 14)) {
            0 => try items.appendSlice(g, &.{ 5, ([_]u8{ 1, 7, 8, 9, 12 })[r.uintLessThan(usize, 5)] }),
            1 => try items.appendSlice(g, &.{ 0x15, self.byte() }),
            2 => try items.appendSlice(g, &.{ 0x25, self.byte() }),
            3 => try items.appendSlice(g, &([_]u8{0x27} ++ [_]u8{ r.int(u8), r.int(u8), r.int(u8), r.int(u8) })),
            4 => try items.appendSlice(g, &.{ 0x75, ([_]u8{ 1, 1, 8, 16, 32, 33, 3 })[r.uintLessThan(usize, 7)] }),
            5 => try items.appendSlice(g, &.{ 0x95, r.uintLessThan(u8, 40) }),
            6 => try items.appendSlice(g, &.{ 0x85, r.uintLessThan(u8, 4) }),
            7 => try items.appendSlice(g, &.{ 0x19, r.uintLessThan(u8, 0x40), 0x29, self.byte() }),
            8 => try items.appendSlice(g, &([_]u8{0x1b} ++ [_]u8{ r.int(u8), 0, 7, 0 } ++ [_]u8{ 0x2b, 0xff, 0xff, 7, 0 })),
            9 => try items.appendSlice(g, &.{ 9, 0x30 + r.uintLessThan(u8, 10) }),
            10, 11 => try items.appendSlice(g, &.{ 0x81, r.uintLessThan(u8, 8) }),
            12 => try items.appendSlice(g, &.{ 0x91, 2 }),
            else => if (r.boolean()) {
                try items.appendSlice(g, &.{ 0xa1, 1 });
                depth += 1;
            } else try items.append(g, ([_]u8{ 0xa4, 0xb4 })[r.uintLessThan(usize, 2)]),
        };
        try items.appendSlice(g, &.{ 0x75, 8, 0x95, 8, 5, 7, 0x19, 0, 0x29, 0xff, 0x15, 0, 0x26, 0xff, 0, 0x81, 0 });
        for (0..depth) |_| try items.append(g, 0xc0);
    }

    // ---- the control pipe ----

    pub fn onSetup(self: *Dev, s: hcd.Setup) Packet {
        if (self.mute) return .err;
        self.setup = s;
        self.ctl_len = 0;
        self.ctl_at = 0;
        self.ctl_stall = false;
        self.ctl_nak = false;
        self.ctl_err = false;
        self.halted[0] &= ~@as(u16, 1);
        if (!self.answer(s)) self.ctl_stall = true;
        self.ctl_len = @min(self.ctl_len, s.length);
        if (self.temper) |t| {
            if (self.chance(t.mute)) self.ctl_nak = true;
            if (self.chance(t.stall)) self.ctl_stall = true;
            if (self.chance(t.err)) self.ctl_err = true;
            if (self.chance(t.garble) and self.ctl_len > 0) self.ctl[self.r.uintLessThan(usize, self.ctl_len)] = self.byte();
            if (self.chance(t.short)) self.ctl_len = self.r.uintAtMost(usize, self.ctl_len);
            if (self.chance(t.long)) self.ctl_len = @as(usize, s.length) + self.r.uintLessThan(usize, 80);
        }
        return .ack;
    }

    fn give(self: *Dev, b: []const u8) bool {
        @memcpy(self.ctl[0..b.len], b);
        self.ctl_len = b.len;
        return true;
    }

    fn answer(self: *Dev, s: hcd.Setup) bool {
        const kind: u8 = @truncate(s.value >> 8);
        switch (s.request_type & 0x60) {
            0 => switch (s.request) {
                6 => switch (kind) {
                    1 => return self.give(&self.device),
                    2 => {
                        // The second reading need not agree with the first.
                        if (self.lies() and self.r.uintLessThan(u8, 12) == 0) self.describe() catch return false;
                        return self.give(self.config.items);
                    },
                    3 => return switch (@as(u8, @truncate(s.value))) {
                        0 => self.give(&.{ 4, 3, 9, 4 }),
                        4 => self.give(&net_address),
                        else => self.give(&.{ 10, 3, 'T', 0, 'e', 0, 's', 0, 't', 0 }),
                    },
                    0x22 => return self.report.items.len > 0 and self.give(self.report.items),
                    else => return false,
                },
                9 => {
                    self.configured = @truncate(s.value);
                    self.net_asked = 0;
                    self.net_answered = 0;
                    self.net_asks = false;
                    self.toggle = .{ 0, 0 };
                    self.halted = .{ 0, 0 };
                    return true;
                },
                1 => {
                    if (s.request_type == 2 and s.value == 0) {
                        // USB 2.0 §9.4.5: the toggle starts over whether or not it was halted.
                        const m = @as(u16, 1) << @intCast(s.index & 15);
                        const side: usize = @intFromBool(s.index & 0x80 != 0);
                        self.toggle[side] &= ~m;
                        self.halted[side] &= ~m;
                    }
                    return true;
                },
                // The halts and the counting of the setting's endpoints start over (USB 2.0 §9.1.1.5).
                11 => {
                    self.toggle = .{ 0, 0 };
                    self.halted = .{ 0, 0 };
                    return self.kind == .network;
                },
                else => return false,
            },
            0x20 => {
                if (s.request_type & 0x1f == 1 or !self.hubLike()) return self.classInterface(s);
                return self.hubRequest(s);
            },
            else => return false,
        }
    }

    fn classInterface(self: *Dev, s: hcd.Setup) bool {
        return switch (s.request) {
            0xfe => self.temper != null and self.give(&.{self.r.uintLessThan(u8, 20)}),
            0xff => blk: {
                self.bot_resets += 1;
                self.phase = .command;
                break :blk true;
            },
            9, 11 => true,
            0x43 => self.kind == .network,
            0 => blk: {
                if (self.net_asks) self.net_asks = false else self.net_asked += 1;
                break :blk self.phone;
            },
            1 => self.phone and self.phoneSays(),
            else => false,
        };
    }

    /// Mostly the answer that is waited for, so that most phones get as far as frames.
    fn phoneSays(self: *Dev) bool {
        const id = self.net_asked;
        var m: [13]u32 = @splat(0);
        var len: u32 = 16;
        switch (self.r.uintLessThan(u8, 16)) {
            0 => return self.give(&.{0}),
            1 => return self.give(self.noise(self.r.uintAtMost(usize, 256))),
            2 => {
                m[0..3].* = .{ 8, 12, self.r.int(u32) };
                len = 12;
                self.net_asks = true;
            },
            3 => {
                m[0..3].* = .{ 7, 20, 0x4001_000b + @as(u32, self.r.int(u1)) };
                len = 20;
            },
            4 => m[0..4].* = .{ 0x8000_0005, 16, self.r.int(u32), 0 },
            else => {
                switch (self.net_answered) {
                    0 => {
                        m[0..10].* = .{ 0x8000_0002, 52, id, 0, 1, 0, 1, 0, 1, if (self.r.uintLessThan(u8, 4) == 0) self.r.int(u32) else 1558 };
                        len = 52;
                    },
                    1 => {
                        m[0..8].* = .{ 0x8000_0004, 30, id, 0, 6, 16, 0x0000_5002, 0x01ab };
                        len = 30;
                    },
                    else => m[0..4].* = .{ 0x8000_0005, 16, id, 0 },
                }
                self.net_answered += 1;
            },
        }
        for (&m) |*w| w.* = std.mem.nativeToLittle(u32, w.*);
        return self.give(std.mem.asBytes(&m)[0..len]);
    }

    fn hubRequest(self: *Dev, s: hcd.Setup) bool {
        const ss = self.speed.isSuper();
        const lie = self.lies();
        switch (s.request) {
            6 => {
                const n = if (lie) self.byte() else self.port_count;
                if (ss) return self.give(&.{ 12, 0x2a, n, 0, 0, 10, 0, 0, 0, 0, 0, 0 });
                return self.give(&.{ 9, 0x29, n, 0x20, 0, if (lie) self.byte() else 10, 0, 0, 0xff });
            },
            12 => return true,
            else => {},
        }
        const n = s.index & 0xff;
        if (s.request_type & 0x1f != 3 or n == 0 or n > 15 or (n > self.port_count and self.temper == null)) return false;
        const p = &self.ports[n];
        switch (s.request) {
            0 => {
                var status: u16 = 0;
                if (p.reset_done != 0 and self.now.* >= p.reset_done) {
                    p.reset_done = 0;
                    p.enabled = p.child != null;
                    if (p.child) |c| c.busReset();
                    p.change |= 0x10;
                }
                if (p.powered) {
                    status |= if (ss) 0x200 else 0x100;
                    if (p.reset_done != 0) status |= 0x10;
                    if (p.child) |c| {
                        status |= 1;
                        if (p.enabled) status |= 2;
                        if (!ss) status |= switch (c.speed) {
                            .low => 0x200,
                            .high => 0x400,
                            else => 0,
                        };
                    }
                }
                var change = p.change;
                if (lie) switch (self.r.uintLessThan(u8, 4)) {
                    0 => status = self.r.int(u16),
                    1 => change = self.r.int(u16),
                    2 => change |= 1,
                    else => status ^= @as(u16, 1) << self.r.int(u4),
                };
                return self.give(&(le(status) ++ le(change)));
            },
            3 => switch (s.value) {
                8 => {
                    if (!p.powered and p.child != null) {
                        p.change |= 1;
                        p.enabled = ss;
                    }
                    p.powered = true;
                },
                4 => {
                    p.enabled = false;
                    p.reset_done = self.now.* + 12_000_000;
                },
                else => return false,
            },
            1 => switch (s.value) {
                1 => p.enabled = false,
                16...20 => p.change &= ~(@as(u16, 1) << @intCast(s.value - 16)),
                25 => p.change &= ~@as(u16, 0x40),
                26 => p.change &= ~@as(u16, 0x80),
                29 => p.change &= ~@as(u16, 0x20),
                else => return false,
            },
            else => return false,
        }
        return true;
    }

    /// The next packet of a control read's data stage.
    pub fn ctlIn(self: *Dev, mps: usize) Packet {
        if (self.mute or self.ctl_err) return .err;
        if (self.ctl_stall) return .stall;
        if (self.ctl_nak) return .nak;
        const n = @min(mps, self.ctl_len - self.ctl_at);
        defer self.ctl_at += n;
        return .{ .data = self.ctl[self.ctl_at..][0..n] };
    }

    pub fn ctlOut(self: *Dev, _: []const u8) Packet {
        return self.ctlStatus();
    }

    pub fn ctlStatus(self: *Dev) Packet {
        if (self.mute or self.ctl_err) return .err;
        if (self.ctl_stall) return .stall;
        if (self.ctl_nak) return .nak;
        return .ack;
    }

    // ---- other pipes ----

    /// The toggle the next packet carries is `toggle[1]`; the caller compares and flips.
    pub fn in(self: *Dev, ep: u4, mps: usize) Packet {
        if (self.mute) return .err;
        if (self.configured == 0) return .err;
        if (self.halted[1] >> ep & 1 != 0) return .stall;
        if (self.temper) |t| {
            if (self.chance(t.mute)) self.mute = self.r.boolean();
            if (self.chance(t.stall)) {
                self.halted[1] |= @as(u16, 1) << ep;
                return .stall;
            }
            if (self.chance(t.err)) return .err;
            if (self.chance(t.long)) return .{ .data = self.noise(mps + 1 + self.r.uintLessThan(usize, 8)) };
        }
        return switch (self.kind) {
            .keyboard => {
                if (self.temper != null) return if (self.r.uintLessThan(u8, 4) == 0) .{ .data = self.noise(@min(mps, 8)) } else .nak;
                if (self.keys_head == self.keys_tail) return .nak;
                defer self.keys_head += 1;
                return .{ .data = &self.keys[self.keys_head % 32] };
            },
            .hub => self.hubStatus(),
            .disk => self.diskIn(ep, mps),
            .network => self.netIn(ep, mps),
            .composite => switch (self.r.uintLessThan(u8, 8)) {
                0, 1, 2 => .nak,
                3 => self.diskIn(ep, mps),
                4 => self.hubStatus(),
                else => .{ .data = self.noise(self.r.uintAtMost(usize, mps)) },
            },
        };
    }

    fn noise(self: *Dev, n: usize) []const u8 {
        const b = self.ctl[60000..][0..n];
        for (b) |*x| x.* = if (self.r.boolean()) self.r.uintLessThan(u8, 8) else self.r.int(u8);
        for (b) |*x| if (x.* == canary) {
            x.* = 0;
        };
        return b;
    }

    fn hubStatus(self: *Dev) Packet {
        var map: u16 = 0;
        for (self.ports[1..], 1..) |*p, n| {
            if (p.change != 0 or (p.reset_done != 0 and self.now.* >= p.reset_done)) map |= @as(u16, 1) << @intCast(n);
        }
        if (self.lies() and self.r.uintLessThan(u8, 4) == 0) map = self.r.int(u16);
        if (map == 0) return .nak;
        self.ctl[69000..69002].* = le(map);
        return .{ .data = self.ctl[69000..69002] };
    }

    pub fn out(self: *Dev, ep: u4, data: []const u8, mps: usize) Packet {
        if (self.mute or self.configured == 0) return .err;
        if (self.halted[0] >> ep & 1 != 0) return .stall;
        if (self.temper) |t| {
            if (self.chance(t.stall)) {
                self.halted[0] |= @as(u16, 1) << ep;
                return .stall;
            }
            if (self.chance(t.err)) return .err;
        }
        if (self.kind == .network) return self.netOut(ep, data, mps);
        return if (self.kind == .keyboard or self.kind == .hub) .stall else self.diskOut(ep, data, mps);
    }

    // ---- network card ----

    fn netFault(self: *Dev, ep: u4, in_: bool) ?Packet {
        const f = &self.net_fault[@intFromBool(in_)];
        defer f.* = .none;
        return switch (f.*) {
            .none => null,
            .stall => self.haltPipe(ep, in_),
            .err => .err,
        };
    }

    fn netIn(self: *Dev, ep: u4, mps: usize) Packet {
        if (ep == 3) {
            if (self.temper == null or self.r.uintLessThan(u8, 8) != 0) return .nak;
            const n = self.noise(@min(mps, 16));
            if (n.len >= 8 and self.r.boolean()) @memcpy(self.ctl[60000..][0..8], &[_]u8{ 0xa1, 0, self.r.int(u1), 0, 0, 0, 0, 0 });
            return .{ .data = n[0..self.r.uintAtMost(usize, n.len)] };
        }
        if (self.temper != null) {
            if (self.r.boolean()) return .nak;
            if (self.phone and self.r.boolean()) {
                const n = self.r.uintLessThan(u32, 160);
                const b = @constCast(self.noise(@min(mps, 44 + @as(usize, n))));
                if (b.len >= 16) for ([_]u32{ 1, 44 + n, 36, n }, 0..) |v, i| {
                    if (self.r.uintLessThan(u8, 8) != 0) std.mem.writeInt(u32, b[4 * i ..][0..4], v, .little);
                };
                return .{ .data = b };
            }
            return .{ .data = self.noise(if (self.r.uintLessThan(u8, 4) != 0) mps else self.r.uintAtMost(usize, mps)) };
        }
        if (self.net_at == 0 and self.net_send == 0) return .nak;
        if (self.netFault(ep, true)) |p| return p;
        var buf: [1518]u8 = undefined;
        const f = netFrame(self.net_next, &buf);
        const n = @min(mps, f.len - self.net_at);
        @memcpy(self.net_buf[0..n], f[self.net_at..][0..n]);
        self.net_at += n;
        if (n < mps) {
            self.net_at = 0;
            self.net_next +%= 1;
            self.net_send -= 1;
        }
        return .{ .data = self.net_buf[0..n] };
    }

    fn netOut(self: *Dev, ep: u4, data: []const u8, mps: usize) Packet {
        if (self.temper != null) return if (self.r.uintLessThan(u8, 4) == 0) .nak else .ack;
        if (self.netFault(ep, false)) |p| return p;
        const room = self.ctl[62000..][0..4096];
        const n = @min(data.len, room.len - self.net_len);
        @memcpy(room[self.net_len..][0..n], data[0..n]);
        self.net_len += n;
        if (data.len < mps) {
            if (isNetFrame(room[0..self.net_len])) self.net_good += 1 else self.net_bad += 1;
            self.net_len = 0;
        }
        return .ack;
    }

    // ---- Bulk-Only disk ----

    fn haltPipe(self: *Dev, ep: u4, in_: bool) Packet {
        self.halted[@intFromBool(in_)] |= @as(u16, 1) << ep;
        return .stall;
    }

    fn diskIn(self: *Dev, ep: u4, mps: usize) Packet {
        switch (self.phase) {
            .data_in => {
                if (self.lose_data > 0) return .nak;
                if (self.buf_at >= self.stall_at) {
                    self.phase = .status;
                    return self.haltPipe(ep, true);
                }
                const n = @min(mps, self.buf_len - self.buf_at);
                const b = self.buf[self.buf_at..][0..n];
                self.buf_at += n;
                if (n < mps or self.buf_at >= self.length) self.phase = .status;
                return .{ .data = b };
            },
            .status => {
                const b = self.ctl[69100..][0..13];
                std.mem.writeInt(u32, b[0..4], 0x53425355, .little);
                std.mem.writeInt(u32, b[4..8], self.tag, .little);
                std.mem.writeInt(u32, b[8..12], self.residue_lie orelse self.length - @as(u32, @intCast(@min(self.buf_at, self.length))), .little);
                b[12] = self.status;
                if (self.bad_status > 0) {
                    self.bad_status -= 1;
                    b[4] +%= 1;
                }
                if (self.lies() and self.r.uintLessThan(u8, 16) == 0) b[self.r.uintLessThan(usize, 13)] = self.byte();
                self.phase = .command;
                return .{ .data = b };
            },
            else => return .nak,
        }
    }

    fn diskOut(self: *Dev, ep: u4, data: []const u8, mps: usize) Packet {
        switch (self.phase) {
            .command => {
                if (data.len != 31 or !std.mem.eql(u8, data[0..4], "USBC")) {
                    self.phase = .wedged;
                    return self.haltPipe(ep, false);
                }
                self.command(data[0..31]);
                return .ack;
            },
            .data_out => {
                if (self.buf_at >= self.stall_at) {
                    self.phase = .status;
                    return self.haltPipe(ep, false);
                }
                const n = @min(data.len, self.length - self.buf_at);
                if (self.store.len > 0 and self.status == 0) @memcpy(self.store[self.write_at + self.buf_at ..][0..n], data[0..n]);
                self.buf_at += n;
                if (self.buf_at >= self.length or data.len < mps) self.phase = .status;
                return .ack;
            },
            .wedged, .status, .data_in => return self.haltPipe(ep, false),
        }
    }

    fn fail(self: *Dev, key: u8, asc: u8, ascq: u8) void {
        self.sense = .{ key, asc, ascq };
        self.status = 1;
        self.buf_len = 0;
        self.stall_at = 0;
    }

    fn command(self: *Dev, b: *const [31]u8) void {
        self.tag = std.mem.readInt(u32, b[4..8], .little);
        self.length = std.mem.readInt(u32, b[8..12], .little);
        self.status = 0;
        self.buf_len = 0;
        self.buf_at = 0;
        self.stall_at = std.math.maxInt(usize);
        self.residue_lie = null;
        const cdb = b[15..31];
        switch (cdb[0]) {
            0x00, 0x1b, 0x35 => {},
            0x03 => {
                @memset(self.buf[0..18], 0);
                self.buf[0] = 0x70;
                self.buf[2] = self.sense[0];
                self.buf[7] = 10;
                self.buf[12] = self.sense[1];
                self.buf[13] = self.sense[2];
                self.buf_len = 18;
            },
            0x12 => {
                self.buf[0..8].* = .{ 0, 0x80, 5, 2, 31, 0, 0, 0 };
                @memcpy(self.buf[8..36], "ACME    Adversary Disk  1.00");
                self.buf_len = 36;
            },
            0x1a => {
                self.buf[0..4].* = .{ 3, 0, 0, 0 };
                self.buf_len = 4;
            },
            0x25 => {
                std.mem.writeInt(u32, self.buf[0..4], @intCast(@min(self.capacity_last, 0xffffffff)), .big);
                std.mem.writeInt(u32, self.buf[4..8], self.block_size, .big);
                self.buf_len = 8;
            },
            0x9e => {
                @memset(self.buf[0..32], 0);
                std.mem.writeInt(u64, self.buf[0..8], self.capacity_last, .big);
                std.mem.writeInt(u32, self.buf[8..12], self.block_size, .big);
                self.buf_len = 32;
            },
            0x28, 0x88 => {
                self.buf_len = @min(self.length, 65536);
                if (self.store.len > 0) {
                    const at = std.mem.readInt(u32, cdb[2..6], .big) * @as(usize, self.block_size);
                    @memcpy(self.buf[0..self.buf_len], self.store[at..][0..self.buf_len]);
                } else @memset(self.buf[0..self.buf_len], 0x11);
            },
            0x2a, 0x8a => if (self.store.len > 0) {
                self.write_at = std.mem.readInt(u32, cdb[2..6], .big) * @as(usize, self.block_size);
            },
            else => self.fail(5, 0x20, 0),
        }
        if (self.lies()) switch (self.r.uintLessThan(u8, 12)) {
            0, 1, 2 => { // refused, with some, all or none of the data
                const sent = self.r.uintAtMost(usize, self.buf_len);
                const keep = self.buf_len;
                self.fail(self.r.uintLessThan(u8, 16), ([_]u8{ 0, 4, 0x20, 0x21, 0x27, 0x28, 0x29, 0x2a, 0x3a, 0xff })[self.r.uintLessThan(usize, 10)], self.r.uintLessThan(u8, 10));
                self.buf_len = keep;
                self.stall_at = if (self.r.boolean()) 0 else sent;
            },
            3 => self.buf_len = self.r.uintAtMost(usize, self.buf_len), // passed, but short
            4 => {
                self.buf_len = self.r.uintAtMost(usize, self.buf_len);
                self.residue_lie = 0;
            },
            5 => self.residue_lie = self.r.int(u32),
            6 => self.status = self.r.uintLessThan(u8, 4),
            7 => for (0..4) |_| if (self.buf_len > 0 and cdb[0] != 0x28 and cdb[0] != 0x88) {
                self.buf[self.r.uintLessThan(usize, self.buf_len)] = self.byte();
            },
            8 => self.capacity_last = self.r.int(u64) >> self.r.int(u6),
            9 => self.block_size = ([_]u32{ 0, 512, 1024, 2048, 4096, 520, 0xffffffff })[self.r.uintLessThan(usize, 7)],
            10 => self.length +|= self.r.uintLessThan(u32, 600),
            else => self.phase = .wedged,
        };
        self.phase = if (self.length == 0) .status else if (b[12] & 0x80 != 0) .data_in else .data_out;
    }
};
