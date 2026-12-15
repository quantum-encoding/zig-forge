//! Tool input checks (spec 06 §1.4): coercion of string values to the
//! declared type, then validation against the JSON-Schema subset, with every
//! problem reported at once. `pattern` checks nothing: v1 carries no regex
//! engine, the same as an uncompilable pattern (documented divergence).

const std = @import("std");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;

fn typeName(schema: Value) ?[]const u8 {
    return json.getStr(schema, "type");
}

/// Coerce string values where the schema asks for another type. Returns the
/// (possibly) rewritten value; never fails.
pub fn coerce(arena: Allocator, schema: Value, v: Value) Allocator.Error!Value {
    const ty = typeName(schema) orelse return v;
    switch (v) {
        .string => |s| {
            const t = std.mem.trim(u8, s, " \t\r\n");
            if (std.mem.eql(u8, ty, "integer") or std.mem.eql(u8, ty, "number")) {
                const num = parseNumber(t) orelse return v;
                if (std.mem.eql(u8, ty, "integer")) {
                    switch (num) {
                        .int => |i| return .{ .integer = i },
                        .float => |f| {
                            if (!std.math.isFinite(f) or @floor(f) != f or @abs(f) >= 9007199254740992.0) return v;
                            return .{ .integer = @intFromFloat(f) };
                        },
                    }
                }
                return switch (num) {
                    .int => |i| .{ .integer = i },
                    .float => |f| if (std.math.isFinite(f)) .{ .float = f } else v,
                };
            }
            if (std.mem.eql(u8, ty, "boolean")) {
                if (std.mem.eql(u8, t, "true")) return .{ .bool = true };
                if (std.mem.eql(u8, t, "false")) return .{ .bool = false };
                return v;
            }
            if (std.mem.eql(u8, ty, "array") or std.mem.eql(u8, ty, "object")) {
                const p = json.parse(arena, t) catch return v;
                const want_array = std.mem.eql(u8, ty, "array");
                if ((want_array and p == .array) or (!want_array and p == .object)) return coerce(arena, schema, p);
                return v;
            }
            return v;
        },
        .object => |o| {
            const props = json.getObj(schema, "properties") orelse return v;
            var out = json.obj(arena);
            var it = o.iterator();
            while (it.next()) |e| {
                const sub = props.get(e.key_ptr.*);
                try json.put(&out, arena, e.key_ptr.*, if (sub) |s| try coerce(arena, s, e.value_ptr.*) else e.value_ptr.*);
            }
            return .{ .object = out };
        },
        .array => |a| {
            const items = json.get(schema, "items") orelse return v;
            if (items != .object) return v;
            var out = json.Array.init(arena);
            for (a.items) |x| try out.append(try coerce(arena, items, x));
            return .{ .array = out };
        },
        else => return v,
    }
}

const Num = union(enum) { int: i64, float: f64 };

fn parseNumber(t: []const u8) ?Num {
    if (t.len == 0) return null;
    // A JSON number, exactly.
    var i: usize = 0;
    if (t[i] == '-') i += 1;
    if (i >= t.len or !std.ascii.isDigit(t[i])) return null;
    var is_int = true;
    while (i < t.len) : (i += 1) {
        const ch = t[i];
        if (std.ascii.isDigit(ch)) continue;
        if (ch == '.' or ch == 'e' or ch == 'E' or ch == '+' or ch == '-') {
            is_int = false;
            continue;
        }
        return null;
    }
    if (is_int) {
        if (std.fmt.parseInt(i64, t, 10)) |x| return .{ .int = x } else |_| {}
    }
    const f = std.fmt.parseFloat(f64, t) catch return null;
    return .{ .float = f };
}

pub const Problems = struct {
    arena: Allocator,
    list: std.ArrayList([]const u8) = .empty,

    fn add(p: *Problems, comptime fmt: []const u8, args: anytype) !void {
        try p.list.append(p.arena, try std.fmt.allocPrint(p.arena, fmt, args));
    }
};

fn at(arena: Allocator, path: []const u8) ![]const u8 {
    if (path.len == 0) return "the input";
    return std.fmt.allocPrint(arena, "`{s}`", .{path});
}

/// A value as it appears in a problem sentence: strings quoted and cut to
/// 60 chars plus `…`, everything else compact JSON.
fn show(arena: Allocator, v: Value) ![]const u8 {
    switch (v) {
        .string => |s| {
            if (json.charCount(s) > 60) return std.fmt.allocPrint(arena, "\"{s}…\"", .{json.prefixChars(s, 60)});
            return std.fmt.allocPrint(arena, "\"{s}\"", .{s});
        },
        else => return json.stringify(arena, v),
    }
}

