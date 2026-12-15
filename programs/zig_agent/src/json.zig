//! JSON text exactly as the goldens spell it (spec 01 §2): compact, keys in
//! insertion order, raw UTF-8, `\u00XX` lowercase for other controls, and
//! floats in the shortest round-trip digits with the Rust serializer's layout.

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Value = std.json.Value;
pub const ObjectMap = std.json.ObjectMap;
pub const Array = std.json.Array;

/// A growable byte buffer with the JSON writers this runtime needs.
pub const Out = struct {
    gpa: Allocator,
    list: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator) Out {
        return .{ .gpa = gpa };
    }
    pub fn deinit(o: *Out) void {
        o.list.deinit(o.gpa);
    }
    pub fn items(o: *const Out) []const u8 {
        return o.list.items;
    }
    pub fn toOwned(o: *Out) ![]u8 {
        return o.list.toOwnedSlice(o.gpa);
    }
    pub fn clear(o: *Out) void {
        o.list.clearRetainingCapacity();
    }
    pub fn raw(o: *Out, s: []const u8) !void {
        try o.list.appendSlice(o.gpa, s);
    }
    pub fn byte(o: *Out, c: u8) !void {
        try o.list.append(o.gpa, c);
    }
    pub fn print(o: *Out, comptime fmt: []const u8, args: anytype) !void {
        try o.list.print(o.gpa, fmt, args);
    }
    pub fn str(o: *Out, s: []const u8) !void {
        try writeString(o.gpa, &o.list, s);
    }
    /// One JSON string from several parts.
    pub fn strCat(o: *Out, parts: []const []const u8) !void {
        const s = try std.mem.concat(o.gpa, u8, parts);
        defer o.gpa.free(s);
        try writeString(o.gpa, &o.list, s);
    }
    pub fn int(o: *Out, v: anytype) !void {
        try o.list.print(o.gpa, "{d}", .{v});
    }
    pub fn float(o: *Out, v: f64) !void {
        try writeFloat(o.gpa, &o.list, v);
    }
    pub fn boolean(o: *Out, v: bool) !void {
        try o.raw(if (v) "true" else "false");
    }
    pub fn value(o: *Out, v: Value) !void {
        try writeValue(o.gpa, &o.list, v);
    }
    /// `,"k":` (or `"k":` when `first`).
    pub fn key(o: *Out, k: []const u8, first: bool) !void {
        if (!first) try o.byte(',');
        try o.str(k);
        try o.byte(':');
    }
    pub fn optStr(o: *Out, s: ?[]const u8) !void {
        if (s) |x| try o.str(x) else try o.raw("null");
    }
};

pub fn writeString(gpa: Allocator, list: *std.ArrayList(u8), s: []const u8) !void {
    try list.append(gpa, '"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const esc: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            0x08 => "\\b",
            0x0c => "\\f",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => null,
        };
        if (esc != null or c < 0x20) {
            try list.appendSlice(gpa, s[start..i]);
            if (esc) |e| {
                try list.appendSlice(gpa, e);
            } else {
                try list.print(gpa, "\\u{x:0>4}", .{c});
            }
            start = i + 1;
        }
    }
    try list.appendSlice(gpa, s[start..]);
    try list.append(gpa, '"');
}

