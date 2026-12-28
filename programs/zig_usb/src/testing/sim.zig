//! Simulated USB devices for the tests: what sits on the far side of the wire. The scripted
//! controller and the xHCI register model both carry transfers to these.

const std = @import("std");
const usb = @import("../root.zig");
const hcd = usb.hcd;
const T = usb.descriptor.Type;

pub const Reply = union(enum) {
    /// Bytes moved.
    ok: usize,
    /// Nothing yet; ask again.
    nak,
    stall,
    /// No answer, bad CRC.
    err,
    babble,
};

pub const Device = struct {
    ctx: *anyopaque,
    vtable: *const VTable,
    speed: hcd.Speed,

    pub const VTable = struct {
        control: *const fn (*anyopaque, hcd.Setup, []u8) Reply,
        in: *const fn (*anyopaque, endpoint: u8, []u8) Reply,
        out: *const fn (*anyopaque, endpoint: u8, []const u8) Reply,
        /// The hub behind this device, if it is one.
        hub: *const fn (*anyopaque) ?*Hub = noHub,
    };

    fn noHub(_: *anyopaque) ?*Hub {
        return null;
    }

    pub fn control(self: Device, s: hcd.Setup, data: []u8) Reply {
        return self.vtable.control(self.ctx, s, data);
    }
    pub fn in(self: Device, endpoint: u8, data: []u8) Reply {
        return self.vtable.in(self.ctx, endpoint, data);
    }
    pub fn out(self: Device, endpoint: u8, data: []const u8) Reply {
        return self.vtable.out(self.ctx, endpoint, data);
    }
    pub fn hub(self: Device) ?*Hub {
        return self.vtable.hub(self.ctx);
    }

    /// The device a route string leads to from the one on the root port.
    pub fn follow(self: Device, route_in: u20) ?Device {
        var d = self;
        var route = route_in;
        while (route != 0) : (route >>= 4) {
            const h = d.hub() orelse return null;
            const n = route & 0xf;
            if (n == 0 or n > h.count) return null;
            const p = &h.ports[n];
            if (!p.enabled) return null;
            d = p.child orelse return null;
        }
        return d;
    }
};

/// Standard requests answered from descriptor bytes.
pub const Standard = struct {
    device: []const u8,
    configurations: []const []const u8,
    /// Index 0 is the language list, sent raw; others are ASCII made into UTF-16.
    strings: []const []const u8 = &.{},
    report: []const u8 = &.{},
    configured: u8 = 0,
    halted: u32 = 0,
    /// Requests seen, for assertions.
    requests: usize = 0,
    clears: usize = 0,

    /// Null when it is not a standard request (or one the function must answer).
    pub fn control(self: *Standard, s: hcd.Setup, data: []u8) ?Reply {
        self.requests += 1;
        if (s.request_type & 0x60 != 0) return null;
        const index: u8 = @truncate(s.value);
        switch (s.request) {
            6 => switch (s.value >> 8) {
                T.device => return send(self.device, data),
                T.configuration => return if (index < self.configurations.len) send(self.configurations[index], data) else .stall,
                T.string => {
                    if (index >= self.strings.len) return .stall;
                    if (index == 0) return send(self.strings[0], data);
                    var b: [255]u8 = undefined;
                    const text = self.strings[index];
                    b[0] = @intCast(2 + text.len * 2);
                    b[1] = T.string;
                    for (text, 0..) |c, i| {
                        b[2 + i * 2] = c;
                        b[3 + i * 2] = 0;
                    }
                    return send(b[0..b[0]], data);
                },
                T.hid_report => return send(self.report, data),
                else => return .stall,
            },
            9 => {
                self.configured = index;
                return .{ .ok = 0 };
            },
            1 => {
                if (s.request_type == 0x02) {
                    self.halted &= ~halt(@truncate(s.index));
                    self.clears += 1;
                }
                return .{ .ok = 0 };
            },
            11 => return .{ .ok = 0 },
            else => return .stall,
        }
    }

    pub fn halt(endpoint: u8) u32 {
        return @as(u32, 1) << (@as(u5, @as(u4, @truncate(endpoint))) | if (endpoint & 0x80 != 0) @as(u5, 16) else 0);
    }
};

pub fn send(from: []const u8, to: []u8) Reply {
    const n = @min(from.len, to.len);
    @memcpy(to[0..n], from[0..n]);
    return .{ .ok = n };
}

