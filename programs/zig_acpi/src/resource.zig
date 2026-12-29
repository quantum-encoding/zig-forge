//! Resource lists (ACPI 6.5, 6.4): what _CRS returns, read in place. The kinds that lead to a device behind a
//! serial bus are taken apart, everything else is `other`. The bytes come from tables, so no length in them is
//! believed.
const std = @import("std");

pub const Error = error{BadResource};

pub const I2c = struct {
    address: u16,
    /// Hertz.
    speed: u32,
    ten_bit: bool,
    /// The device is the one that starts transfers.
    device_initiated: bool,
    /// The name of the controller, as it is in the table.
    controller: []const u8,
};
pub const Pins = struct {
    edge: bool,
    polarity: enum { high, low, both, reserved },
    /// Two bytes each, little endian.
    bytes: []const u8,
    controller: []const u8,

    pub fn count(p: Pins) usize {
        return p.bytes.len / 2;
    }
    pub fn pin(p: Pins, k: usize) u16 {
        return word(p.bytes, 2 * k);
    }
};
pub const Interrupts = struct {
    edge: bool,
    low: bool,
    /// Four bytes each, little endian.
    bytes: []const u8,

    pub fn count(p: Interrupts) usize {
        return p.bytes.len / 4;
    }
    pub fn line(p: Interrupts, k: usize) u32 {
        return std.mem.readInt(u32, p.bytes[4 * k ..][0..4], .little);
    }
};
pub const Resource = union(enum) {
    i2c: I2c,
    gpio_int: Pins,
    interrupts: Interrupts,
    /// The first byte, which says what it is.
    other: u8,
};

/// `next` until it gives null, which it does at the end tag only: a list without one is an error.
pub const List = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(l: *List) Error!?Resource {
        const rest = l.bytes[l.at..];
        if (rest.len == 0) return error.BadResource;
        const kind = rest[0];
        const large = kind & 0x80 != 0;
        const head: usize = if (large) 3 else 1;
        if (rest.len < head) return error.BadResource;
        const len = head + (if (large) @as(usize, word(rest, 1)) else kind & 7);
        if (len > rest.len) return error.BadResource;
        if (!large and kind >> 3 == 0xF) return null;
        l.at += len;
        const d = rest[0..len];
        return switch (kind) {
            0x8E => try serial(d),
            0x8C => try gpio(d),
            0x89 => try extended(d),
            else => .{ .other = kind },
        };
    }
};

fn serial(d: []const u8) Error!Resource {
    if (d.len < 12) return error.BadResource;
    if (d[5] != 1) return .{ .other = d[0] };
    const name = 12 + @as(usize, word(d, 10));
    if (word(d, 10) < 6 or name > d.len) return error.BadResource;
    return .{ .i2c = .{
        .address = word(d, 16),
        .speed = std.mem.readInt(u32, d[12..16], .little),
        .ten_bit = d[7] & 1 != 0,
        .device_initiated = d[6] & 1 != 0,
        .controller = try text(d[name..]),
    } };
}
fn gpio(d: []const u8) Error!Resource {
    if (d.len < 23) return error.BadResource;
    if (d[4] != 0) return .{ .other = d[0] };
    const pins: usize = word(d, 14);
    const name: usize = word(d, 17);
    if (pins < 23 or name < pins or name > d.len or (name - pins) % 2 != 0) return error.BadResource;
    return .{ .gpio_int = .{
        .edge = d[7] & 1 != 0,
        .polarity = switch (@as(u2, @truncate(d[7] >> 1))) {
            0 => .high,
            1 => .low,
            2 => .both,
            3 => .reserved,
        },
        .bytes = d[pins..name],
        .controller = try text(d[name..]),
    } };
}
fn extended(d: []const u8) Error!Resource {
    if (d.len < 5 or d.len < 5 + 4 * @as(usize, d[4])) return error.BadResource;
    return .{ .interrupts = .{ .edge = d[3] & 2 != 0, .low = d[3] & 4 != 0, .bytes = d[5..][0 .. 4 * @as(usize, d[4])] } };
}
fn text(d: []const u8) Error![]const u8 {
    return d[0 .. std.mem.indexOfScalar(u8, d, 0) orelse return error.BadResource];
}
fn word(d: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, d[at..][0..2], .little);
}
