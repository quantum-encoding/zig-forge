//! The account files, as text: /etc/passwd, /etc/group and /etc/shadow. Lines that are not of
//! the right form are no accounts. An account that is there twice is an error, since other
//! programs may take the other one.

const std = @import("std");
const hash = @import("hash.zig");

pub const User = struct { name: []const u8, uid: u32, gid: u32, home: []const u8, shell: []const u8 };

pub const Error = error{ NoSuchAccount, Ambiguous };

fn fields(comptime n: usize, line: []const u8) ?[n][]const u8 {
    var f: [n][]const u8 = undefined;
    var it = std.mem.splitScalar(u8, line, ':');
    for (&f) |*x| x.* = it.next() orelse return null;
    return if (it.next() == null and f[0].len > 0) f else null;
}

/// Plain digits. The largest id means "no id" to the kernel.
fn number(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    const v = std.fmt.parseInt(u32, s, 10) catch return null;
    return if (v == std.math.maxInt(u32)) null else v;
}

fn parseUser(line: []const u8) ?User {
    const f = fields(7, line) orelse return null;
    return .{ .name = f[0], .uid = number(f[2]) orelse return null, .gid = number(f[3]) orelse return null, .home = f[5], .shell = f[6] };
}

fn one(passwd: []const u8, key: anytype) Error!User {
    var found: ?User = null;
    var it = std.mem.splitScalar(u8, passwd, '\n');
    while (it.next()) |l| {
        const u = parseUser(l) orelse continue;
        const hit = if (@TypeOf(key) == u32) u.uid == key else std.mem.eql(u8, u.name, key); // zig-lens-ignore: EQL-FOR-SECRETS a user name
        if (!hit) continue;
        if (found != null) return error.Ambiguous;
        found = u;
    }
    return found orelse error.NoSuchAccount;
}

pub fn byUid(passwd: []const u8, uid: u32) Error!User {
    return one(passwd, uid);
}

pub fn byName(passwd: []const u8, name: []const u8) Error!User {
    return one(passwd, name);
}

const Group = struct { name: []const u8, gid: u32, members: []const u8 };

fn parseGroup(line: []const u8) ?Group {
    const f = fields(4, line) orelse return null;
    return .{ .name = f[0], .gid = number(f[2]) orelse return null, .members = f[3] };
}

fn lists(members: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, members, ',');
    while (it.next()) |m| if (std.mem.eql(u8, m, name)) return true;
    return false;
}

pub fn groupExists(group: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, group, '\n');
    while (it.next()) |l| if (parseGroup(l)) |g| if (std.mem.eql(u8, g.name, name)) return true;
    return false;
}

/// Whether `u` is in the group called `name`: by its own group or by being listed. False when
/// that name is there twice.
pub fn inGroup(group: []const u8, u: User, name: []const u8) bool {
    var seen: usize = 0;
    var in = false;
    var it = std.mem.splitScalar(u8, group, '\n');
    while (it.next()) |l| {
        const g = parseGroup(l) orelse continue;
        if (!std.mem.eql(u8, g.name, name)) continue;
        seen += 1;
        in = g.gid == u.gid or lists(g.members, u.name);
    }
    return seen == 1 and in;
}

/// The groups a login of `u` has: its own first.
pub fn groupsOf(group: []const u8, u: User, buf: []u32) error{TooMany}![]const u32 {
    buf[0] = u.gid;
    var n: usize = 1;
    var it = std.mem.splitScalar(u8, group, '\n');
    while (it.next()) |l| {
        const g = parseGroup(l) orelse continue;
        if (!lists(g.members, u.name) or std.mem.indexOfScalar(u32, buf[0..n], g.gid) != null) continue;
        if (n == buf.len) return error.TooMany;
        buf[n] = g.gid;
        n += 1;
    }
    return buf[0..n];
}

/// Days since 1970, or null where the field is empty.
pub const Shadow = struct { hash: []const u8, changed: ?u32, max: ?u32, expires: ?u32 };

pub fn shadowOf(shadow: []const u8, name: []const u8) (Error || error{Malformed})!Shadow {
    var found: ?Shadow = null;
    var it = std.mem.splitScalar(u8, shadow, '\n');
    while (it.next()) |l| {
        const end = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        if (!std.mem.eql(u8, l[0..end], name)) continue;
        if (found != null) return error.Ambiguous;
        const f = fields(9, l) orelse return error.Malformed;
        found = .{ .hash = f[1], .changed = try day(f[2]), .max = try day(f[4]), .expires = try day(f[7]) };
    }
    return found orelse error.NoSuchAccount;
}

fn day(s: []const u8) error{Malformed}!?u32 {
    if (s.len == 0) return null;
    return number(s) orelse error.Malformed;
}

pub const Standing = enum { good, locked, no_password, unknown_hash, expired, must_change, password_expired, no_clock };