pub fn deviceDescriptor(comptime usb_version: u16, class: u8, mps0: u8, comptime vendor: u16, comptime product: u16, product_string: u8) [18]u8 {
    return .{
        18,                 1,            @truncate(usb_version), usb_version >> 8,  class,
        0,                  0,            mps0,                   @truncate(vendor), vendor >> 8,
        @truncate(product), product >> 8, 0,                      1,                 0,
        product_string,     0,            1,
    };
}

/// Any HID device: queued reports go out on endpoint 0x81.
pub const Hid = struct {
    std_: Standard,
    speed: hcd.Speed = .low,
    reports: [64][16]u8 = undefined,
    lens: [64]u8 = undefined,
    head: usize = 0,
    tail: usize = 0,
    leds: u8 = 0,
    protocol: ?u8 = null,
    /// Endpoint answers this many errors before going back to work.
    fail_with: ?Reply = null,
    fail_count: usize = 0,

    pub const vtable: Device.VTable = .{ .control = control, .in = in, .out = out };

    pub fn device(self: *Hid) Device {
        return .{ .ctx = self, .vtable = &vtable, .speed = self.speed };
    }

    pub fn push(self: *Hid, bytes: []const u8) void {
        const i = self.tail % 64;
        @memcpy(self.reports[i][0..bytes.len], bytes);
        self.lens[i] = @intCast(bytes.len);
        self.tail += 1;
    }

    fn control(ctx: *anyopaque, s: hcd.Setup, data: []u8) Reply {
        const self: *Hid = @ptrCast(@alignCast(ctx));
        if (self.std_.control(s, data)) |r| return r;
        switch (s.request) {
            9 => {
                self.leds = data[data.len - 1];
                return .{ .ok = data.len };
            },
            10 => return .stall, // SET_IDLE: plenty of real devices do this
            11 => {
                self.protocol = @truncate(s.value);
                return .{ .ok = 0 };
            },
            else => return .stall,
        }
    }

    fn in(ctx: *anyopaque, endpoint: u8, data: []u8) Reply {
        const self: *Hid = @ptrCast(@alignCast(ctx));
        if (self.std_.halted & Standard.halt(endpoint) != 0) return .stall;
        if (self.fail_count > 0) {
            self.fail_count -= 1;
            if (self.fail_with.? == .stall) self.std_.halted |= Standard.halt(endpoint);
            return self.fail_with.?;
        }
        if (self.head == self.tail) return .nak;
        const i = self.head % 64;
        self.head += 1;
        if (self.lens[i] > data.len) return .babble;
        return send(self.reports[i][0..self.lens[i]], data);
    }

    fn out(_: *anyopaque, _: u8, _: []const u8) Reply {
        return .stall;
    }
};

