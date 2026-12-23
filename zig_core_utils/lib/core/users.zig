//! Users and groups. On Linux these come from /etc/passwd and /etc/group alone:
//! network directories and other name-service modules are not consulted. On macOS
//! the system's own lookup is used.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const input = @import("input.zig");

pub const User = struct { name: []const u8, uid: u32, gid: u32, gecos: []const u8, home: []const u8, shell: []const u8 };
pub const Group = struct { name: []const u8, gid: u32, members: []const u8 };

const C = struct {
    extern "c" fn getgrgid(gid: u32) ?*Grp;
    extern "c" fn getgrnam(name: [*:0]const u8) ?*Grp;
    extern "c" fn getgrouplist(name: [*:0]const u8, base: c_int, groups: [*]c_int, n: *c_int) c_int;
    const Grp = extern struct { name: [*:0]const u8, passwd: ?[*:0]const u8, gid: u32, mem: [*:null]?[*:0]const u8 };
};

var passwd_file: ?[]const u8 = null;
var group_file: ?[]const u8 = null;

fn load(cache: *?[]const u8, path: []const u8) []const u8 {
    if (cache.* == null) cache.* = input.readFile(path) catch "";
    return cache.*.?;
}

/// Read the files again at the next question, as after a change of root directory.
pub fn forget() void {
    passwd_file = null;
    group_file = null;
}

fn passwd() []const u8 {
    return load(&passwd_file, "/etc/passwd");
}
fn group() []const u8 {
    return load(&group_file, "/etc/group");
}

/// Plain decimal digits that fit an id; no sign and no spaces.
pub fn number(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    const v = std.fmt.parseInt(u32, s, 10) catch return null;
    return if (v == sys.keep) null else v;
}

pub fn parsePasswd(line: []const u8) ?User {
    var it = std.mem.splitScalar(u8, line, ':');
    const n = it.next() orelse return null;
    if (n.len == 0 or n[0] == '#' or n[0] == '+' or n[0] == '-') return null;
    _ = it.next() orelse return null;
    return .{
        .name = n,
        .uid = number(it.next() orelse return null) orelse return null,
        .gid = number(it.next() orelse return null) orelse return null,
        .gecos = it.next() orelse "",
        .home = it.next() orelse "",
        .shell = it.next() orelse "",
    };
}

pub fn parseGroup(line: []const u8) ?Group {
    var it = std.mem.splitScalar(u8, line, ':');
    const n = it.next() orelse return null;
    if (n.len == 0 or n[0] == '#' or n[0] == '+' or n[0] == '-') return null;
    _ = it.next() orelse return null;
    return .{
        .name = n,
        .gid = number(it.next() orelse return null) orelse return null,
        .members = it.next() orelse "",
    };
}

fn fromC(p: *std.c.passwd) User {
    const s = struct {
        fn f(x: ?[*:0]const u8) []const u8 {
            return if (x) |y| core.dupe(std.mem.span(y)) else "";
        }
    }.f;
    return .{ .name = s(p.name), .uid = p.uid, .gid = p.gid, .gecos = s(p.gecos), .home = s(p.dir), .shell = s(p.shell) };
}

pub fn byUid(uid: u32) ?User {
    if (!sys.is_linux) return fromC(std.c.getpwuid(uid) orelse return null);
    var it = std.mem.splitScalar(u8, passwd(), '\n');
    while (it.next()) |l| if (parsePasswd(l)) |x| if (x.uid == uid) return x;
    return null;
}

pub fn byName(name: []const u8) ?User {
    if (!sys.is_linux) return fromC(std.c.getpwnam(core.dupeZ(name)) orelse return null);
    var it = std.mem.splitScalar(u8, passwd(), '\n');
    while (it.next()) |l| if (parsePasswd(l)) |x| if (std.mem.eql(u8, x.name, name)) return x;
    return null;
}

pub fn groupByGid(gid: u32) ?Group {
    if (!sys.is_linux) {
        const g = C.getgrgid(gid) orelse return null;
        return .{ .name = core.dupe(std.mem.span(g.name)), .gid = g.gid, .members = "" };
    }
    var it = std.mem.splitScalar(u8, group(), '\n');
    while (it.next()) |l| if (parseGroup(l)) |x| if (x.gid == gid) return x;
    return null;
}

pub fn groupByName(name: []const u8) ?Group {
    if (!sys.is_linux) {
        const g = C.getgrnam(core.dupeZ(name)) orelse return null;
        return .{ .name = core.dupe(name), .gid = g.gid, .members = "" };
    }
    var it = std.mem.splitScalar(u8, group(), '\n');
    while (it.next()) |l| if (parseGroup(l)) |x| if (std.mem.eql(u8, x.name, name)) return x;
    return null;
}

