//! PCI configuration space: one bus, reached through ports 0xCF8 and 0xCFC
//! (configuration mechanism 1), and functions whose writable bits are given by a mask.

const std = @import("std");

pub const Command = struct {
    pub const io: u16 = 1 << 0;
    pub const memory: u16 = 1 << 1;
    pub const master: u16 = 1 << 2;
    pub const no_intx: u16 = 1 << 10;
};

pub const max_bars = 6;

pub const Bar = struct {
    size: u32 = 0,
    io: bool = false,
};

pub const Config = struct {
    bytes: [256]u8 = @splat(0),
    /// Bits the guest may change.
    writable: [256]u8 = @splat(0),
    bars: [max_bars]Bar = @splat(.{}),
    next_cap: u8 = 0x40,
    last_link: u8 = 0x34,

    pub const Id = struct {
        vendor: u16,
        device: u16,
        subsystem_vendor: u16 = 0,
        subsystem: u16 = 0,
        revision: u8 = 0,
        /// Class, subclass, interface.
        class: [3]u8,
    };

    pub fn init(id: Id) Config {
        var c: Config = .{};
        c.put(u16, 0x00, id.vendor);
        c.put(u16, 0x02, id.device);
        c.bytes[0x08] = id.revision;
        c.bytes[0x09] = id.class[2];
        c.bytes[0x0a] = id.class[1];
        c.bytes[0x0b] = id.class[0];
        c.put(u16, 0x2c, id.subsystem_vendor);
        c.put(u16, 0x2e, id.subsystem);
        std.mem.writeInt(u16, c.writable[0x04..0x06], Command.io | Command.memory | Command.master | Command.no_intx, .little);
        c.writable[0x0c] = 0xff; // cache line size
        c.writable[0x3c] = 0xff; // interrupt line: a note from firmware to the system
        return c;
    }

    pub fn put(c: *Config, comptime T: type, at: u8, v: T) void {
        std.mem.writeInt(T, c.bytes[at..][0..@sizeOf(T)], v, .little);
    }

    pub fn get(c: *const Config, comptime T: type, at: u8) T {
        return std.mem.readInt(T, c.bytes[at..][0..@sizeOf(T)], .little);
    }

    /// `size` a power of two: at least 16 for memory, 4 for ports.
    pub fn addBar(c: *Config, n: u3, size: u32, io: bool, base: u32) void {
        std.debug.assert(std.math.isPowerOfTwo(size) and size >= 16 and base % size == 0);
        c.bars[n] = .{ .size = size, .io = io };
        const at = 0x10 + 4 * @as(u8, n);
        c.put(u32, at, base | @intFromBool(io));
        std.mem.writeInt(u32, c.writable[at..][0..4], ~(size - 1), .little);
    }

    /// Where the guest has put a BAR now, or null if it is switched off.
    pub fn barBase(c: *const Config, n: u3) ?u32 {
        const bar = c.bars[n];
        if (bar.size == 0) return null;
        const needed = if (bar.io) Command.io else Command.memory;
        if (c.get(u16, 0x04) & needed == 0) return null;
        return c.get(u32, 0x10 + 4 * @as(u8, n)) & ~(bar.size - 1);
    }

    pub const Hit = struct { bar: u3, offset: u32 };

    /// Which BAR an access falls in. One that crosses the end of a BAR is in none.
    pub fn hit(c: *const Config, io: bool, addr: u64, len: usize) ?Hit {
        for (c.bars, 0..) |bar, n| {
            if (bar.size == 0 or bar.io != io) continue;
            const base = c.barBase(@intCast(n)) orelse continue;
            if (addr < base) continue;
            const off = addr - base;
            if (off < bar.size and len <= bar.size - off) return .{ .bar = @intCast(n), .offset = @intCast(off) };
        }
        return null;
    }

    /// Add a capability; `body` follows its number and link. Returns where it starts.
    pub fn addCap(c: *Config, id: u8, body: []const u8) u8 {
        const at = c.next_cap;
        c.bytes[c.last_link] = at;
        c.bytes[at] = id;
        c.bytes[at + 1] = 0;
        @memcpy(c.bytes[at + 2 ..][0..body.len], body);
        c.last_link = at + 1;
        c.next_cap = @intCast(std.mem.alignForward(usize, at + 2 + body.len, 4));
        c.bytes[0x06] |= 0x10; // there is a list
        return at;
    }

    pub fn read(c: *const Config, at: u8, out: []u8) void {
        for (out, 0..) |*b, i| b.* = if (at + i < 256) c.bytes[at + i] else 0xff;
    }

    pub fn write(c: *Config, at: u8, in: []const u8) void {
        for (in, 0..) |b, i| {
            if (at + i >= 256) return;
            const mask = c.writable[at + i];
            c.bytes[at + i] = (c.bytes[at + i] & ~mask) | (b & mask);
        }
    }
};

