//! The least and greatest values that a file gives for a column chunk or a page, and what may
//! be concluded from them. Values are bytes, as PLAIN has them, but strings without their
//! length: the form in which files have them, too.

const std = @import("std");
const format = @import("format.zig");
const Schema = @import("Schema.zig");

/// How the values of a column compare.
pub const Order = enum {
    boolean,
    int32,
    int64,
    uint32,
    uint64,
    int96,
    float16,
    float,
    double,
    /// Unsigned, byte by byte.
    bytes,
    /// Integers in two's complement of any length, and the most significant byte first.
    decimal,
    /// The same with 12 bytes, and the least significant first.
    timestamp96,

    /// Null if there is none, or if this file does not have its bounds in it.
    pub fn of(node: *const Schema.Node, column_order: ?format.ColumnOrder) ?Order {
        const o = natural(node) orelse return null;
        const said = column_order orelse return null;
        return switch (said) {
            .type_defined => if (o == .int96) null else o,
            .ieee754_total => if (o.isFloat()) o else null,
            .int96_timestamp => if (o == .int96) o else null,
            .unknown => null,
        };
    }

    /// The one that the type has, whatever a file says.
    pub fn natural(node: *const Schema.Node) ?Order {
        switch (node.logical) {
            .interval, .null, .variant, .geometry, .geography, .file, .map, .list, .finite_vector => return null,
            else => {},
        }
        return switch (node.type orelse return null) {
            .boolean => .boolean,
            .int32 => if (node.logical == .int and !node.logical.int.signed) .uint32 else .int32,
            .int64 => if (node.logical == .int and !node.logical.int.signed) .uint64 else .int64,
            .int96 => .int96,
            .float => .float,
            .double => .double,
            .byte_array, .fixed_len_byte_array => switch (node.logical) {
                .decimal => .decimal,
                .float16 => .float16,
                .timestamp => .timestamp96,
                else => .bytes,
            },
            _ => null,
        };
    }

    pub fn isFloat(o: Order) bool {
        return o == .float16 or o == .float or o == .double;
    }

    /// Whether these bytes are a value at all.
    fn valid(o: Order, node: *const Schema.Node, v: []const u8) bool {
        return switch (o) {
            .boolean => v.len == 1 and v[0] <= 1,
            .int32, .uint32, .float => v.len == 4,
            .int64, .uint64, .double => v.len == 8,
            .int96, .timestamp96 => v.len == 12,
            .float16 => v.len == 2,
            // A bound may be shorter than the values: "B" is one for "Blart".
            .bytes => true,
            .decimal => if (node.length > 0) v.len == node.length else v.len > 0,
        };
    }

    pub fn isNan(o: Order, v: []const u8) bool {
        return switch (o) {
            .float16 => std.math.isNan(load(f16, v)),
            .float => std.math.isNan(load(f32, v)),
            .double => std.math.isNan(load(f64, v)),
            else => false,
        };
    }

    /// Two values of the column. Floating point numbers compare as numbers, so that both
    /// zeros are equal; NaN is not allowed.
    pub fn compare(o: Order, a: []const u8, b: []const u8) std.math.Order {
        return switch (o) {
            .boolean => std.math.order(a[0], b[0]),
            .int32 => numbers(i32, a, b),
            .int64 => numbers(i64, a, b),
            .uint32 => numbers(u32, a, b),
            .uint64 => numbers(u64, a, b),
            .int96 => switch (numbers(i32, a[8..], b[8..])) {
                .eq => numbers(i64, a, b),
                else => |x| x,
            },
            .float16 => numbers(f16, a, b),
            .float => numbers(f32, a, b),
            .double => numbers(f64, a, b),
            .bytes => std.mem.order(u8, a, b),
            .timestamp96 => numbers(i96, a, b),
            .decimal => decimals(a, b),
        };
    }

    fn load(comptime T: type, v: []const u8) T {
        const U = switch (T) {
            f16 => u16,
            f32 => u32,
            f64 => u64,
            else => T,
        };
        return @bitCast(std.mem.readInt(U, v[0..@divExact(@bitSizeOf(T), 8)], .little));
    }

    fn numbers(comptime T: type, a: []const u8, b: []const u8) std.math.Order {
        return std.math.order(load(T, a), load(T, b));
    }

    fn decimals(a: []const u8, b: []const u8) std.math.Order {
        // Of no bytes at all, which a column can have, it is 0.
        const negative = a.len > 0 and a[0] >= 0x80;
        if (negative != (b.len > 0 and b[0] >= 0x80)) return if (negative) .lt else .gt;
        // The shorter one is filled up in front with its sign.
        const sign: u8 = if (negative) 0xff else 0;
        const n = @max(a.len, b.len);
        for (0..n) |i| {
            const x = if (i < n - a.len) sign else a[i - (n - a.len)];
            const y = if (i < n - b.len) sign else b[i - (n - b.len)];
            if (x != y) return std.math.order(x, y);
        }
        return .eq;
    }
};

