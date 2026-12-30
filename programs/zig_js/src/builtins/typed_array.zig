//! Integer-indexed exotic objects: element access and conversion shared by typed arrays,
//! DataView and Atomics.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const number = @import("../number.zig");
const bigint = @import("../bigint.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Value = v.Value;
const Key = v.Key;
const Error = v.Error;

pub const Kind = enum(u8) {
    i8,
    u8,
    u8c,
    i16,
    u16,
    i32,
    u32,
    f16,
    f32,
    f64,
    i64,
    u64,

    pub fn size(k: Kind) usize {
        return switch (k) {
            .i8, .u8, .u8c => 1,
            .i16, .u16, .f16 => 2,
            .i32, .u32, .f32 => 4,
            .f64, .i64, .u64 => 8,
        };
    }

    pub fn isBig(k: Kind) bool {
        return k == .i64 or k == .u64;
    }

    pub fn name(k: Kind) []const u8 {
        return switch (k) {
            .i8 => "Int8Array",
            .u8 => "Uint8Array",
            .u8c => "Uint8ClampedArray",
            .i16 => "Int16Array",
            .u16 => "Uint16Array",
            .i32 => "Int32Array",
            .u32 => "Uint32Array",
            .f16 => "Float16Array",
            .f32 => "Float32Array",
            .f64 => "Float64Array",
            .i64 => "BigInt64Array",
            .u64 => "BigUint64Array",
        };
    }
};

/// Elements in range, or null when the buffer is detached or shrunk below the view.
pub fn length(t: *const obj.Typed) ?usize {
    const b = t.buffer.data.array_buffer;
    if (b.detached or t.offset > b.len) return null;
    const room = (b.len - t.offset) / t.kind.size();
    const n = t.len orelse return room;
    return if (n <= room) n else null;
}

pub fn isFixedLength(t: *const obj.Typed) bool {
    const b = t.buffer.data.array_buffer;
    return t.len != null and (b.max_len == null or b.shared);
}

/// Bytes in range of a DataView, or null as for `length`.
pub fn viewLength(d: *const obj.DataView) ?usize {
    const b = d.buffer.data.array_buffer;
    if (b.detached or d.offset > b.len) return null;
    const room = b.len - d.offset;
    const n = d.len orelse return room;
    return if (n <= room) n else null;
}

/// The index a canonical numeric key names: any number spelled canonically counts, so "-0"
/// and "1.5" are invalid indices rather than ordinary properties.
pub fn numericKey(rt: *Runtime, k: Key) Error!?f64 {
    switch (k) {
        .index => |i| return @floatFromInt(i),
        .symbol => return null,
        .string => |s| {
            // No longer text is the canonical form of a number.
            if (s.len == 0 or s.len > number.max_string) return null;
            switch (s.flat().at(0)) {
                '0'...'9', '-', 'I', 'N' => {},
                else => return null,
            }
            if (s == rt.atom(.@"-0")) return -0.0;
            const n = try number.fromString(rt.gpa, s.flat());
            var buf: [number.max_string]u8 = undefined;
            return if (s.flat().eqlAscii(number.toString(&buf, n))) n else null;
        },
    }
}

pub fn validIndex(t: *const obj.Typed, i: f64) bool {
    const n = length(t) orelse return false;
    return i == @trunc(i) and !(i == 0 and std.math.signbit(i)) and i >= 0 and i < @as(f64, @floatFromInt(n));
}

pub fn getElement(rt: *Runtime, t: *const obj.Typed, i: f64) Error!?Value {
    if (!validIndex(t, i)) return null;
    return try load(rt, t.kind, t.buffer.data.array_buffer.slice()[t.offset + @as(usize, @intFromFloat(i)) * t.kind.size() ..], .little);
}

/// Convert first (which may run code), then store if the index is still valid.
pub fn setElement(rt: *Runtime, t: *const obj.Typed, i: f64, x: Value) Error!void {
    const raw = try toRaw(rt, t.kind, x);
    if (!validIndex(t, i)) return;
    store(t.kind, t.buffer.data.array_buffer.slice()[t.offset + @as(usize, @intFromFloat(i)) * t.kind.size() ..], raw, .little);
}

/// The element's bits, zero-extended.
pub fn toRaw(rt: *Runtime, k: Kind, x: Value) Error!u64 {
    if (k.isBig()) return bigint.low64(try toBigInt(rt, x));
    return numberToRaw(k, try rt.toNumber(x)).?;
}

/// Null for the BigInt kinds.
pub fn numberToRaw(k: Kind, n: f64) ?u64 {
    return switch (k) {
        .i8, .u8, .i16, .u16, .i32, .u32 => number.toUint32(n),
        .u8c => blk: {
            if (!(n > 0)) break :blk 0;
            if (n >= 255) break :blk 255;
            // Halves round to even.
            const f = @floor(n);
            const i: u64 = @intFromFloat(f);
            const d = n - f;
            break :blk if (d > 0.5 or (d == 0.5 and i & 1 == 1)) i + 1 else i;
        },
        .f16 => @as(u16, @bitCast(@as(f16, @floatCast(n)))),
        .f32 => @as(u32, @bitCast(@as(f32, @floatCast(n)))),
        .f64 => @bitCast(n),
        .i64, .u64 => null,
    };
}

pub fn toBigInt(rt: *Runtime, x: Value) Error!*bigint.BigInt {
    const p = try rt.toPrimitive(x, .number);
    return switch (p) {
        .bigint => |b| b,
        .bool => |b| bigint.fromInt(rt, @as(i32, @intFromBool(b))),
        .string => |s| (try bigint.fromString(rt, try s.view(rt))) orelse
            rt.throwSyntaxMsg("Cannot convert {f} to a BigInt", .{rt.fmtValue(p)}),
        else => rt.throwType("Cannot convert {f} to a BigInt", .{rt.fmtValue(p)}),
    };
}

pub fn store(k: Kind, bytes: []u8, raw: u64, endian: std.builtin.Endian) void {
    switch (k.size()) {
        1 => bytes[0] = @truncate(raw),
        2 => std.mem.writeInt(u16, bytes[0..2], @truncate(raw), endian),
        4 => std.mem.writeInt(u32, bytes[0..4], @truncate(raw), endian),
        else => std.mem.writeInt(u64, bytes[0..8], raw, endian),
    }
}

fn read(k: Kind, bytes: []const u8, endian: std.builtin.Endian) u64 {
    return switch (k.size()) {
        1 => bytes[0],
        2 => std.mem.readInt(u16, bytes[0..2], endian),
        4 => std.mem.readInt(u32, bytes[0..4], endian),
        else => std.mem.readInt(u64, bytes[0..8], endian),
    };
}

pub fn load(rt: *Runtime, k: Kind, bytes: []const u8, endian: std.builtin.Endian) Error!Value {
    return fromRaw(rt, k, read(k, bytes, endian));
}

/// Null for the BigInt kinds, whose values are allocated.
pub fn loadNumber(k: Kind, bytes: []const u8) ?Value {
    return rawNumber(k, read(k, bytes, .little));
}

pub fn fromRaw(rt: *Runtime, k: Kind, raw: u64) Error!Value {
    return rawNumber(k, raw) orelse .{ .bigint = if (k == .i64)
        try bigint.fromInt(rt, @as(i64, @bitCast(raw)))
    else
        try bigint.fromInt(rt, raw) };
}

fn rawNumber(k: Kind, raw: u64) ?Value {
    return switch (k) {
        .i8 => .num(@as(i8, @bitCast(@as(u8, @truncate(raw))))),
        .u8, .u8c => .num(@as(u8, @truncate(raw))),
        .i16 => .num(@as(i16, @bitCast(@as(u16, @truncate(raw))))),
        .u16 => .num(@as(u16, @truncate(raw))),
        .i32 => .num(@as(i32, @bitCast(@as(u32, @truncate(raw))))),
        .u32 => .num(@as(u32, @truncate(raw))),
        .f16 => .{ .number = @as(f16, @bitCast(@as(u16, @truncate(raw)))) },
        .f32 => .{ .number = @as(f32, @bitCast(@as(u32, @truncate(raw)))) },
        .f64 => .{ .number = @bitCast(raw) },
        .i64, .u64 => null,
    };
}