/// The two registers through which configuration space is reached.
pub const Ports = struct {
    address: u32 = 0,

    pub const first = 0xcf8;
    pub const last = 0xcff;

    pub const Target = struct { slot: u5, at: u8 };

    /// What an access to `port` (0xCFC to 0xCFF) of `len` bytes reaches, if anything.
    pub fn target(p: *const Ports, port: u16, len: usize) ?Target {
        if (port < 0xcfc or @as(usize, port) + len > 0xd00) return null;
        const a = p.address;
        if (a >> 31 == 0) return null;
        // Only bus 0, and only function 0.
        if (a >> 16 & 0xff != 0 or a >> 8 & 7 != 0) return null;
        return .{ .slot = @intCast(a >> 11 & 0x1f), .at = @intCast((a & 0xfc) + (port - 0xcfc)) };
    }
};

const testing = std.testing;

test "a BAR tells its size when all ones are written, and can be moved" {
    var c: Config = .init(.{ .vendor = 1, .device = 2, .class = .{ 1, 0, 0 } });
    c.addBar(0, 64, true, 0xc000);
    c.addBar(1, 0x1000, false, 0xe000_0000);
    try testing.expectEqual(null, c.hit(true, 0xc000, 1)); // not switched on yet
    c.write(0x04, &.{ 0xff, 0xff });
    try testing.expectEqual(@as(u16, 0x407), c.get(u16, 0x04));
    c.write(0x10, &.{ 0xff, 0xff, 0xff, 0xff });
    try testing.expectEqual(@as(u32, 0xffff_ffc1), c.get(u32, 0x10));
    c.write(0x14, &.{ 0xff, 0xff, 0xff, 0xff });
    try testing.expectEqual(@as(u32, 0xffff_f000), c.get(u32, 0x14));
    c.write(0x18, &.{ 0xff, 0xff, 0xff, 0xff });
    try testing.expectEqual(@as(u32, 0), c.get(u32, 0x18)); // no such BAR
    c.write(0x10, &.{ 0x00, 0xd0, 0, 0 });
    try testing.expectEqual(Config.Hit{ .bar = 0, .offset = 63 }, c.hit(true, 0xd03f, 1).?);
    try testing.expectEqual(null, c.hit(true, 0xd03f, 2));
    try testing.expectEqual(null, c.hit(false, 0xd03f, 1));
}

test "a BAR at the top of the address space does not wrap" {
    var c: Config = .init(.{ .vendor = 1, .device = 2, .class = .{ 1, 0, 0 } });
    c.addBar(1, 0x1000, false, 0);
    c.write(0x04, &.{ 2, 0 });
    c.write(0x14, &.{ 0xff, 0xff, 0xff, 0xff });
    try testing.expectEqual(null, c.hit(false, 0xffff_ffff, 4));
    try testing.expectEqual(null, c.hit(false, 0x1_0000_0000, 4));
    try testing.expect(c.hit(false, 0xffff_fffc, 4) != null);
}

test "only bus 0 and function 0 exist" {
    var p: Ports = .{ .address = 0x8000_0000 | 3 << 11 | 0x3c };
    try testing.expectEqual(Ports.Target{ .slot = 3, .at = 0x3d }, p.target(0xcfd, 1).?);
    try testing.expectEqual(null, p.target(0xcff, 2));
    try testing.expectEqual(null, p.target(0xcf8, 4));
    p.address = 0x8001_0000;
    try testing.expectEqual(null, p.target(0xcfc, 4));
    p.address = 0x8000_0100;
    try testing.expectEqual(null, p.target(0xcfc, 4));
    p.address = 0;
    try testing.expectEqual(null, p.target(0xcfc, 4));
}
