//! SQL values and the rules that act on them: storage classes, column affinity,
//! collations, comparison, casts. The rules are SQLite's (https://sqlite.org/datatype3.html);
//! DECISIONS.md says why.

const std = @import("std");
const num = @import("num.zig");
const Allocator = std.mem.Allocator;

pub const Value = union(enum) {
    null,
    int: i64,
    /// Never NaN: a NaN result is stored as null.
    real: f64,
    text: []const u8,
    blob: []const u8,

    pub fn isNull(v: Value) bool {
        return v == .null;
    }

    pub fn fromReal(r: f64) Value {
        return if (std.math.isNan(r)) .null else .{ .real = r };
    }

    pub fn fromBool(b: bool) Value {
        return .{ .int = @intFromBool(b) };
    }

    pub fn typeName(v: Value) []const u8 {
        return switch (v) {
            .null => "null",
            .int => "integer",
            .real => "real",
            .text => "text",
            .blob => "blob",
        };
    }

    /// A copy whose bytes live in `a`.
    pub fn dupe(v: Value, a: Allocator) Allocator.Error!Value {
        return switch (v) {
            .text => |t| .{ .text = try a.dupe(u8, t) },
            .blob => |b| .{ .blob = try a.dupe(u8, b) },
            else => v,
        };
    }

    /// The bytes of a text or blob, or the text form of a number; null for NULL.
    pub fn asText(v: Value, a: Allocator) Allocator.Error!?[]const u8 {
        switch (v) {
            .null => return null,
            .text, .blob => |t| return t,
            .int => |i| {
                var buf: [24]u8 = undefined;
                return try a.dupe(u8, formatInt(&buf, i));
            },
            .real => |r| {
                var buf: [num.real_buf_len]u8 = undefined;
                return try a.dupe(u8, num.formatReal(&buf, r));
            },
        }
    }

    pub fn asInt(v: Value) i64 {
        return switch (v) {
            .null => 0,
            .int => |i| i,
            .real => |r| num.realToInt(r),
            .text, .blob => |t| num.parseInt(t).value,
        };
    }

    pub fn asReal(v: Value) f64 {
        return switch (v) {
            .null => 0,
            .int => |i| @floatFromInt(i),
            .real => |r| r,
            .text, .blob => |t| num.parse(t).value,
        };
    }

    /// As an arithmetic operand: null, int or real. Text counts by its numeric prefix.
    pub fn toNumeric(v: Value) Value {
        switch (v) {
            .null, .int, .real => return v,
            .text, .blob => |t| {
                const p = num.parse(t);
                if (!p.real) {
                    const i = num.parseInt(t);
                    if (!i.overflow) return .{ .int = i.value };
                }
                return .{ .real = p.value };
            },
        }
    }

    /// Truth value in a condition: null is unknown.
    pub fn truth(v: Value) ?bool {
        return switch (v) {
            .null => null,
            .int => |i| i != 0,
            .real => |r| r != 0,
            .text, .blob => |t| num.parse(t).value != 0,
        };
    }
};

pub fn formatInt(buf: *[24]u8, i: i64) []const u8 {
    return buf[0..std.fmt.printInt(buf, i, 10, .lower, .{})];
}

pub const Affinity = enum(u8) {
    /// An expression that is not a column: it takes the other side's affinity.
    none,
    blob,
    text,
    numeric,
    integer,
    real,

    pub fn isNumeric(a: Affinity) bool {
        return @intFromEnum(a) >= @intFromEnum(Affinity.numeric);
    }

    /// The affinity of a declared column type (datatype3.html, 3.1).
    pub fn ofType(decl: []const u8) Affinity {
        if (has(decl, "INT")) return .integer;
        if (has(decl, "CHAR") or has(decl, "CLOB") or has(decl, "TEXT")) return .text;
        if (decl.len == 0 or has(decl, "BLOB")) return .blob;
        if (has(decl, "REAL") or has(decl, "FLOA") or has(decl, "DOUB")) return .real;
        return .numeric;
    }

    fn has(hay: []const u8, needle: []const u8) bool {
        return std.ascii.findIgnoreCase(hay, needle) != null;
    }

    /// Affinity applied to both sides of a comparison (datatype3.html, 4.2).
    pub fn ofComparison(l: Affinity, r: Affinity) Affinity {
        if (l != .none and r != .none) return if (l.isNumeric() or r.isNumeric()) .numeric else .blob;
        const one = if (l == .none) r else l;
        return if (one == .none) .blob else one;
    }

    /// Whether a comparison under `cmp` leaves stored values of a column with affinity `a`
    /// as they are, so that an index on the column can answer it.
    pub fn indexable(a: Affinity, cmp: Affinity) bool {
        if (cmp == .none or cmp == .blob) return true;
        if (cmp == .text) return a == .text;
        return a.isNumeric();
    }

    /// Convert `v` as storing it in a column of this affinity does.
    pub fn apply(aff: Affinity, v: Value, a: Allocator) Allocator.Error!Value {
        switch (aff) {
            .none, .blob => return v,
            .text => switch (v) {
                .int, .real => return .{ .text = (try v.asText(a)).? },
                else => return v,
            },
            .numeric, .integer => switch (v) {
                .real => |r| return exactInt(r, false),
                .text => |t| return numericText(t, true),
                else => return v,
            },
            .real => switch (v) {
                .int => |i| return .{ .real = @floatFromInt(i) },
                .text => |t| {
                    const n = numericText(t, false);
                    return if (n == .int) .{ .real = @floatFromInt(n.int) } else n;
                },
                else => return v,
            },
        }
    }
};

