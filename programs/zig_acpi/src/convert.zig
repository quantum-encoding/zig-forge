//! Numbers, strings and buffers made of each other (ACPI 6.5, 19.3.5). Where the
//! specification leaves it open, the result is that of ACPICA's acpiexec.
const std = @import("std");
const heap = @import("heap.zig");
const Heap = heap.Heap;
const Value = heap.Value;

pub const Error = error{ OutOfMemory, WrongKind, OutOfRange, BadValue, BadResource };

/// Bytes of a number.
pub fn width(wide: bool) usize {
    return if (wide) 8 else 4;
}
pub fn cut(x: u64, wide: bool) u64 {
    return if (wide) x else x & 0xFFFF_FFFF;
}

fn hexadecimal(text: []const u8, digits: usize) u64 {
    var x: u64 = 0;
    for (text, 0..) |c, n| {
        const d = std.fmt.charToDigit(c, 16) catch break;
        if (n == digits) break;
        x = x << 4 | d;
    }
    return x;
}
fn decimal(text: []const u8, wide: bool) u64 {
    var x: u64 = 0;
    for (text) |c| {
        const d = std.fmt.charToDigit(c, 10) catch break;
        const next = std.math.add(u64, std.math.mul(u64, x, 10) catch break, d) catch break;
        if (next != cut(next, wide)) break;
        x = next;
    }
    return x;
}
fn withoutSpace(text: []const u8) []const u8 {
    return std.mem.trimStart(u8, text, " \t\n\r\x0b\x0c");
}
fn prefixed(text: []const u8) bool {
    return text.len >= 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X');
}
fn fromString(text: []const u8, wide: bool, asked: bool) u64 {
    var t = withoutSpace(text);
    const hex = prefixed(t);
    if (hex) t = t[2..];
    t = std.mem.trimStart(u8, t, "0");
    return if (hex or !asked) hexadecimal(t, width(wide) * 2) else decimal(t, wide);
}
/// `asked`: by ToInteger; or else because an operator wants a number.
pub fn toInteger(v: Value, wide: bool, asked: bool) Error!u64 {
    return switch (v) {
        .integer => |x| x,
        .string => |s| fromString(s.data, wide, asked),
        .buffer => |b| blk: {
            if (b.data.len == 0) return error.OutOfRange;
            var x: u64 = 0;
            for (b.data[0..@min(b.data.len, width(wide))], 0..) |c, n| x |= @as(u64, c) << @intCast(8 * n);
            break :blk x;
        },
        else => error.WrongKind,
    };
}
/// A value of its own.
pub fn toBuffer(h: *Heap, v: Value, wide: bool) Error!Value {
    return .{ .buffer = switch (v) {
        .integer => |x| blk: {
            const b = try h.bytes(width(wide));
            write(b.data, x);
            break :blk b;
        },
        .string => |s| blk: {
            const b = try h.bytes(s.data.len + 1);
            @memcpy(b.data[0..s.data.len], s.data);
            break :blk b;
        },
        .buffer => |b| try h.copyBytes(b.data),
        else => return error.WrongKind,
    } };
}
fn write(to: []u8, x: u64) void {
    for (to, 0..) |*b, n| b.* = if (n < 8) @truncate(x >> @intCast(8 * n)) else 0;
}