/// Shortest round-trip digits, laid out as serde_json writes them: decimal
/// with a fraction for 1e-5 <= |v| < 1e16, otherwise `d.ddde-N` / `d.ddde+N`.
pub fn writeFloat(gpa: Allocator, list: *std.ArrayList(u8), v: f64) !void {
    if (std.math.isNan(v) or std.math.isInf(v)) return list.appendSlice(gpa, "null");
    var buf: [64]u8 = undefined;
    const sci = std.fmt.bufPrint(&buf, "{e}", .{v}) catch return list.appendSlice(gpa, "null");
    var p: usize = 0;
    var neg = false;
    if (sci[0] == '-') {
        neg = true;
        p = 1;
    }
    const e_at = std.mem.indexOfScalar(u8, sci, 'e').?;
    var digits_buf: [32]u8 = undefined;
    var nd: usize = 0;
    for (sci[p..e_at]) |c| {
        if (c != '.') {
            digits_buf[nd] = c;
            nd += 1;
        }
    }
    const exp = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch 0;
    const digits = digits_buf[0..nd];
    if (neg) try list.append(gpa, '-');
    if (nd == 1 and digits[0] == '0') return list.appendSlice(gpa, "0.0");
    // value = 0.d1d2..dn * 10^kk
    const kk: i32 = exp + 1;
    const n: i32 = @intCast(nd);
    if (kk > -5 and kk <= 16) {
        if (kk <= 0) {
            try list.appendSlice(gpa, "0.");
            var z: i32 = 0;
            while (z < -kk) : (z += 1) try list.append(gpa, '0');
            try list.appendSlice(gpa, digits);
        } else if (kk >= n) {
            try list.appendSlice(gpa, digits);
            var z: i32 = n;
            while (z < kk) : (z += 1) try list.append(gpa, '0');
            try list.appendSlice(gpa, ".0");
        } else {
            const k: usize = @intCast(kk);
            try list.appendSlice(gpa, digits[0..k]);
            try list.append(gpa, '.');
            try list.appendSlice(gpa, digits[k..]);
        }
        return;
    }
    try list.append(gpa, digits[0]);
    if (nd > 1) {
        try list.append(gpa, '.');
        try list.appendSlice(gpa, digits[1..]);
    }
    try list.append(gpa, 'e');
    if (exp > 0) try list.append(gpa, '+');
    try list.print(gpa, "{d}", .{exp});
}

pub fn writeValue(gpa: Allocator, list: *std.ArrayList(u8), v: Value) !void {
    switch (v) {
        .null => try list.appendSlice(gpa, "null"),
        .bool => |b| try list.appendSlice(gpa, if (b) "true" else "false"),
        .integer => |i| try list.print(gpa, "{d}", .{i}),
        .float => |f| try writeFloat(gpa, list, f),
        .number_string => |s| try list.appendSlice(gpa, s),
        .string => |s| try writeString(gpa, list, s),
        .array => |a| {
            try list.append(gpa, '[');
            for (a.items, 0..) |item, i| {
                if (i > 0) try list.append(gpa, ',');
                try writeValue(gpa, list, item);
            }
            try list.append(gpa, ']');
        },
        .object => |o| {
            try list.append(gpa, '{');
            var it = o.iterator();
            var first = true;
            while (it.next()) |e| {
                if (!first) try list.append(gpa, ',');
                first = false;
                try writeString(gpa, list, e.key_ptr.*);
                try list.append(gpa, ':');
                try writeValue(gpa, list, e.value_ptr.*);
            }
            try list.append(gpa, '}');
        },
    }
}

/// Compact JSON of `v`, owned by `gpa`.
pub fn stringify(gpa: Allocator, v: Value) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    try writeValue(gpa, &list, v);
    return list.toOwnedSlice(gpa);
}

/// Parse a JSON document into a dynamic value whose memory belongs to
/// `arena` (no separate deinit). Object keys keep their document order.
pub fn parse(arena: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{
        .duplicate_field_behavior = .use_last,
        .allocate = .alloc_always,
    });
}

/// Every complete JSON value in `text`, back to back (whitespace between).
/// Null when anything else is present.
pub fn parseSequenceLast(arena: Allocator, text: []const u8) ?Value {
    var scanner = std.json.Scanner.initCompleteInput(arena, text);
    defer scanner.deinit();
    var last: ?Value = null;
    while (true) {
        const tok = scanner.peekNextTokenType() catch return null;
        if (tok == .end_of_document) break;
        const v = std.json.Value.jsonParse(arena, &scanner, .{
            .duplicate_field_behavior = .use_last,
            .allocate = .alloc_always,
            .max_value_len = text.len,
        }) catch return null;
        last = v;
    }
    return last;
}

pub fn deepCopy(arena: Allocator, v: Value) !Value {
    return switch (v) {
        .string => |s| .{ .string = try arena.dupe(u8, s) },
        .number_string => |s| .{ .number_string = try arena.dupe(u8, s) },
        .array => |a| blk: {
            var na = Array.init(arena);
            try na.ensureTotalCapacity(a.items.len);
            for (a.items) |item| try na.append(try deepCopy(arena, item));
            break :blk .{ .array = na };
        },
        .object => |o| blk: {
            var no = obj(arena);
            var it = o.iterator();
            while (it.next()) |e| try put(&no, arena, try arena.dupe(u8, e.key_ptr.*), try deepCopy(arena, e.value_ptr.*));
            break :blk .{ .object = no };
        },
        else => v,
    };
}