/// What is known of the values of a chunk or a page. All of it is what the file says: a wrong
/// file can hide values this way, and nothing worse.
pub const Bounds = struct {
    /// Null if no conclusion can be drawn from `min` and `max`, which are null then.
    order: ?Order = null,
    /// No value is less, or greater. The values themselves need not be there, and NaN may be.
    min: ?[]const u8 = null,
    max: ?[]const u8 = null,
    nulls: ?u64 = null,
    /// Of floating point numbers. Null means that there may be some.
    nans: ?u64 = null,

    pub fn of(node: *const Schema.Node, column_order: ?format.ColumnOrder, min: ?[]const u8, max: ?[]const u8) Bounds {
        const o = Order.of(node, column_order) orelse return .{};
        var b: Bounds = .{ .order = o, .min = min, .max = max };
        // NaN is no bound: old writers let it in, and with the total order it says that
        // there is nothing else.
        if (min) |v| if (!o.valid(node, v) or o.isNan(v)) {
            b.min = null;
        };
        if (max) |v| if (!o.valid(node, v) or o.isNan(v)) {
            b.max = null;
        };
        if (b.min != null and b.max != null and o.compare(b.min.?, b.max.?) == .gt) {
            b.min = null;
            b.max = null;
        }
        return b;
    }

    /// Of a column chunk with `entries` values and nulls.
    pub fn ofChunk(node: *const Schema.Node, column_order: ?format.ColumnOrder, s: *const format.Statistics, entries: u64) Bounds {
        var b: Bounds = .of(node, column_order, s.min_value, s.max_value);
        if (b.min == null and b.max == null) old: {
            // `min` and `max` are of writers that compared all types as signed ones: good
            // where that is right.
            const o = Order.natural(node) orelse break :old;
            switch (o) {
                .boolean, .int32, .int64, .float, .double => b = .of(node, .type_defined, s.min, s.max),
                else => {},
            }
        }
        b.nulls = known(s.null_count, entries);
        if (b.order) |o| if (o.isFloat()) {
            b.nans = known(s.nan_count, entries);
        };
        return b;
    }

    pub fn known(n: ?i64, most: u64) ?u64 {
        const v = std.math.cast(u64, n orelse return null) orelse return null;
        return if (v <= most) v else null;
    }

    /// Whether there may be a value from `low` to `high`, both included; null is no limit.
    /// False is certain, as far as the file tells the truth.
    pub fn mayHold(b: *const Bounds, low: ?[]const u8, high: ?[]const u8) bool {
        const o = b.order orelse return true;
        for ([_]?[]const u8{ low, high }) |v| if (v) |x| if (o.isNan(x)) return b.nans != 0;
        if (b.max) |max| if (low) |l| if (o.compare(max, l) == .lt) return false;
        if (b.min) |min| if (high) |h| if (o.compare(min, h) == .gt) return false;
        return true;
    }
};

const testing = std.testing;

fn testNode(t: format.Type, length: u31, logical: Schema.Logical) Schema.Node {
    return .{ .name = "x", .repetition = .optional, .type = t, .length = length, .logical = logical, .field_id = null, .parent = 0, .end = 2, .first_leaf = 0, .end_leaf = 1, .def = 1, .rep = 0 };
}

fn testLess(o: Order, a: []const u8, b: []const u8) !void {
    try testing.expectEqual(.lt, o.compare(a, b));
    try testing.expectEqual(.gt, o.compare(b, a));
    try testing.expectEqual(.eq, o.compare(a, a));
}