/// The groups a login of `name` would have: `gid` first, then file order.
pub fn groupsOf(name: []const u8, gid: u32) []const u32 {
    var r: std.ArrayListUnmanaged(u32) = .empty;
    if (!sys.is_linux) {
        var n: c_int = 256;
        var g: [256]c_int = undefined;
        _ = C.getgrouplist(core.dupeZ(name), @bitCast(gid), &g, &n);
        for (g[0..@intCast(@max(0, @min(n, 256)))]) |x| r.append(core.arena, @bitCast(x)) catch core.oom();
        return r.items;
    }
    r.append(core.arena, gid) catch core.oom();
    var it = std.mem.splitScalar(u8, group(), '\n');
    while (it.next()) |l| {
        const x = parseGroup(l) orelse continue;
        if (std.mem.indexOfScalar(u32, r.items, x.gid) != null) continue;
        var m = std.mem.splitScalar(u8, x.members, ',');
        while (m.next()) |k| if (std.mem.eql(u8, k, name)) {
            r.append(core.arena, x.gid) catch core.oom();
            break;
        };
    }
    return r.items;
}

/// Names for many ids, each looked up once: for listings.
pub const Names = struct {
    users: std.AutoHashMapUnmanaged(u32, ?[]const u8) = .empty,
    groups: std.AutoHashMapUnmanaged(u32, ?[]const u8) = .empty,

    pub fn user(n: *Names, uid: u32) ?[]const u8 {
        const e = n.users.getOrPut(core.arena, uid) catch core.oom();
        if (!e.found_existing) e.value_ptr.* = if (byUid(uid)) |x| x.name else null;
        return e.value_ptr.*;
    }
    pub fn groupName(n: *Names, gid: u32) ?[]const u8 {
        const e = n.groups.getOrPut(core.arena, gid) catch core.oom();
        if (!e.found_existing) e.value_ptr.* = if (groupByGid(gid)) |x| x.name else null;
        return e.value_ptr.*;
    }
};

pub const Spec = struct { uid: ?u32 = null, gid: ?u32 = null };
pub const SpecError = error{ InvalidUser, InvalidGroup, InvalidSpec };

/// A name, or a number when no such name exists. "+5" is always a number.
pub fn uidOf(s: []const u8) ?u32 {
    if (s.len > 0 and s[0] == '+') return number(s[1..]);
    if (byName(s)) |x| return x.uid;
    return number(s);
}
pub fn gidOf(s: []const u8) ?u32 {
    if (s.len > 0 and s[0] == '+') return number(s[1..]);
    if (groupByName(s)) |x| return x.gid;
    return number(s);
}

/// chown's "user", "user:group", "user:" (the user's own group) and ":group".
pub fn parseSpec(s: []const u8) SpecError!Spec {
    const k = std.mem.indexOfScalar(u8, s, ':');
    const us = s[0 .. k orelse s.len];
    var r: Spec = .{};
    if (us.len > 0) r.uid = uidOf(us) orelse return error.InvalidUser;
    if (k) |i| {
        const g = s[i + 1 ..];
        if (g.len > 0) {
            r.gid = gidOf(g) orelse return error.InvalidGroup;
        } else if (us.len > 0) {
            // "5:" has no login group to take when 5 is only a number.
            r.gid = (byName(us) orelse return error.InvalidSpec).gid;
        }
    }
    return r;
}

test "passwd and group lines" {
    const x = parsePasswd("daemon:x:1:2:Some Name,,:/usr/sbin:/bin/no").?;
    try std.testing.expectEqualStrings("daemon", x.name);
    try std.testing.expectEqual(1, x.uid);
    try std.testing.expectEqual(2, x.gid);
    try std.testing.expectEqualStrings("/usr/sbin", x.home);
    try std.testing.expect(parsePasswd("") == null);
    try std.testing.expect(parsePasswd("#c:x:1:2:::") == null);
    try std.testing.expect(parsePasswd("a:x:-1:2:::") == null);
    // A line cut short or with an id out of range names nobody, never uid 0.
    try std.testing.expect(parsePasswd("a:x::2:::") == null);
    try std.testing.expect(parsePasswd("a:x:99999999999:2:::") == null);
    try std.testing.expect(parsePasswd("a:x") == null);
    try std.testing.expectEqualStrings("a,b", parseGroup("g:x:7:a,b").?.members);
}
