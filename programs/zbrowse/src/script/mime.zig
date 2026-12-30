//! Media types as the MIME Sniffing standard §4 reads and writes them, and Fetch §2.2.2 takes them
//! from `Content-Type`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.ascii.eqlIgnoreCase;
const isToken = @import("network.zig").isToken;

const white = " \t\r\n";

pub const Type = struct {
    /// In small letters, such as "text/html".
    essence: []const u8,
    params: []const Param = &.{},

    pub const Param = struct { name: []const u8, value: []const u8 };

    pub fn get(t: *const Type, name: []const u8) ?[]const u8 {
        for (t.params) |p| if (std.mem.eql(u8, p.name, name)) return p.value;
        return null;
    }

    pub fn write(t: *const Type, a: Allocator) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, t.essence);
        for (t.params) |p| {
            try out.print(a, ";{s}=", .{p.name});
            if (isToken(p.value)) {
                try out.appendSlice(a, p.value);
                continue;
            }
            try out.append(a, '"');
            for (p.value) |c| {
                if (c == '"' or c == '\\') try out.append(a, '\\');
                try out.append(a, c);
            }
            try out.append(a, '"');
        }
        return out.items;
    }
};

/// How many are read. Each is compared with all before it.
const max_params = 1000;

/// Null for what is no media type. Everything in it is from `a`.
pub fn parse(a: Allocator, s_in: []const u8) error{OutOfMemory}!?Type {
    const s = std.mem.trim(u8, s_in, white);
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse return null;
    var i = std.mem.indexOfScalarPos(u8, s, slash, ';') orelse s.len;
    const sub = std.mem.trimEnd(u8, s[slash + 1 .. i], white);
    if (!isToken(s[0..slash]) or !isToken(sub)) return null;
    var list: std.ArrayList(Type.Param) = .empty;
    var read: usize = 0;
    while (i < s.len and read < max_params) : (read += 1) {
        i += 1;
        while (i < s.len and std.mem.indexOfScalar(u8, white, s[i]) != null) i += 1;
        const from = i;
        while (i < s.len and s[i] != ';' and s[i] != '=') i += 1;
        const name = try std.ascii.allocLowerString(a, s[from..i]);
        if (i >= s.len) break;
        if (s[i] == ';') continue;
        i += 1;
        var value: []const u8 = "";
        if (i < s.len and s[i] == '"') {
            value = try quoted(a, s, &i);
            while (i < s.len and s[i] != ';') i += 1;
        } else {
            const start = i;
            while (i < s.len and s[i] != ';') i += 1;
            value = std.mem.trimEnd(u8, s[start..i], white);
            if (value.len == 0) continue;
        }
        const known = for (list.items) |p| {
            if (std.mem.eql(u8, p.name, name)) break true;
        } else false;
        const fine = for (value) |c| {
            if (c != '\t' and (c < 0x20 or c == 0x7f)) break false;
        } else true;
        if (!known and fine and isToken(name)) try list.append(a, .{ .name = name, .value = try a.dupe(u8, value) });
    }
    return .{ .essence = try std.ascii.allocLowerString(a, try std.mem.concat(a, u8, &.{ s[0..slash], "/", sub })), .params = list.items };
}

/// The text of the quoted string at `i`, which is moved behind it.
fn quoted(a: Allocator, s: []const u8, i: *usize) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    i.* += 1;
    while (i.* < s.len) : (i.* += 1) {
        if (s[i.*] == '"') {
            i.* += 1;
            break;
        }
        if (s[i.*] == '\\' and i.* + 1 < s.len) i.* += 1;
        try out.append(a, s[i.*]);
    }
    return out.items;
}

/// The type a `Content-Type` header names, which may be several headers' values with commas between.
pub fn extract(a: Allocator, header: []const u8) error{OutOfMemory}!?Type {
    var found: ?Type = null;
    var charset: ?[]const u8 = null;
    var rest: ?[]const u8 = header;
    while (rest) |r| {
        const end = comma(r);
        rest = if (end < r.len) r[end + 1 ..] else null;
        var t = try parse(a, r[0..end]) orelse continue;
        if (std.mem.eql(u8, t.essence, "*/*")) continue;
        const same = if (found) |f| std.mem.eql(u8, f.essence, t.essence) else false;
        if (!same) charset = null;
        if (t.get("charset")) |c| charset = c else if (charset) |c| {
            t.params = try std.mem.concat(a, Type.Param, &.{ t.params, &.{.{ .name = "charset", .value = c }} });
        }
        found = t;
    }
    return found;
}

/// Where the first comma outside quotes is, else the end.
fn comma(s: []const u8) usize {
    var in = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '"') in = !in;
        if (in and s[i] == '\\') i += 1;
        if (!in and s[i] == ',') return i;
    }
    return s.len;
}

/// "JSON MIME type".
pub fn isJson(t: ?Type) bool {
    const x = t orelse return false;
    return std.mem.eql(u8, x.essence, "application/json") or std.mem.eql(u8, x.essence, "text/json") or std.mem.endsWith(u8, x.essence, "+json");
}

pub fn isEssence(t: ?Type, name: []const u8) bool {
    return if (t) |x| eql(x.essence, name) else false;
}

test "no more parameters are read than may be kept" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = (try parse(arena.allocator(), comptime "a/b" ++ repeated(max_params) ++ ";b=2")).?;
    try std.testing.expectEqual(@as(usize, 1), t.params.len);
}

fn repeated(comptime n: usize) *const [n * 4]u8 {
    @setEvalBranchQuota(10 * n);
    var out: [n * 4]u8 = undefined;
    for (0..n) |i| out[i * 4 ..][0..4].* = ";a=1".*;
    const done = out;
    return &done;
}

test "media types read and written" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ " Text/HTML ; Charset=GBK ", "text/html;charset=GBK" },
        .{ "text/html;charset=\"gbk\"x;charset=y", "text/html;charset=gbk" },
        .{ "text/html;charset=\" a\\\"b\"", "text/html;charset=\" a\\\"b\"" },
        .{ "text/html;a=;b;c=d", "text/html;c=d" },
        .{ "text/html;a=\"\"", "text/html;a=\"\"" },
        .{ "text/html;(=x;y=(", "text/html;y=\"(\"" },
        .{ "x/x;x=\"", "x/x;x=\"\"" },
    }) |c| try testing.expectEqualStrings(c[1], try (try parse(a, c[0])).?.write(a));
    for ([_][]const u8{ "", "text", "/", "text/", "/html", "te xt/html", "text/ht ml", "text/html/x" }) |s| try testing.expect(try parse(a, s) == null);
    // The examples of Fetch §2.2.2.
    for ([_][2][]const u8{
        .{ "text/plain;charset=gbk, text/html", "text/html" },
        .{ "text/html;charset=gbk;a=b, text/html;x=y", "text/html;x=y;charset=gbk" },
        .{ "text/html;charset=gbk;a=b, */*, text/html", "text/html;charset=gbk" },
        .{ "text/html, */*", "text/html" },
        .{ "text/html, */*;charset=gbk", "text/html" },
        .{ "text/html, x", "text/html" },
        .{ "text/html;a=\"x, y/z\"", "text/html;a=\"x, y/z\"" },
        .{ "text/html;\"", "text/html" },
    }) |c| try testing.expectEqualStrings(c[1], try (try extract(a, c[0])).?.write(a));
    try testing.expect(try extract(a, "x") == null);
}