fn kindOf(arena: Allocator, v: Value) ![]const u8 {
    return switch (v) {
        .null => "null",
        .bool => |b| std.fmt.allocPrint(arena, "the boolean {}", .{b}),
        .integer, .float, .number_string => std.fmt.allocPrint(arena, "the number {s}", .{try json.stringify(arena, v)}),
        .string => std.fmt.allocPrint(arena, "the string {s}", .{try show(arena, v)}),
        .array => "an array",
        .object => "an object",
    };
}

fn matchesType(ty: []const u8, v: Value) bool {
    const eql = std.mem.eql;
    if (eql(u8, ty, "string")) return v == .string;
    if (eql(u8, ty, "boolean")) return v == .bool;
    if (eql(u8, ty, "null")) return v == .null;
    if (eql(u8, ty, "array")) return v == .array;
    if (eql(u8, ty, "object")) return v == .object;
    if (eql(u8, ty, "number")) return v == .integer or v == .float or v == .number_string;
    if (eql(u8, ty, "integer")) return switch (v) {
        .integer => true,
        .float => |f| std.math.isFinite(f) and @floor(f) == f,
        else => false,
    };
    return true;
}

fn article(ty: []const u8) []const u8 {
    const eql = std.mem.eql;
    if (eql(u8, ty, "string")) return "a string";
    if (eql(u8, ty, "number")) return "a number";
    if (eql(u8, ty, "integer")) return "an integer";
    if (eql(u8, ty, "boolean")) return "a boolean";
    if (eql(u8, ty, "array")) return "an array";
    if (eql(u8, ty, "object")) return "an object";
    if (eql(u8, ty, "null")) return "a null";
    return ty;
}

fn jsonEqual(arena: Allocator, a: Value, b: Value) bool {
    const x = json.stringify(arena, a) catch return false;
    const y = json.stringify(arena, b) catch return false;
    return std.mem.eql(u8, x, y);
}

fn fmtNum(arena: Allocator, f: f64) ![]const u8 {
    return std.fmt.allocPrint(arena, "{d}", .{f});
}

