//! File names: wildcards, `vpath` searches, libraries and modification times.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const vars = @import("vars.zig");
const files = @import("files.zig");
const Make = make.Make;
const Error = make.Error;
const Allocator = std.mem.Allocator;
const Time = files.Time;

/// The names in the directories that are asked about often. They hold until make changes a file
/// or runs a command, and are not used while a job runs.
pub const Listings = struct {
    const often = 64;
    const Context = struct {
        pub fn hash(_: Context, s: []const u8) u64 {
            var h: std.hash.Wyhash = .init(0);
            for (s) |b| h.update(&.{std.ascii.toLower(b)});
            return h.final();
        }
        pub fn eql(_: Context, a: []const u8, b: []const u8) bool {
            return std.ascii.eqlIgnoreCase(a, b);
        }
    };
    const Listing = struct {
        asked: usize = 0,
        a: Allocator,
        names: std.HashMapUnmanaged([]const u8, void, Context, 80) = .empty,
        failed: bool = false,

        fn each(ctx: *anyopaque, name: []const u8) void {
            const l: *Listing = @ptrCast(@alignCast(ctx));
            const own = l.a.dupe(u8, name) catch {
                l.failed = true;
                return;
            };
            l.names.put(l.a, own, {}) catch {
                l.failed = true;
            };
        }
    };

    arena: ?std.heap.ArenaAllocator = null,
    map: std.StringHashMapUnmanaged(*Listing) = .empty,

    pub fn forget(l: *Listings) void {
        if (l.map.count() == 0) return;
        l.map = .empty;
        _ = l.arena.?.reset(.{ .retain_with_limit = 1 << 20 });
    }

    /// Whether the directory surely has no such name. Letters of either case count as the same
    /// and other alphabets are not judged: some file systems see no difference.
    fn lacks(m: *Make, name: []const u8) Error!bool {
        const l = &m.listings;
        if (m.jobs.list.items.len > 0) return false;
        const slash = std.mem.lastIndexOfScalar(u8, name, '/');
        const base = if (slash) |i| name[i + 1 ..] else name;
        if (base.len == 0 or text.eql(base, ".") or text.eql(base, "..")) return false;
        for (base) |b| if (b >= 0x80) return false;
        const dir = if (slash) |i| name[0 .. i + 1] else "./";
        if (l.arena == null) l.arena = .init(m.gpa);
        const a = l.arena.?.allocator();
        const x = l.map.get(dir) orelse x: {
            const x = try a.create(Listing);
            x.* = .{ .a = a };
            try l.map.put(a, try a.dupe(u8, dir), x);
            break :x x;
        };
        x.asked += 1;
        if (x.asked < often) return false;
        if (x.asked == often) {
            const p = try m.path(dir);
            defer m.gpa.free(p);
            m.sys.listDir(p, x, Listing.each) catch |e| {
                // Without the directory there is no such file.
                if (e != error.NoEnt) x.failed = true;
            };
        }
        return !x.failed and !x.names.contains(base);
    }
};

/// A dangling link is a name that exists.
pub fn exists(m: *Make, name: []const u8) Error!bool {
    if (name.len == 0) return false;
    if (try Listings.lacks(m, name)) return false;
    const p = try m.path(name);
    defer m.gpa.free(p);
    _ = m.sys.stat(p, false) catch return false;
    return true;
}

pub fn mtimeOf(m: *Make, name: []const u8) Error!i64 {
    if (name.len == 0) return Time.missing;
    const p = try m.path(name);
    defer m.gpa.free(p);
    const st = m.sys.stat(p, true) catch |e| {
        if (m.opt.check_symlinks) if (m.sys.stat(p, false)) |l| return real(l.mtime) else |_| {};
        if (e != error.NoEnt and e != error.NotDir) m.warn(.{}, "stat: {s}: {s}", .{ name, @import("sys.zig").message(e) });
        return Time.missing;
    };
    var t = real(st.mtime);
    if (m.opt.check_symlinks) {
        // The newest of the links on the way counts too.
        var cur = try m.gpa.dupe(u8, name);
        defer m.gpa.free(cur);
        for (0..40) |_| {
            const q = try m.path(cur);
            defer m.gpa.free(q);
            const l = m.sys.stat(q, false) catch break;
            if (l.kind != .link) break;
            t = @max(t, real(l.mtime));
            var buf: [4096]u8 = undefined;
            const to = m.sys.readlink(q, &buf) catch break;
            const next = if (to.len > 0 and to[0] == '/') try m.gpa.dupe(u8, to) else try std.mem.concat(m.gpa, u8, &.{ text.dirPart(cur), to });
            m.gpa.free(cur);
            cur = next;
        }
    }
    return t;
}
fn real(t: i64) i64 {
    return std.math.clamp(t, Time.old + 1, Time.new - 1);
}

