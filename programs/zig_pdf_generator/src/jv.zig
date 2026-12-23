//! Checked reads of a parsed JSON value.
//!
//! `std.json.Value` is a tagged union: reading `v.string` when the document
//! held a number is undefined behaviour in the release builds the apps and
//! WASM hosts load. A template reads its input through these instead. JSON
//! null reads as absent (an empty value); any other wrong type is
//! `error.WrongJsonType`, so the caller hears about it and no document is
//! made from a misread field.

const std = @import("std");
const Value = std.json.Value;

pub const Error = error{WrongJsonType};

pub fn str(v: Value) Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        .null => "",
        else => error.WrongJsonType,
    };
}

pub fn items(v: Value) Error![]const Value {
    return switch (v) {
        .array => |a| a.items,
        .null => &.{},
        else => error.WrongJsonType,
    };
}

pub fn obj(v: Value) Error!std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        .null => .empty,
        else => error.WrongJsonType,
    };
}

/// A finite number, or a string holding one (form builders often send amounts
/// as "12.50"); null for JSON null and for an empty string.
pub fn number(v: Value) Error!?f64 {
    const f: f64 = switch (v) {
        .float => |x| x,
        .integer => |i| @floatFromInt(i),
        .number_string, .string => |raw| blk: {
            const s = std.mem.trim(u8, raw, " \t\r\n");
            if (s.len == 0) return null;
            // parseFloat also takes "inf", "nan", hex and digit separators.
            for (s) |c| if (!std.ascii.isDigit(c) and std.mem.indexOfScalar(u8, "+-.eE", c) == null) return error.WrongJsonType;
            break :blk std.fmt.parseFloat(f64, s) catch return error.WrongJsonType;
        },
        .null => return null,
        else => return error.WrongJsonType,
    };
    return if (std.math.isFinite(f)) f else error.WrongJsonType;
}

/// null when the value is JSON null: the caller keeps its default.
pub fn boolean(v: Value) Error!?bool {
    return switch (v) {
        .bool => |b| b,
        .null => null,
        else => error.WrongJsonType,
    };
}

/// A whole number that fits `T`; null for JSON null.
pub fn int(comptime T: type, v: Value) Error!?T {
    return switch (v) {
        .integer => |i| std.math.cast(T, i) orelse error.WrongJsonType,
        .float => |f| {
            // Bounds first: converting a float outside i64 is undefined.
            if (!(f >= -9e18 and f <= 9e18) or f != @trunc(f)) return error.WrongJsonType;
            return std.math.cast(T, @as(i64, @intFromFloat(f))) orelse error.WrongJsonType;
        },
        .null => null,
        else => error.WrongJsonType,
    };
}

test "wrong types are errors, null is absent, numbers are range-checked" {
    const t = std.testing;
    try t.expectEqualStrings("x", try str(.{ .string = "x" }));
    try t.expectEqualStrings("", try str(.null));
    try t.expectError(error.WrongJsonType, str(.{ .integer = 5 }));
    try t.expectEqual(@as(usize, 0), (try items(.null)).len);
    try t.expectError(error.WrongJsonType, items(.{ .string = "x" }));
    try t.expectEqual(@as(usize, 0), (try obj(.null)).count());
    try t.expectError(error.WrongJsonType, obj(.{ .bool = true }));
    try t.expectEqual(@as(?bool, null), try boolean(.null));
    try t.expectError(error.WrongJsonType, boolean(.{ .string = "true" }));
    try t.expectEqual(@as(?u32, 7), try int(u32, .{ .float = 7.0 }));
    try t.expectEqual(@as(?f64, 12.5), try number(.{ .string = " 12.50 " }));
    try t.expectEqual(@as(?f64, 1e20), try number(.{ .number_string = "100000000000000000000" }));
    try t.expectEqual(@as(?f64, null), try number(.{ .string = "" }));
    for ([_][]const u8{ "1,234.50", "£5", "nan", "inf", "0x10", "1_0", "1e999", "5 5" }) |bad| {
        try t.expectError(error.WrongJsonType, number(.{ .string = bad }));
    }
    for ([_]Value{ .{ .integer = -1 }, .{ .integer = 1 << 40 }, .{ .float = 1e300 }, .{ .float = 1.5 }, .{ .float = std.math.nan(f64) }, .{ .string = "7" } }) |bad| {
        try t.expectError(error.WrongJsonType, int(u32, bad));
    }
}
