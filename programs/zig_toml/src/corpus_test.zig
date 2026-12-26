//! The TOML 1.0.0 cases of toml-test, whose documents and answers are its authors'.

const std = @import("std");
const toml = @import("zig_toml");
const testing = std.testing;

const cases = @embedFile("vectors/toml-test.jsonl");

fn same(v: toml.Value, says: std.json.Value) bool {
    if (says == .array) {
        if (v != .array or v.array.items.items.len != says.array.items.len) return false;
        for (v.array.items.items, says.array.items) |x, y| if (!same(x, y)) return false;
        return true;
    }
    const o = says.object;
    if (o.count() == 2 and o.get("type") != null and o.get("value") != null and o.get("type").? == .string) {
        const kind = o.get("type").?.string;
        const text = o.get("value").?.string;
        return switch (v) {
            .string => |s| std.mem.eql(u8, kind, "string") and std.mem.eql(u8, s, text),
            .integer => |i| std.mem.eql(u8, kind, "integer") and i == std.fmt.parseInt(i64, text, 10) catch return false,
            .float => |f| {
                if (!std.mem.eql(u8, kind, "float")) return false;
                const x = std.fmt.parseFloat(f64, text) catch return false;
                return if (std.math.isNan(x)) std.math.isNan(f) else f == x;
            },
            .boolean => |b| std.mem.eql(u8, kind, "bool") and b == std.mem.eql(u8, text, "true"),
            .datetime => |d| std.mem.startsWith(u8, kind, if (d[2] == ':') "time-local" else "date") and sameTime(d, text),
            else => false,
        };
    }
    return v == .table and sameTable(v.table, o);
}

/// The answers have `T` and `Z`, and fractions without zeros at the end or with three digits.
fn sameTime(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var k: usize = 0;
    while (true) {
        if (i < a.len and i > 8 and a[i] == '.' or k < b.len and k > 7 and b[k] == '.') {
            var x: u64 = 0;
            var y: u64 = 0;
            i = fraction(a, i, &x);
            k = fraction(b, k, &y);
            if (x != y) return false;
        }
        if (i == a.len or k == b.len) return i == a.len and k == b.len;
        const c = if (a[i] == ' ') 'T' else std.ascii.toUpper(a[i]);
        if (c != b[k]) return false;
        i += 1;
        k += 1;
    }
}

fn fraction(s: []const u8, from: usize, nanos: *u64) usize {
    if (from == s.len or s[from] != '.') return from;
    var i = from + 1;
    var unit: u64 = 100_000_000;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        nanos.* += unit * (s[i] - '0');
        unit /= 10;
    }
    return i;
}

fn sameTable(t: *const toml.Table, o: std.json.ObjectMap) bool {
    if (t.count() != o.count()) return false;
    var it = o.iterator();
    while (it.next()) |e| if (!same(t.get(e.key_ptr.*) orelse return false, e.value_ptr.*)) return false;
    return true;
}

test "toml-test: every case of TOML 1.0.0" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var valid: usize = 0;
    var invalid: usize = 0;
    var wrong: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, cases, '\n');
    while (lines.next()) |line| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const Case = struct { name: []const u8, toml: []const u8, says: std.json.Value };
        const case = try std.json.parseFromSliceLeaky(Case, a, line, .{});
        const decoder = std.base64.standard.Decoder;
        const text = try a.alloc(u8, try decoder.calcSizeForSlice(case.toml));
        try decoder.decode(text, case.toml);
        const refused = case.says == .null;
        if (refused) invalid += 1 else valid += 1;
        var t = toml.parseToml(testing.allocator, text) catch |e| {
            if (refused) continue;
            std.debug.print("{s}: {t}\n", .{ case.name, e });
            wrong += 1;
            continue;
        };
        defer t.deinit(testing.allocator);
        if (!refused and sameTable(&t, case.says.object)) continue;
        std.debug.print("{s}: {s}\n", .{ case.name, if (refused) "read" else "read as something else" });
        wrong += 1;
    }
    try testing.expectEqual(0, wrong);
    try testing.expectEqual(208, valid);
    try testing.expectEqual(509, invalid);
}