// ---- Wildcards ----

pub fn hasMagic(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '\\' => i += 1,
        '*', '?', '[' => return true,
        else => {},
    };
    return false;
}

fn bracket(p: []const u8, b: u8) ?struct { hit: bool, len: usize } {
    var i: usize = 1;
    const not = i < p.len and (p[i] == '!' or p[i] == '^');
    if (not) i += 1;
    var hit = false;
    const start = i;
    while (i < p.len) {
        if (p[i] == ']' and i > start) return .{ .hit = hit != not, .len = i + 1 };
        if (p[i] == '[' and i + 1 < p.len and p[i + 1] == ':') {
            if (std.mem.indexOfPos(u8, p, i + 2, ":]")) |e| {
                if (inClass(p[i + 2 .. e], b)) hit = true;
                i = e + 2;
                continue;
            }
        }
        if (p[i] == '\\' and i + 1 < p.len) i += 1;
        const lo = p[i];
        i += 1;
        var hi = lo;
        if (i + 1 < p.len and p[i] == '-' and p[i + 1] != ']') {
            i += 1;
            if (p[i] == '\\' and i + 1 < p.len) i += 1;
            hi = p[i];
            i += 1;
        }
        if (lo <= b and b <= hi) hit = true;
    }
    return null;
}
fn inClass(name: []const u8, b: u8) bool {
    const A = std.ascii;
    const list = .{
        .{ "alpha", A.isAlphabetic }, .{ "digit", A.isDigit },      .{ "alnum", A.isAlphanumeric }, .{ "upper", A.isUpper },
        .{ "lower", A.isLower },      .{ "space", A.isWhitespace }, .{ "xdigit", A.isHex },         .{ "cntrl", A.isControl },
        .{ "print", A.isPrint },
    };
    inline for (list) |e| if (text.eql(name, e[0])) return e[1](b);
    if (text.eql(name, "blank")) return text.isBlank(b);
    if (text.eql(name, "graph")) return b > ' ' and b < 127;
    if (text.eql(name, "punct")) return b > ' ' and b < 127 and !A.isAlphanumeric(b);
    return false;
}

/// Matches one component of a path. In time at most pattern times name.
pub fn matches(p: []const u8, s: []const u8) bool {
    if (s.len > 0 and s[0] == '.' and (p.len == 0 or p[0] != '.')) return false;
    var i: usize = 0;
    var j: usize = 0;
    var star: ?usize = null;
    var at: usize = 0;
    while (j < s.len) {
        if (i < p.len) switch (p[i]) {
            '*' => {
                star = i;
                at = j;
                i += 1;
                continue;
            },
            '?' => {
                i += 1;
                j += 1;
                continue;
            },
            '[' => if (bracket(p[i..], s[j])) |r| {
                if (r.hit) {
                    i += r.len;
                    j += 1;
                    continue;
                }
            } else if (s[j] == '[') {
                i += 1;
                j += 1;
                continue;
            },
            else => {
                const q = @intFromBool(p[i] == '\\' and i + 1 < p.len);
                if (p[i + q] == s[j]) {
                    i += @as(usize, 1) + q;
                    j += 1;
                    continue;
                }
            },
        };
        const st = star orelse return false;
        at += 1;
        j = at;
        i = st + 1;
    }
    while (i < p.len and p[i] == '*') i += 1;
    return i == p.len;
}

const Names = struct {
    a: Allocator,
    pattern: []const u8,
    list: std.ArrayList([]const u8) = .empty,
    failed: bool = false,

    fn each(ctx: *anyopaque, name: []const u8) void {
        const n: *Names = @ptrCast(@alignCast(ctx));
        if (!matches(n.pattern, name)) return;
        const own = n.a.dupe(u8, name) catch return n.fail();
        n.list.append(n.a, own) catch return n.fail();
    }
    fn fail(n: *Names) void {
        n.failed = true;
    }
};