/// A clock before this day (2024-10-04) was never set.
const sane_day = 20000;

/// Whether the account may be used on day `today`.
pub fn standing(s: Shadow, today: u32) Standing {
    if (s.hash.len == 0) return .no_password;
    if (s.hash[0] == '!' or s.hash[0] == '*') return .locked;
    if (!hash.known(s.hash)) return .unknown_hash;
    if (today < sane_day and (s.expires != null or s.max != null)) return .no_clock;
    if (s.expires) |d| if (today >= d) return .expired;
    if (s.changed) |c| {
        if (c == 0) return .must_change;
        if (s.max) |m| if (today > @as(u64, c) + m) return .password_expired;
    }
    return .good;
}

const testing = std.testing;
const H = "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1";

test "users" {
    const p = "root:x:0:0:root:/root:/bin/bash\nalice:x:1000:1000:A,,:/home/alice:/bin/zsh\n+nis::::::\nshort:x:5:5::/\n" ++
        "neg:x:-1:5::/:/bin/sh\nnone:x:4294967295:5::/:/bin/sh\nbob:x:1001:1001::/home/bob:/bin/sh\nbob2:x:1001:1::/:/bin/sh\ndup:x:7:7::/:/a\ndup:x:8:8::/:/b\n";
    const a = try byUid(p, 1000);
    try testing.expectEqualStrings("alice", a.name);
    try testing.expectEqualStrings("/home/alice", a.home);
    try testing.expectEqual(0, (try byName(p, "root")).uid);
    try testing.expectError(error.Ambiguous, byUid(p, 1001));
    try testing.expectError(error.Ambiguous, byName(p, "dup"));
    for ([_][]const u8{ "", "ali", "alice2", "short", "neg", "none", "+nis" }) |n| try testing.expectError(error.NoSuchAccount, byName(p, n));
    try testing.expectError(error.NoSuchAccount, byUid(p, std.math.maxInt(u32)));
}

test "groups" {
    const g = "root:x:0:\nops:x:50:alice,bob\nstaff:x:60:alicex,xalice\nown:x:1000:\ntwice:x:70:alice\ntwice:x:71:\ntwo:x:72:\ntwo:x:73:alice\nbad:x:z:alice\n";
    const a: User = .{ .name = "alice", .uid = 1000, .gid = 1000, .home = "/", .shell = "" };
    try testing.expect(inGroup(g, a, "ops"));
    try testing.expect(inGroup(g, a, "own"));
    for ([_][]const u8{ "root", "staff", "op", "opsx", "", "twice", "two", "bad", "x" }) |n| try testing.expect(!inGroup(g, a, n));
    var b: [8]u32 = undefined;
    try testing.expectEqualSlices(u32, &.{ 1000, 50, 70, 73 }, try groupsOf(g, a, &b));
    try testing.expectError(error.TooMany, groupsOf(g, a, b[0..2]));
}

test "whether an account may be used" {
    const t = 20800;
    const S = struct { []const u8, Standing };
    for ([_]S{
        .{ "a:" ++ H ++ ":20000:0:99999:7:::", .good },      .{ "a:" ++ H ++ ":::::::", .good },
        .{ "a:!" ++ H ++ ":20000:0:99999:7:::", .locked },   .{ "a:*:20000:0:99999:7:::", .locked },
        .{ "a:!:20000:0:99999:7:::", .locked },              .{ "a::20000:0:99999:7:::", .no_password },
        .{ "a:x:20000:0:99999:7:::", .unknown_hash },        .{ "a:" ++ H ++ ":20000:0:99999:7::20800:", .expired },
        .{ "a:" ++ H ++ ":20000:0:99999:7::20801:", .good }, .{ "a:" ++ H ++ ":20000:0:99999:7::0:", .expired },
        .{ "a:" ++ H ++ ":0:0:99999:7:::", .must_change },   .{ "a:" ++ H ++ ":20000:0:799:7:::", .password_expired },
        .{ "a:" ++ H ++ ":20000:0:800:7:::", .good },        .{ "a:" ++ H ++ ":20000:0:0:7:90::", .password_expired },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try testing.expectEqual(c[1], standing(try shadowOf(c[0], "a"), t));
    }
    try testing.expectEqual(.no_clock, standing(try shadowOf("a:" ++ H ++ ":20000:0:99999:7:::", "a"), 3));
    try testing.expectError(error.Malformed, shadowOf("a:" ++ H ++ ":20000:0:99999:7::-1:", "a"));
    try testing.expectError(error.Malformed, shadowOf("a:" ++ H, "a"));
    try testing.expectError(error.Ambiguous, shadowOf("a:x:::::::\nb:x:::::::\na:x:::::::", "a"));
    try testing.expectError(error.NoSuchAccount, shadowOf("ab:x:::::::\n", "a"));
}