fn checkNode(p: *Problems, schema: Value, v: Value, path: []const u8) !void {
    if (schema != .object) return;
    const a = p.arena;
    if (typeName(schema)) |ty| {
        if (!matchesType(ty, v)) {
            try p.add("{s} must be {s} but {s} was given", .{ try at(a, path), article(ty), try kindOf(a, v) });
            return;
        }
    }
    if (json.getArr(schema, "enum")) |allowed| {
        var ok = false;
        for (allowed) |x| if (jsonEqual(a, x, v)) {
            ok = true;
        };
        if (!ok) {
            var list: std.ArrayList(u8) = .empty;
            for (allowed, 0..) |x, i| {
                if (i > 0) try list.appendSlice(a, ", ");
                try list.appendSlice(a, try show(a, x));
            }
            try p.add("{s} is {s} — allowed values are {s}", .{ try at(a, path), try show(a, v), list.items });
        }
    }
    if (json.get(schema, "const")) |c| if (!jsonEqual(a, c, v)) {
        try p.add("{s} is {s} — the only allowed value is {s}", .{ try at(a, path), try show(a, v), try show(a, c) });
    };
    if (json.asF64(v)) |n| if (v != .string) {
        if (json.get(schema, "minimum")) |m| if (json.asF64(m)) |mf| if (n < mf) {
            try p.add("{s} is {s} but the minimum is {s}", .{ try at(a, path), try fmtNum(a, n), try json.stringify(a, m) });
        };
        if (json.get(schema, "maximum")) |m| if (json.asF64(m)) |mf| if (n > mf) {
            try p.add("{s} is {s} but the maximum is {s}", .{ try at(a, path), try fmtNum(a, n), try json.stringify(a, m) });
        };
    };
    switch (v) {
        .string => |s| {
            const n = json.charCount(s);
            if (json.getU64(schema, "minLength")) |m| if (n < m) {
                try p.add("{s} is {d} {s} long, shorter than the minimum {d}", .{ try at(a, path), n, if (n == 1) "character" else "characters", m });
            };
            if (json.getU64(schema, "maxLength")) |m| if (n > m) {
                try p.add("{s} is {d} characters long, longer than the maximum {d}", .{ try at(a, path), n, m });
            };
        },
        .array => |arr| {
            const n = arr.items.len;
            if (json.getU64(schema, "minItems")) |m| if (n < m) {
                try p.add("{s} has {d} {s}, fewer than the minimum {d}", .{ try at(a, path), n, if (n == 1) "item" else "items", m });
            };
            if (json.getU64(schema, "maxItems")) |m| if (n > m) {
                try p.add("{s} has {d} items, more than the maximum {d}", .{ try at(a, path), n, m });
            };
            if (json.get(schema, "items")) |items| if (items == .object) {
                for (arr.items, 0..) |x, i| {
                    try checkNode(p, items, x, try std.fmt.allocPrint(a, "{s}[{d}]", .{ path, i }));
                }
            };
        },
        .object => |o| {
            const props = json.getObj(schema, "properties");
            if (json.getArr(schema, "required")) |req| for (req) |r| if (r == .string) {
                if (o.get(r.string) == null) {
                    try p.add("{s} is missing (required)", .{try at(a, try child(a, path, r.string))});
                }
            };
            const ap = json.get(schema, "additionalProperties");
            const combinators = [_][]const u8{ "allOf", "anyOf", "oneOf", "$ref", "not", "if", "dependentSchemas" };
            var combined = false;
            for (combinators) |k| if (json.get(schema, k) != null) {
                combined = true;
            };
            if (ap != null and ap.? == .bool and !ap.?.bool and !combined) {
                var extra: std.ArrayList([]const u8) = .empty;
                var it = o.iterator();
                while (it.next()) |e| {
                    const known = if (props) |pp| pp.get(e.key_ptr.*) != null else false;
                    if (!known) try extra.append(a, e.key_ptr.*);
                }
                if (extra.items.len > 0) {
                    std.mem.sort([]const u8, extra.items, {}, lessStr);
                    var names: std.ArrayList([]const u8) = .empty;
                    if (props) |pp| {
                        var pi = pp.iterator();
                        while (pi.next()) |e| try names.append(a, e.key_ptr.*);
                    }
                    std.mem.sort([]const u8, names.items, {}, lessStr);
                    var el: std.ArrayList(u8) = .empty;
                    for (extra.items, 0..) |k, i| {
                        if (i > 0) try el.appendSlice(a, ", ");
                        try el.print(a, "`{s}`", .{k});
                    }
                    const nl = try std.mem.join(a, ", ", names.items);
                    try p.add("{s} has no parameter {s} — this tool accepts only {s}", .{ try at(a, path), el.items, nl });
                }
            }
            if (props) |pp| {
                var pi = pp.iterator();
                while (pi.next()) |e| {
                    if (o.get(e.key_ptr.*)) |x| try checkNode(p, e.value_ptr.*, x, try child(a, path, e.key_ptr.*));
                }
            }
        },
        else => {},
    }
}

fn child(a: Allocator, path: []const u8, k: []const u8) ![]const u8 {
    if (path.len == 0) return a.dupe(u8, k);
    return std.fmt.allocPrint(a, "{s}.{s}", .{ path, k });
}

fn lessStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

/// Null when the input matches; else the refusal sentence.
pub fn validate(arena: Allocator, tool: []const u8, schema: Value, input: Value) !?[]const u8 {
    if (json.get(schema, "properties") == null and json.get(schema, "required") == null) return null;
    var p: Problems = .{ .arena = arena };
    try checkNode(&p, schema, input, "");
    if (p.list.items.len == 0) return null;
    const joined = try std.mem.join(arena, "; ", p.list.items);
    return try std.fmt.allocPrint(arena, "{s}: the input does not match the tool's schema — {s}. The call was NOT executed. Re-issue it with input matching the schema.", .{ tool, joined });
}

test "schema refusal sentence" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const schema = try json.parse(a, "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\",\"minimum\":1}},\"required\":[\"path\"],\"additionalProperties\":false}");
    const input = try json.parse(a, "{\"path\":\"a\",\"limit\":\"ten\"}");
    const c = try coerce(a, schema, input);
    const msg = (try validate(a, "read_file", schema, c)).?;
    try std.testing.expectEqualStrings("read_file: the input does not match the tool's schema — `limit` must be an integer but the string \"ten\" was given. The call was NOT executed. Re-issue it with input matching the schema.", msg);
    const ok = try coerce(a, schema, try json.parse(a, "{\"path\":\"a\",\"limit\":\"50.0\"}"));
    try std.testing.expectEqual(@as(i64, 50), json.get(ok, "limit").?.integer);
    try std.testing.expect((try validate(a, "read_file", schema, ok)) == null);
}