/// A USB hub of up to 15 ports, class requests and all.
pub const Hub = struct {
    std_: Standard,
    speed: hcd.Speed = .high,
    count: u8 = 4,
    ports: [16]HubPort = @splat(.{}),
    depth: ?u8 = null,
    /// Resets that end with the port still disabled.
    failing_resets: usize = 0,
    /// Times a control request goes unanswered.
    silent: usize = 0,
    /// Control requests are never finished.
    mute: bool = false,
    /// Ports cannot be switched off.
    sticky: bool = false,
    /// Asked this often before a control request is answered.
    lag: usize = 0,
    asked: usize = 0,
    /// Changes reported once for ports there are not.
    noise: u16 = 0,
    /// Status reports that end in an error, and port statuses cut short.
    failing_reports: usize = 0,
    short_statuses: usize = 0,

    pub const HubPort = struct {
        child: ?Device = null,
        powered: bool = false,
        enabled: bool = false,
        change: u16 = 0,
        over: bool = false,
        resets: usize = 0,
        /// A SuperSpeed link that is not up (6, 10): nothing is connected by the hub's word.
        link: u4 = 0,
        warm_resets: usize = 0,
    };

    pub const vtable: Device.VTable = .{ .control = control, .in = in, .out = out, .hub = hub };

    pub fn device(self: *Hub) Device {
        return .{ .ctx = self, .vtable = &vtable, .speed = self.speed };
    }

    fn hub(ctx: *anyopaque) ?*Hub {
        return @ptrCast(@alignCast(ctx));
    }

    pub fn plug(self: *Hub, port: u8, child: ?Device) void {
        const p = &self.ports[port];
        p.child = child;
        p.enabled = child != null and self.speed.isSuper();
        p.change |= 1;
    }

    fn control(ctx: *anyopaque, s: hcd.Setup, data: []u8) Reply {
        const self: *Hub = @ptrCast(@alignCast(ctx));
        if (self.mute) return .nak;
        self.asked += 1;
        if (self.asked <= self.lag) return .nak;
        self.asked = 0;
        if (self.silent > 0) {
            self.silent -= 1;
            return .err;
        }
        if (self.std_.control(s, data)) |r| return r;
        if (s.request == 6) {
            const ss = self.speed.isSuper();
            if (s.value >> 8 != (if (ss) T.hub_superspeed else T.hub)) return .stall;
            if (ss) return send(&.{ 12, 0x2a, self.count, 9, 0, 50, 0, 0, 0, 0, 0, 0 }, data);
            return send(&.{ 9, 0x29, self.count, 0xa9, 0, 50, 0, 0, 0xff }, data);
        }
        if (s.request == 12) {
            self.depth = @truncate(s.value);
            return .{ .ok = 0 };
        }
        const n = s.index & 0xff;
        if (n == 0 or n > self.count) return .stall;
        const p = &self.ports[n];
        switch (s.request) {
            0 => {
                var status: u16 = 0;
                if (p.powered) {
                    status |= if (self.speed.isSuper()) 0x200 else 0x100;
                    status |= @as(u16, p.link) << 5;
                    if (p.link == 0) if (p.child) |c| {
                        status |= 1;
                        if (p.enabled) status |= 2;
                        if (!self.speed.isSuper()) status |= switch (c.speed) {
                            .low => 0x200,
                            .high => 0x400,
                            else => 0,
                        };
                    };
                }
                if (p.over) status |= 8;
                var b: [4]u8 = undefined;
                std.mem.writeInt(u16, b[0..2], status, .little);
                std.mem.writeInt(u16, b[2..4], p.change, .little);
                if (self.short_statuses > 0) {
                    self.short_statuses -= 1;
                    return send(b[0..2], data);
                }
                return send(&b, data);
            },
            3 => switch (s.value) {
                8 => {
                    if (!p.powered and self.std_.configured != 0 and p.child != null) p.change |= 1;
                    p.powered = true;
                },
                28 => {
                    p.warm_resets += 1;
                    p.link = 0;
                    p.change |= 0x31;
                    p.enabled = p.child != null;
                },
                4 => if (p.link == 0) {
                    p.resets += 1;
                    p.change |= 0x10;
                    if (self.failing_resets > 0) {
                        self.failing_resets -= 1;
                        p.enabled = false;
                    } else p.enabled = p.child != null;
                },
                else => return .stall,
            },
            1 => if (s.value == 1) {
                p.enabled = p.enabled and self.sticky;
            } else {
                p.change &= ~(@as(u16, 1) << @intCast(s.value -% 16 & 15));
            },
            else => return .stall,
        }
        return .{ .ok = 0 };
    }

    fn in(ctx: *anyopaque, endpoint: u8, data: []u8) Reply {
        const self: *Hub = @ptrCast(@alignCast(ctx));
        if (self.std_.halted & Standard.halt(endpoint) != 0) return .stall;
        if (self.failing_reports > 0) {
            self.failing_reports -= 1;
            return .err;
        }
        var map: u16 = self.noise;
        self.noise = 0;
        for (self.ports[1 .. self.count + 1], 1..) |*p, n| {
            if ((p.powered or p.change & 8 != 0) and p.change != 0) map |= @as(u16, 1) << @intCast(n);
        }
        if (map == 0) return .nak;
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, map, .little);
        return send(&b, data);
    }

    fn out(_: *anyopaque, _: u8, _: []const u8) Reply {
        return .stall;
    }
};