/// A real with an integer value becomes that integer (the least one only if it was not text:
/// SQLite's rule, kept to the letter).
pub fn exactInt(r: f64, from_text: bool) Value {
    const i = num.realToInt(r);
    if ((i > std.math.minInt(i64) or !from_text) and i < std.math.maxInt(i64) and @as(f64, @floatFromInt(i)) == r) return .{ .int = i };
    return .{ .real = r };
}

/// Text that is a number becomes it; any other text stays.
pub fn numericText(t: []const u8, try_int: bool) Value {
    const p = num.parse(t);
    if (!p.whole or p.special) return .{ .text = t };
    if (!p.real) {
        const i = num.parseInt(t);
        if (!i.overflow) return .{ .int = i.value };
    }
    return if (try_int) exactInt(p.value, true) else .{ .real = p.value };
}

/// CAST(v AS type).
pub fn cast(v: Value, aff: Affinity, a: Allocator) Allocator.Error!Value {
    if (v == .null) return .null;
    switch (aff) {
        .none, .blob => return .{ .blob = (try v.asText(a)).? },
        .text => return .{ .text = (try v.asText(a)).? },
        .integer => return .{ .int = v.asInt() },
        .real => return .{ .real = v.asReal() },
        .numeric => switch (v) {
            .int, .real => return v,
            .text, .blob => |t| {
                const n = (Value{ .text = t }).toNumeric();
                if (n != .real) return n;
                // Unlike storing in a NUMERIC column, a cast makes only small integers.
                const small = @abs(n.real) < 2251799813685248.0 and @trunc(n.real) == n.real;
                return if (small or n.real == -2251799813685248.0) .{ .int = @intFromFloat(n.real) } else n;
            },
            .null => unreachable,
        },
    }
}

pub const Collation = enum {
    binary,
    /// ASCII letters compare without case.
    nocase,
    /// Trailing spaces do not count.
    rtrim,

    pub fn named(name: []const u8) ?Collation {
        inline for (.{ .{ "BINARY", .binary }, .{ "NOCASE", .nocase }, .{ "RTRIM", .rtrim } }) |c|
            if (std.ascii.eqlIgnoreCase(name, c[0])) return c[1];
        return null;
    }

    pub fn order(c: Collation, x: []const u8, y: []const u8) std.math.Order {
        switch (c) {
            .binary => return std.mem.order(u8, x, y),
            .rtrim => return std.mem.order(u8, std.mem.trimEnd(u8, x, " "), std.mem.trimEnd(u8, y, " ")),
            .nocase => {
                const n = @min(x.len, y.len);
                for (x[0..n], y[0..n]) |p, q| {
                    const o = std.math.order(std.ascii.toLower(p), std.ascii.toLower(q));
                    if (o != .eq) return o;
                }
                return std.math.order(x.len, y.len);
            },
        }
    }
};

fn rank(v: Value) u8 {
    return switch (v) {
        .null => 0,
        .int, .real => 1,
        .text => 2,
        .blob => 3,
    };
}

/// Exact: no integer is rounded on the way.
fn orderIntReal(i: i64, r: f64) std.math.Order {
    if (r >= 9223372036854775808.0) return .lt;
    if (r < -9223372036854775808.0) return .gt;
    const t: i64 = @intFromFloat(r);
    if (i != t) return std.math.order(i, t);
    return std.math.order(@as(f64, @floatFromInt(t)), r);
}

/// The total order of values: NULL, numbers, text, blobs.
pub fn order(x: Value, y: Value, coll: Collation) std.math.Order {
    const rx = rank(x);
    const ry = rank(y);
    if (rx != ry) return std.math.order(rx, ry);
    return switch (x) {
        .null => .eq,
        .int => |i| if (y == .int) std.math.order(i, y.int) else orderIntReal(i, y.real),
        .real => |r| if (y == .real) std.math.order(r, y.real) else orderIntReal(y.int, r).invert(),
        .text => |t| coll.order(t, y.text),
        .blob => |b| std.mem.order(u8, b, y.blob),
    };
}

/// Compare as `=`, `<` and the rest do, after affinity conversion; null if either is NULL.
pub fn compare(x0: Value, y0: Value, aff: Affinity, coll: Collation, a: Allocator) Allocator.Error!?std.math.Order {
    if (x0 == .null or y0 == .null) return null;
    const p = try convertPair(x0, y0, aff, a);
    return order(p[0], p[1], coll);
}

/// Both sides of a comparison after its affinity has been applied.
pub fn convertPair(x0: Value, y0: Value, aff: Affinity, a: Allocator) Allocator.Error![2]Value {
    var x = x0;
    var y = y0;
    if (aff.isNumeric()) {
        if (x == .text) x = numericText(x.text, false);
        if (y == .text) y = numericText(y.text, false);
    } else if (aff == .text and (x == .text or y == .text)) {
        x = try Affinity.text.apply(x, a);
        y = try Affinity.text.apply(y, a);
    }
    return .{ x, y };
}

test "comparison is exact across integers and reals" {
    const big: i64 = 9007199254740993; // 2^53 + 1, not a double
    try std.testing.expectEqual(.gt, order(.{ .int = big }, .{ .real = 9007199254740992.0 }, .binary));
    try std.testing.expectEqual(.lt, order(.{ .int = std.math.maxInt(i64) }, .{ .real = 9223372036854775808.0 }, .binary));
    try std.testing.expectEqual(.eq, order(.{ .int = 1 }, .{ .real = 1.0 }, .binary));
    try std.testing.expectEqual(.gt, order(.{ .real = 1.5 }, .{ .int = 1 }, .binary));
    try std.testing.expectEqual(.lt, order(.{ .int = -1 }, .{ .real = -0.5 }, .binary));
}