/// Adds the files that match, sorted. When there is none, or `s` has no wildcard: `s`
/// itself, or with `must_exist` only if there is such a file.
pub fn glob(m: *Make, a: Allocator, s0: []const u8, out: *std.ArrayList([]const u8), must_exist: bool) Error!void {
    const s = if (s0.len > 0 and s0[0] == '~') try tilde(m, a, s0) else s0;
    if (std.mem.indexOfAny(u8, s, "*?[") == null) {
        if (!must_exist or try exists(m, s)) try out.append(a, s);
        return;
    }
    if (!hasMagic(s)) {
        const name = try unescape(a, s);
        if (!must_exist or try exists(m, name)) try out.append(a, name);
        return;
    }
    const start = out.items.len;
    try walk(m, a, "", s, out);
    if (out.items.len == start) {
        if (!must_exist) try out.append(a, s);
        return;
    }
    std.mem.sort([]const u8, out.items[start..], {}, text.lessThan);
}
fn unescape(a: Allocator, s: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    var out: text.List = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len and std.mem.indexOfScalar(u8, "*?[]~\\", s[i + 1]) != null) i += 1;
        try out.append(a, s[i]);
    }
    return out.items;
}

fn walk(m: *Make, a: Allocator, base: []const u8, rest: []const u8, out: *std.ArrayList([]const u8)) Error!void {
    try m.guard.check();
    const slash = std.mem.indexOfScalar(u8, rest, '/');
    const part = rest[0 .. slash orelse rest.len];
    var end = part.len;
    while (end < rest.len and rest[end] == '/') end += 1;
    const slashes = rest[part.len..end];
    const after = rest[end..];
    if (!hasMagic(part)) {
        const next = try std.mem.concat(a, u8, &.{ base, try unescape(a, part), slashes });
        if (after.len > 0) return walk(m, a, next, after, out);
        if (try exists(m, next)) try out.append(a, next);
        return;
    }
    var names: Names = .{ .a = a, .pattern = part };
    const dir = try m.path(if (base.len == 0) "." else base);
    defer m.gpa.free(dir);
    m.sys.listDir(dir, &names, Names.each) catch return;
    if (names.failed) return error.OutOfMemory;
    for (names.list.items) |n| {
        const next = try std.mem.concat(a, u8, &.{ base, n, slashes });
        if (after.len > 0) {
            try walk(m, a, next, after, out);
        } else if (slashes.len == 0 or try exists(m, next)) try out.append(a, next);
    }
}

fn tilde(m: *Make, a: Allocator, s: []const u8) Error![]const u8 {
    const n = std.mem.indexOfScalar(u8, s, '/') orelse s.len;
    var buf: [1024]u8 = undefined;
    var home: ?[]const u8 = null;
    if (n == 1) {
        const v = try vars.valueOf(m, "HOME");
        defer m.gpa.free(v);
        if (v.len > 0) home = try a.dupe(u8, v);
    }
    const h = home orelse m.sys.homeOf(s[1..n], &buf) orelse return s;
    return std.mem.concat(a, u8, &.{ h, s[n..] });
}

// ---- Searches ----

pub const Vpath = struct { pattern: text.Pattern, source: []const u8, dirs: []const []const u8 };

pub const Vpaths = struct {
    list: std.ArrayList(Vpath) = .empty,
    general: []const []const u8 = &.{},
    gpath: []const []const u8 = &.{},
};

pub fn splitDirs(a: Allocator, s: []const u8) Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, s, ": \t\n");
    while (it.next()) |d| {
        var n = d.len;
        while (n > 1 and d[n - 1] == '/') n -= 1;
        try list.append(a, try a.dupe(u8, d[0..n]));
    }
    return list.items;
}

/// The directive: no pattern clears all, no directories clear those of the pattern.
pub fn addVpath(m: *Make, pattern: ?[]const u8, dirs: []const u8) Error!void {
    const p = pattern orelse return m.vpaths.list.clearRetainingCapacity();
    const a = m.arena();
    const list = try splitDirs(a, dirs);
    if (list.len == 0) {
        var i: usize = 0;
        while (i < m.vpaths.list.items.len) {
            if (text.eql(m.vpaths.list.items[i].source, p)) _ = m.vpaths.list.orderedRemove(i) else i += 1;
        }
        return;
    }
    const own = try a.dupe(u8, p);
    try m.vpaths.list.append(m.gpa, .{ .pattern = try .parse(a, own), .source = own, .dirs = list });
}