pub fn get(v: Value, k: []const u8) ?Value {
    return switch (v) {
        .object => |o| o.get(k),
        else => null,
    };
}
pub fn getStr(v: Value, k: []const u8) ?[]const u8 {
    const x = get(v, k) orelse return null;
    return switch (x) {
        .string => |s| s,
        else => null,
    };
}
pub fn getObj(v: Value, k: []const u8) ?ObjectMap {
    const x = get(v, k) orelse return null;
    return switch (x) {
        .object => |o| o,
        else => null,
    };
}
pub fn getArr(v: Value, k: []const u8) ?[]Value {
    const x = get(v, k) orelse return null;
    return switch (x) {
        .array => |a| a.items,
        else => null,
    };
}
pub fn getBool(v: Value, k: []const u8) ?bool {
    const x = get(v, k) orelse return null;
    return switch (x) {
        .bool => |b| b,
        else => null,
    };
}
/// A non-negative integer (a whole float counts), else null.
pub fn getU64(v: Value, k: []const u8) ?u64 {
    const x = get(v, k) orelse return null;
    return asU64(x);
}
pub fn asU64(x: Value) ?u64 {
    return switch (x) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        else => null,
    };
}
pub fn asF64(x: Value) ?f64 {
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}
pub fn isNull(v: ?Value) bool {
    const x = v orelse return true;
    return x == .null;
}

pub fn emptyObject(arena: Allocator) Value {
    return .{ .object = obj(arena) };
}

/// 0.16's ObjectMap carries its allocator; 0.17's takes one per call.
const managed_map = @hasField(ObjectMap, "allocator");

/// Object builder that keeps insertion order.
pub fn obj(arena: Allocator) ObjectMap {
    return if (managed_map) ObjectMap.init(arena) else .empty;
}

pub fn put(m: *ObjectMap, arena: Allocator, k: []const u8, v: Value) !void {
    if (managed_map) try m.put(k, v) else try m.put(arena, k, v);
}

/// Unicode scalar count of UTF-8 text (invalid bytes count one each).
pub fn charCount(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const l = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += if (i + l <= s.len) l else 1;
        n += 1;
    }
    return n;
}

/// Byte length of the first `max` scalars of `s`.
pub fn prefixChars(s: []const u8, max: usize) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < max) {
        const l = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += if (i + l <= s.len) l else 1;
        n += 1;
    }
    return s[0..i];
}

/// Byte offset of scalar index `k` (clamped to the end).
pub fn charOffset(s: []const u8, k: usize) usize {
    return prefixChars(s, k).len;
}

/// Lossy UTF-8: invalid sequences become U+FFFD.
pub fn lossy(gpa: Allocator, bytes: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return gpa.dupe(u8, bytes);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    var i: usize = 0;
    while (i < bytes.len) {
        const l = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            try list.appendSlice(gpa, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + l <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + l])) {
            try list.appendSlice(gpa, bytes[i .. i + l]);
            i += l;
        } else {
            try list.appendSlice(gpa, "\u{FFFD}");
            i += 1;
        }
    }
    return list.toOwnedSlice(gpa);
}

test "floats spell like the Rust serializer" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { f64, []const u8 }{
        .{ 0, "0.0" },                                   .{ 3, "3.0" },
        .{ 0.003735, "0.003735" },                       .{ 0.0010002000000000001, "0.0010002000000000001" },
        .{ 1e-5, "0.00001" },                            .{ 9.99e-6, "9.99e-6" },
        .{ 1.5e-6, "1.5e-6" },                           .{ 123456789, "123456789.0" },
        .{ 1e15, "1000000000000000.0" },                 .{ 1e16, "1e+16" },
        .{ 0.0005574, "0.0005574" },                     .{ 3e-6, "3e-6" },
    };
    for (cases) |c| {
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(gpa);
        try writeFloat(gpa, &list, c[0]);
        try std.testing.expectEqualStrings(c[1], list.items);
    }
}

test "strings escape like the Rust serializer" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try writeString(gpa, &list, "a\"b\\c\n\t\x01\x7f/é\u{2028}");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\t\\u0001\x7f/é\u{2028}\"", list.items);
}