/// A Bulk-Only SCSI disk held in memory, with ways to misbehave.
pub const Disk = struct {
    std_: Standard,
    speed: hcd.Speed = .high,
    bytes: []u8,
    block_size: u32 = 512,
    /// Reported instead of the truth when set.
    last_block: ?u32 = null,
    capacity16: ?u64 = null,
    protected: bool = false,
    device_type: u8 = 0,
    max_lun_stalls: bool = true,
    max_lun: u8 = 0,
    sense: [3]u8 = .{ 0, 0, 0 },
    /// Pending conditions, reported one per command.
    conditions: [8][3]u8 = undefined,
    conditions_len: usize = 0,
    /// Reported for every command that asks for the medium.
    always: ?[3]u8 = null,

    /// Says with every command that nothing of its data moved.
    misstates: bool = false,

    fault: Fault = .none,
    fault_count: usize = 0,
    resets: usize = 0,
    commands: usize = 0,
    flushes: usize = 0,
    /// What outlives a loss of power, when set: the medium behind a cache that forgets.
    medium: ?[]u8 = null,
    /// The next sense data is of a command that had passed (71h).
    deferred: bool = false,

    state: enum { command, data_in, data_out, status, wedged } = .command,
    tag: u32 = 0,
    length: u32 = 0,
    residue: u32 = 0,
    status: u8 = 0,
    reply: []const u8 = &.{},
    small: [64]u8 = undefined,
    offset: usize = 0,

    pub const Fault = enum { none, bad_tag, bad_signature, short_csw, huge_residue, phase_error, stall_data, stall_csw, silent_data, stall_command, passed_short, passed_residue, recovered };

    pub const vtable: Device.VTable = .{ .control = control, .in = in, .out = out };

    pub fn device(self: *Disk) Device {
        return .{ .ctx = self, .vtable = &vtable, .speed = self.speed };
    }

    pub fn condition(self: *Disk, key: u8, asc: u8, ascq: u8) void {
        self.conditions[self.conditions_len] = .{ key, asc, ascq };
        self.conditions_len += 1;
    }

    /// The power fails for a moment, too short for the port to see: what was not flushed is
    /// lost, and the next command is told of a reset.
    pub fn blink(self: *Disk) void {
        @memcpy(self.bytes, self.medium.?);
        self.condition(6, 0x29, 0);
    }

    /// Power-on state.
    pub fn reset(self: *Disk) void {
        self.state = .command;
        self.std_.halted = 0;
    }

    fn hit(self: *Disk, f: Fault) bool {
        if (self.fault != f or self.fault_count == 0) return false;
        self.fault_count -= 1;
        return true;
    }

    fn control(ctx: *anyopaque, s: hcd.Setup, data: []u8) Reply {
        const self: *Disk = @ptrCast(@alignCast(ctx));
        if (self.std_.control(s, data)) |r| return r;
        switch (s.request) {
            0xfe => {
                if (self.max_lun_stalls) return .stall;
                return send(&.{self.max_lun}, data);
            },
            0xff => {
                self.resets += 1;
                self.state = .command;
                return .{ .ok = 0 };
            },
            else => return .stall,
        }
    }

    fn fail(self: *Disk, key: u8, asc: u8, ascq: u8) void {
        self.sense = .{ key, asc, ascq };
        self.status = 1;
        self.reply = &.{};
    }

    fn command(self: *Disk, b: *const [31]u8) void {
        self.commands += 1;
        self.tag = std.mem.readInt(u32, b[4..8], .little);
        self.length = std.mem.readInt(u32, b[8..12], .little);
        self.status = 0;
        self.reply = &.{};
        const cdb = b[15..31];
        const write = cdb[0] == 0x2a or cdb[0] == 0x8a;
        if (cdb[0] != 0x03 and cdb[0] != 0x12 and self.conditions_len > 0) {
            const c = self.conditions[0];
            std.mem.copyForwards([3]u8, self.conditions[0..7], self.conditions[1..8]);
            self.conditions_len -= 1;
            self.fail(c[0], c[1], c[2]);
        } else if (cdb[0] != 0x03 and cdb[0] != 0x12 and self.always != null) {
            const c = self.always.?;
            self.fail(c[0], c[1], c[2]);
        } else switch (cdb[0]) {
            0x00 => {},
            0x03 => {
                @memset(&self.small, 0);
                self.small[0] = if (self.deferred) 0x71 else 0x70;
                self.deferred = false;
                self.small[2] = self.sense[0];
                self.small[7] = 10;
                self.small[12] = self.sense[1];
                self.small[13] = self.sense[2];
                self.reply = self.small[0..18];
                self.sense = .{ 0, 0, 0 };
            },
            0x12 => {
                self.small[0..8].* = .{ self.device_type, 0x80, 5, 2, 31, 0, 0, 0 };
                @memcpy(self.small[8..36], "ACME    Pocket Disk     1.00");
                self.reply = self.small[0..36];
            },
            0x1a => {
                self.small[0..4].* = .{ 3, 0, if (self.protected) 0x80 else 0, 0 };
                self.reply = self.small[0..4];
            },
            0x1b => {},
            0x25 => {
                const last = self.last_block orelse @as(u32, @intCast(self.bytes.len / self.block_size - 1));
                std.mem.writeInt(u32, self.small[0..4], last, .big);
                std.mem.writeInt(u32, self.small[4..8], self.block_size, .big);
                self.reply = self.small[0..8];
            },
            0x9e => {
                @memset(&self.small, 0);
                std.mem.writeInt(u64, self.small[0..8], self.capacity16 orelse 0, .big);
                std.mem.writeInt(u32, self.small[8..12], self.block_size, .big);
                self.reply = self.small[0..32];
            },
            0x28, 0x2a, 0x88, 0x8a => {
                const ten = cdb[0] < 0x80;
                const lba: u64 = if (ten) std.mem.readInt(u32, cdb[2..6], .big) else std.mem.readInt(u64, cdb[2..10], .big);
                const n: u64 = if (ten) std.mem.readInt(u16, cdb[7..9], .big) else std.mem.readInt(u32, cdb[10..14], .big);
                // A window into a disk larger than the memory behind it.
                const at = lba * self.block_size % self.bytes.len;
                const len = n * self.block_size;
                if (at + len > self.bytes.len) self.fail(5, 0x21, 0) else if (write and self.protected) self.fail(7, 0x27, 0) else {
                    self.offset = @intCast(at);
                    if (!write) self.reply = self.bytes[@intCast(at)..][0..@intCast(len)];
                }
            },
            0x35 => {
                self.flushes += 1;
                if (self.medium) |m| @memcpy(m, self.bytes);
            },
            else => self.fail(5, 0x20, 0),
        }
        self.residue = self.length;
        self.state = if (self.length == 0) .status else if (b[12] & 0x80 != 0) .data_in else .data_out;
    }

    fn out(ctx: *anyopaque, endpoint: u8, data: []const u8) Reply {
        const self: *Disk = @ptrCast(@alignCast(ctx));
        if (self.std_.halted & Standard.halt(endpoint) != 0) return .stall;
        switch (self.state) {
            .command => {
                if (self.hit(.stall_command) or data.len != 31 or !std.mem.eql(u8, data[0..4], "USBC")) {
                    self.std_.halted |= Standard.halt(endpoint);
                    self.state = .wedged;
                    return .stall;
                }
                self.command(data[0..31]);
                return .{ .ok = 31 };
            },
            .data_out => {
                if (self.hit(.silent_data)) return .err;
                self.state = .status;
                if (self.status != 0 or self.hit(.stall_data)) {
                    self.std_.halted |= Standard.halt(endpoint);
                    return .stall;
                }
                @memcpy(self.bytes[self.offset..][0..data.len], data);
                self.residue = self.length - @as(u32, @intCast(data.len));
                return .{ .ok = data.len };
            },
            else => {
                self.std_.halted |= Standard.halt(endpoint);
                return .stall;
            },
        }
    }

    fn in(ctx: *anyopaque, endpoint: u8, data: []u8) Reply {
        const self: *Disk = @ptrCast(@alignCast(ctx));
        if (self.std_.halted & Standard.halt(endpoint) != 0) return .stall;
        switch (self.state) {
            .data_in => {
                if (self.hit(.silent_data)) {
                    self.state = .wedged;
                    return .err;
                }
                self.state = .status;
                if (self.status != 0 or self.hit(.stall_data)) {
                    self.std_.halted |= Standard.halt(endpoint);
                    return .stall;
                }
                const short = self.hit(.passed_short);
                const from = if (short) self.reply[0 .. self.reply.len / 2] else self.reply;
                const n = @min(from.len, data.len);
                @memcpy(data[0..n], from[0..n]);
                self.residue = self.length - @as(u32, @intCast(n));
                if (self.hit(.passed_residue)) self.residue = self.length;
                if (n > 18 and self.hit(.recovered)) {
                    self.status = 1;
                    self.sense = .{ 1, 0x17, 0 };
                }
                return .{ .ok = n };
            },
            .status => {
                if (self.misstates) self.residue = self.length;
                if (self.hit(.stall_csw)) {
                    self.std_.halted |= Standard.halt(endpoint);
                    return .stall;
                }
                var b: [13]u8 = undefined;
                std.mem.writeInt(u32, b[0..4], if (self.hit(.bad_signature)) 0 else 0x53425355, .little);
                std.mem.writeInt(u32, b[4..8], if (self.hit(.bad_tag)) self.tag + 1 else self.tag, .little);
                std.mem.writeInt(u32, b[8..12], if (self.hit(.huge_residue)) self.length + 1 else self.residue, .little);
                b[12] = if (self.hit(.phase_error)) 2 else self.status;
                self.state = .command;
                return send(if (self.hit(.short_csw)) b[0..12] else &b, data);
            },
            else => return .nak,
        }
    }
};