/// Reads VPATH and GPATH, when the makefiles have been read.
pub fn finishVpaths(m: *Make) Error!void {
    const v = try vars.valueOf(m, "VPATH");
    defer m.gpa.free(v);
    m.vpaths.general = try splitDirs(m.arena(), v);
    const g = try vars.valueOf(m, "GPATH");
    defer m.gpa.free(g);
    m.vpaths.gpath = try splitDirs(m.arena(), g);
}

/// Where else a file is; in `a`.
pub fn search(m: *Make, a: Allocator, name: []const u8) Error!?[]const u8 {
    const hit = try ranked(m, a, name) orelse return null;
    return hit.path;
}
const Hit = struct {
    path: []const u8,
    /// Which `vpath` and which of its directories, in order.
    rank: [2]usize,
};
fn ranked(m: *Make, a: Allocator, name: []const u8) Error!?Hit {
    if (name.len == 0 or name[0] == '/') return null;
    var at: usize = 0;
    for (m.vpaths.list.items, 0..) |v, i| {
        if (v.pattern.match(name) == null) continue;
        if (try inDirs(m, a, v.dirs, name, &at)) |p| return .{ .path = p, .rank = .{ i, at } };
    }
    const p = try inDirs(m, a, m.vpaths.general, name, &at) orelse return null;
    return .{ .path = p, .rank = .{ m.vpaths.list.items.len, at } };
}
fn inDirs(m: *Make, a: Allocator, list: []const []const u8, name: []const u8, at: *usize) Error!?[]const u8 {
    for (list, 0..) |d, i| {
        at.* = i;
        const p = if (text.eql(d, "/")) try std.mem.concat(a, u8, &.{ d, name }) else try std.mem.concat(a, u8, &.{ d, "/", name });
        if (files.lookup(m, p)) |f| if (f.is_target or f.mtime == Time.old or f.mtime == Time.new) return p;
        if (try exists(m, p)) return p;
    }
    return null;
}
pub fn inGpath(m: *Make, dir: []const u8) bool {
    for (m.vpaths.gpath) |g| if (text.eql(g, dir)) return true;
    return false;
}

const library_dirs = [_][]const u8{ "/lib", "/usr/lib", "/usr/local/lib" };

/// The file that `-lname` means.
pub fn library(m: *Make, a: Allocator, name: []const u8) Error!?[]const u8 {
    const patterns = try vars.valueOf(m, ".LIBPATTERNS");
    defer m.gpa.free(patterns);
    var it: text.Words = .init(patterns);
    var best: ?Hit = null;
    while (it.next()) |w| {
        const p: text.Pattern = try .parse(a, w);
        if (!p.wild) {
            const g = try m.bad_patterns.getOrPut(m.gpa, w);
            if (!g.found_existing) {
                g.key_ptr.* = try m.arena().dupe(u8, w);
                m.warn(.{}, ".LIBPATTERNS element '{s}' is not a pattern", .{w});
            }
            continue;
        }
        const n = try std.mem.concat(a, u8, &.{ p.prefix, name[2..], p.suffix });
        if (try exists(m, n)) return n;
        const h = try ranked(m, a, n) orelse continue;
        if (best) |b| if (h.rank[0] > b.rank[0] or (h.rank[0] == b.rank[0] and h.rank[1] >= b.rank[1])) continue;
        best = h;
    }
    if (best) |b| return b.path;
    it = .init(patterns);
    while (it.next()) |w| {
        const p: text.Pattern = try .parse(a, w);
        if (!p.wild) continue;
        const n = try std.mem.concat(a, u8, &.{ p.prefix, name[2..], p.suffix });
        for (library_dirs) |d| {
            const f = try std.mem.concat(a, u8, &.{ d, "/", n });
            if (try exists(m, f)) return f;
        }
    }
    return null;
}

test matches {
    const t = std.testing;
    try t.expect(matches("*.c", "a.c"));
    try t.expect(!matches("*", ".a"));
    try t.expect(matches("a[!x-z]\\*", "ab*"));
    try t.expect(!matches("a[!x-z]", "ay"));
    try t.expect(matches("[[:digit:]_]*x*y", "1axby"));
    try t.expect(matches("[a", "[a"));
}