test "orders of parquet.thrift" {
    try testLess(.boolean, &.{0}, &.{1});
    try testLess(.int32, &.{ 0xff, 0xff, 0xff, 0xff }, &.{ 0, 0, 0, 0 });
    try testLess(.uint32, &.{ 0, 0, 0, 0 }, &.{ 0xff, 0xff, 0xff, 0xff });
    try testLess(.int64, &.{ 0, 0, 0, 0, 0, 0, 0, 0x80 }, &.{ 1, 0, 0, 0, 0, 0, 0, 0 });
    try testLess(.uint64, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, &.{ 0, 0, 0, 0, 0, 0, 0, 0x80 });
    try testLess(.bytes, "a", "\xff");
    try testLess(.bytes, "a", "ab");
    // The day is above the nanoseconds, and may be negative.
    try testLess(.int96, &.{ 9, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0 }, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0 });
    try testLess(.int96, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0 }, &.{ 9, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0 });
    try testLess(.int96, &.{ 9, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff }, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    try testLess(.timestamp96, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x80 }, &.{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    // -256, -1, 0, 127, 128: of the lengths 2, 1 and 3.
    const decimals = [_][]const u8{ &.{ 0xff, 0 }, &.{0xff}, &.{ 0, 0, 0 }, &.{0x7f}, &.{ 0, 0x80 } };
    for (decimals[0 .. decimals.len - 1], decimals[1..]) |a, b| try testLess(.decimal, a, b);
    try testing.expectEqual(.eq, Order.decimal.compare(&.{0xff}, &.{ 0xff, 0xff, 0xff }));
}

test "what bounds of floating point numbers say" {
    const node = testNode(.float, 0, .none);
    const f = struct {
        fn f(v: f32) [4]u8 {
            return @bitCast(v);
        }
    }.f;
    const nan = f(std.math.nan(f32));
    const zero = f(0);
    const minus = f(-0.0);
    const one = f(1);
    const two = f(2);
    // "If the min is +0, the row group may contain -0 values as well", and the reverse.
    try testing.expect(Bounds.of(&node, .type_defined, &zero, &one).mayHold(&minus, &minus));
    try testing.expect(Bounds.of(&node, .type_defined, &f(-1), &minus).mayHold(&zero, null));
    try testing.expect(!Bounds.of(&node, .type_defined, &zero, &one).mayHold(&two, null));
    // "If the min is a NaN, it should be ignored", and the same for the max.
    try testing.expect(Bounds.of(&node, .type_defined, &nan, &one).mayHold(null, &f(-5)));
    try testing.expect(!Bounds.of(&node, .type_defined, &nan, &one).mayHold(&two, null));
    try testing.expect(Bounds.of(&node, .type_defined, &one, &nan).mayHold(&two, null));
    // "When looking for NaN values, min and max should be ignored."
    var b: Bounds = .of(&node, .ieee754_total, &zero, &one);
    try testing.expect(b.mayHold(&nan, &nan));
    b.nans = 0;
    try testing.expect(!b.mayHold(&nan, &nan));
}

test "bounds that are not to be used" {
    const int = testNode(.int32, 0, .none);
    const a = [4]u8{ 1, 0, 0, 0 };
    const b = [4]u8{ 2, 0, 0, 0 };
    const nine = [4]u8{ 9, 0, 0, 0 };
    try testing.expect(!Bounds.of(&int, .type_defined, &a, &b).mayHold(&nine, null));
    // Without a column order, with one that is not known or not for the type.
    for ([_]?format.ColumnOrder{ null, .{ .unknown = 9 }, .ieee754_total, .int96_timestamp }) |o| {
        try testing.expect(Bounds.of(&int, o, &a, &b).mayHold(&nine, null));
    }
    // The wrong way round, and of the wrong length.
    try testing.expect(Bounds.of(&int, .type_defined, &b, &a).mayHold(&nine, null));
    try testing.expect(Bounds.of(&int, .type_defined, a[0..3], b[0..3]).mayHold(&nine, null));
    const day = testNode(.int96, 0, .none);
    try testing.expectEqual(null, Order.of(&day, .type_defined));
    try testing.expectEqual(.int96, Order.of(&day, .int96_timestamp));
    const interval = testNode(.fixed_len_byte_array, 12, .interval);
    try testing.expectEqual(null, Order.of(&interval, .type_defined));

    // The old fields: only for what compares as signed.
    const s: format.Statistics = .{ .min = &a, .max = &b, .null_count = -1, .distinct_count = null, .max_value = null, .min_value = null, .is_max_value_exact = null, .is_min_value_exact = null, .nan_count = null };
    try testing.expect(!Bounds.ofChunk(&int, null, &s, 5).mayHold(&nine, null));
    const unsigned = testNode(.int32, 0, .{ .int = .{ .bits = 32, .signed = false } });
    try testing.expect(Bounds.ofChunk(&unsigned, null, &s, 5).mayHold(&nine, null));
    const long = testNode(.int64, 0, .{ .int = .{ .bits = 64, .signed = false } });
    try testing.expectEqual(.uint64, Order.of(&long, .type_defined));
    const string = testNode(.byte_array, 0, .string);
    try testing.expect(Bounds.ofChunk(&string, null, &s, 5).mayHold("z", null));
    // More nulls than entries, or fewer than none.
    try testing.expectEqual(null, Bounds.ofChunk(&int, null, &s, 5).nulls);
    try testing.expectEqual(null, Bounds.known(6, 5));
    try testing.expectEqual(5, Bounds.known(5, 5));
}

test "a decimal without bytes is zero" {
    // A column can have one, and its bounds are then asked for it.
    try testLess(.decimal, &.{0xff}, "");
    try testLess(.decimal, "", &.{1});
    try testing.expectEqual(.eq, Order.compare(.decimal, "", &.{ 0, 0 }));
    try testing.expectEqual(.eq, Order.compare(.decimal, "", ""));
}