pub const How = enum {
    /// An operator wants a string.
    implicit,
    hex,
    decimal,
};
pub fn toString(h: *Heap, v: Value, wide: bool, how: How) Error!Value {
    var small: [24]u8 = undefined;
    switch (v) {
        .string => |s| return .{ .string = try h.copyBytes(s.data) },
        .integer => |x| {
            const text = switch (how) {
                .implicit => if (wide) std.fmt.bufPrint(&small, "{X:0>16}", .{x}) else std.fmt.bufPrint(&small, "{X:0>8}", .{x}),
                .hex => std.fmt.bufPrint(&small, "0x{X}", .{x}),
                .decimal => std.fmt.bufPrint(&small, "{d}", .{x}),
            } catch unreachable;
            return .{ .string = try h.copyBytes(text) };
        },
        .buffer => |b| {
            var len: usize = 0;
            for (b.data) |c| len += if (how != .decimal) 5 else if (c >= 100) 4 else if (c >= 10) 3 else 2;
            const s = try h.bytes(len -| 1);
            var at: usize = 0;
            for (b.data, 0..) |c, n| {
                if (n != 0) {
                    s.data[at] = if (how == .implicit) ' ' else ',';
                    at += 1;
                }
                const text = (if (how == .decimal) std.fmt.bufPrint(&small, "{d}", .{c}) else std.fmt.bufPrint(&small, "0x{X:0>2}", .{c})) catch unreachable;
                @memcpy(s.data[at..][0..text.len], text);
                at += text.len;
            }
            return .{ .string = s };
        },
        else => return error.WrongKind,
    }
}
/// `b` in the kind of `a`; for comparing and joining.
pub fn like(h: *Heap, a: Value, b: Value, wide: bool) Error!Value {
    return switch (a) {
        .integer => .{ .integer = try toInteger(b, wide, false) },
        .string => try toString(h, b, wide, .implicit),
        .buffer => try toBuffer(h, b, wide),
        else => error.WrongKind,
    };
}
/// Both of one kind.
pub fn order(a: Value, b: Value) std.math.Order {
    if (a == .integer) return std.math.order(a.integer, b.integer);
    return std.mem.order(u8, a.bytes().?, b.bytes().?);
}
/// Two of one kind, one after the other. Of numbers it is a buffer.
pub fn join(h: *Heap, a: Value, b: Value, wide: bool) Error!Value {
    if (a == .integer) {
        const w = width(wide);
        const to = try h.bytes(2 * w);
        write(to.data[0..w], a.integer);
        write(to.data[w..], b.integer);
        return .{ .buffer = to };
    }
    const x = a.bytes().?;
    const y = b.bytes().?;
    const to = try h.bytes(x.len + y.len);
    @memcpy(to.data[0..x.len], x);
    @memcpy(to.data[x.len..], y);
    return if (a == .string) .{ .string = to } else .{ .buffer = to };
}
/// Lists of resources joined: one end tag, at the end.
pub fn joinResources(h: *Heap, a: []const u8, b: []const u8) Error!Value {
    const x = try beforeEnd(a);
    const y = try beforeEnd(b);
    const to = try h.bytes(x + y + 2);
    @memcpy(to.data[0..x], a[0..x]);
    @memcpy(to.data[x..][0..y], b[0..y]);
    to.data[x + y] = 0x79;
    return .{ .buffer = to };
}
fn beforeEnd(list: []const u8) Error!usize {
    if (list.len == 0) return 0;
    var at: usize = 0;
    while (at < list.len) {
        // The end tag: its checksum has to be there, too.
        if (list[at] & 0xF8 == 0x78) return if (list.len - at < 2) error.BadResource else at;
        const size: usize = if (list[at] & 0x80 == 0) 1 + @as(usize, list[at] & 7) else blk: {
            if (list.len - at < 3) return error.BadResource;
            break :blk 3 + @as(usize, std.mem.readInt(u16, list[at + 1 ..][0..2], .little));
        };
        if (size > list.len - at) return error.BadResource;
        at += size;
    }
    return error.BadResource;
}
pub fn fromBcd(x: u64) Error!u64 {
    var sum: u64 = 0;
    var n: u7 = 16;
    while (n != 0) {
        n -= 1;
        const d = x >> @intCast(4 * n) & 15;
        if (d > 9) return error.BadValue;
        sum = sum * 10 + d;
    }
    return sum;
}
pub fn toBcd(x: u64, wide: bool) Error!u64 {
    var rest = x;
    var out: u64 = 0;
    for (0..width(wide) * 2) |n| {
        out |= rest % 10 << @intCast(4 * n);
        rest /= 10;
    }
    return if (rest == 0) out else error.BadValue;
}

/// Bits of `from`, beginning with bit `at`, to the lowest bits of `to`.
pub fn getBits(to: []u8, from: []const u8, at: usize, len: usize) void {
    @memset(to, 0);
    for (0..len) |n| {
        const b = at + n;
        if (from[b / 8] >> @intCast(b % 8) & 1 != 0) to[n / 8] |= @as(u8, 1) << @intCast(n % 8);
    }
}
/// The other way; bits that `from` does not have are 0.
pub fn putBits(to: []u8, at: usize, len: usize, from: []const u8) void {
    for (0..len) |n| {
        const b = at + n;
        const mask = @as(u8, 1) << @intCast(b % 8);
        const on = n / 8 < from.len and from[n / 8] >> @intCast(n % 8) & 1 != 0;
        if (on) to[b / 8] |= mask else to[b / 8] &= ~mask;
    }
}
