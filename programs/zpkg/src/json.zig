//! JSON as TUF needs it: strict parsing with bounds on depth and keys, typed access, and the
//! canonical form that signatures cover (OLPC canonical JSON: keys in byte order, only `"` and `\`
//! escaped, integers only).

const std = @import("std");
const limits = @import("limits.zig");

pub const Value = std.json.Value;
pub const ObjectMap = std.json.ObjectMap;
pub const Error = error{ InvalidJson, OutOfMemory };

/// The tree borrows from `bytes` and `arena`.
pub fn parse(arena: std.mem.Allocator, bytes: []const u8) Error!Value {
    try checkShape(bytes);
    const v = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
    return v;
}

/// Before anything is put into a map.
fn checkShape(bytes: []const u8) Error!void {
    var depth: usize = 0;
    // A colon outside a string is a key's.
    var colons: [limits.max_json_depth + 1]usize = @splat(0);
    var in_string = false;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const c = bytes[i];
        if (in_string) {
            if (c == '\\') i += 1 else if (c == '"') in_string = false;
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > limits.max_json_depth) return error.InvalidJson;
                colons[depth] = 0;
            },
            ':' => {
                colons[depth] += 1;
                if (colons[depth] > limits.max_json_keys) return error.InvalidJson;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
}

pub fn object(v: Value) Error!ObjectMap {
    return if (v == .object) v.object else error.InvalidJson;
}

pub fn get(o: ObjectMap, key: []const u8) Error!Value {
    return o.get(key) orelse error.InvalidJson;
}

pub fn getObject(o: ObjectMap, key: []const u8) Error!ObjectMap {
    return object(try get(o, key));
}

pub fn getArray(o: ObjectMap, key: []const u8) Error![]const Value {
    const v = try get(o, key);
    return if (v == .array) v.array.items else error.InvalidJson;
}

pub fn getString(o: ObjectMap, key: []const u8) Error![]const u8 {
    return string(try get(o, key));
}

pub fn string(v: Value) Error![]const u8 {
    return if (v == .string) v.string else error.InvalidJson;
}

pub fn getBool(o: ObjectMap, key: []const u8, default: bool) Error!bool {
    const v = o.get(key) orelse return default;
    return if (v == .bool) v.bool else error.InvalidJson;
}

/// An integer from `min` up to 2^53, the range every JSON library agrees on.
pub fn getInt(o: ObjectMap, key: []const u8, min: i64) Error!i64 {
    const v = try get(o, key);
    if (v != .integer or v.integer < min or v.integer > limits.max_version) return error.InvalidJson;
    return v.integer;
}

/// The canonical form. Floats and integers beyond 64 bits have none.
pub fn canonical(arena: std.mem.Allocator, v: Value) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try writeCanonical(arena, &out, v, 0);
    return out.items;
}

fn writeCanonical(a: std.mem.Allocator, out: *std.ArrayList(u8), v: Value, depth: usize) Error!void {
    if (depth > limits.max_json_depth) return error.InvalidJson;
    switch (v) {
        .null => try out.appendSlice(a, "null"),
        .bool => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .integer => |n| try out.print(a, "{d}", .{n}),
        .float, .number_string => return error.InvalidJson,
        .string => |s| try writeCanonicalString(a, out, s),
        .array => |arr| {
            try out.append(a, '[');
            for (arr.items, 0..) |item, i| {
                if (i != 0) try out.append(a, ',');
                try writeCanonical(a, out, item, depth + 1);
            }
            try out.append(a, ']');
        },
        .object => |o| {
            const keys = try a.dupe([]const u8, o.keys());
            std.mem.sort([]const u8, keys, {}, lessThan);
            try out.append(a, '{');
            for (keys, 0..) |k, i| {
                if (i != 0) try out.append(a, ',');
                try writeCanonicalString(a, out, k);
                try out.append(a, ':');
                try writeCanonical(a, out, o.get(k).?, depth + 1);
            }
            try out.append(a, '}');
        },
    }
}

fn writeCanonicalString(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) Error!void {
    try out.append(a, '"');
    for (s) |c| {
        if (c == '"' or c == '\\') try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, '"');
}

pub fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Any value as ordinary JSON text.
pub fn stringify(a: std.mem.Allocator, v: anytype) Error![]u8 {
    return std.json.Stringify.valueAlloc(a, v, .{ .whitespace = .indent_1, .emit_null_optional_fields = false }) catch error.OutOfMemory;
}

pub fn hexDigest(bytes: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

/// Exactly `n` bytes of hex, either case.
pub fn unhex(comptime n: usize, s: []const u8) Error![n]u8 {
    var out: [n]u8 = undefined;
    if (s.len != 2 * n) return error.InvalidJson;
    _ = std.fmt.hexToBytes(&out, s) catch return error.InvalidJson;
    return out;
}
