//! zid - print user and group ids, as GNU id does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const users = core.users;
const out = core.out;

pub const std_options = core.std_options;

const help =
    \\Usage: zid [OPTION]... [USER]...
    \\Print user and group information for each specified USER,
    \\or (when USER omitted) for the current process.
    \\
    \\  -a             ignore, for compatibility with other versions
    \\  -Z, --context  print only the security context of the process (unsupported)
    \\  -g, --group    print only the effective group ID
    \\  -G, --groups   print all group IDs
    \\  -n, --name     print a name instead of a number, for -u, -g, -G
    \\  -r, --real     print the real ID instead of the effective ID, with -u, -g, -G
    \\  -u, --user     print only the effective user ID
    \\  -z, --zero     delimit entries with NUL characters, not whitespace
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zid", help, run);
}

const O = enum { ignore, context, group, groups, name, real, user, zero, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .ignore, .s = 'a' },
    .{ .id = .context, .s = 'Z', .l = "context" },
    .{ .id = .group, .s = 'g', .l = "group" },
    .{ .id = .groups, .s = 'G', .l = "groups" },
    .{ .id = .name, .s = 'n', .l = "name" },
    .{ .id = .real, .s = 'r', .l = "real" },
    .{ .id = .user, .s = 'u', .l = "user" },
    .{ .id = .zero, .s = 'z', .l = "zero" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Ids = struct { ruid: u32, euid: u32, rgid: u32, egid: u32, user: ?users.User = null };

var by_name = false;
var ok = true;

fn run(args: []const []const u8) u8 {
    var only_user = false;
    var only_group = false;
    var only_groups = false;
    var real = false;
    var zero = false;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .ignore => {},
        .context => core.die(1, "--context (-Z) works only on an SELinux-enabled kernel", .{}),
        .group => only_group = true,
        .groups => only_groups = true,
        .name => by_name = true,
        .real => real = true,
        .user => only_user = true,
        .zero => zero = true,
        .help => core.help(),
        .version => core.version(),
    };
    const kinds = @as(u8, @intFromBool(only_user)) + @intFromBool(only_group) + @intFromBool(only_groups);
    if (kinds > 1) core.die(1, "cannot print \"only\" of more than one choice", .{});
    if (kinds == 0) {
        if (real or by_name) core.die(1, "printing only names or real IDs requires -u, -g, or -G", .{});
        if (zero) core.die(1, "option --zero not permitted in default format", .{});
    }
    const end: u8 = if (zero) 0 else '\n';
    const names = p.operands.items;
    if (names.len == 0) {
        show(.{ .ruid = sys.getuid(), .euid = sys.geteuid(), .rgid = sys.getgid(), .egid = sys.getegid() }, only_user, only_group, only_groups, real, zero);
        out.byte(end);
    }
    for (names) |n| {
        const x = find(n) orelse {
            core.warn("{f}: no such user", .{core.q(n)});
            ok = false;
            continue;
        };
        show(.{ .ruid = x.uid, .euid = x.uid, .rgid = x.gid, .egid = x.gid, .user = x }, only_user, only_group, only_groups, real, zero);
        out.byte(end);
        // A second NUL separates the group lists of several users.
        if (zero and only_groups and names.len > 1) out.byte(0);
    }
    return if (ok) 0 else 1;
}

fn find(n: []const u8) ?users.User {
    if (n.len == 0) return null;
    if (n[0] != '+') if (users.byName(n)) |x| return x;
    return users.byUid(users.uidOf(n) orelse return null);
}

fn show(i: Ids, u: bool, g: bool, gs: bool, real: bool, zero: bool) void {
    if (u) return putUser(if (real) i.ruid else i.euid);
    if (g) return putGroup(if (real) i.rgid else i.egid);
    if (gs) {
        const sep: u8 = if (zero) 0 else ' ';
        putGroup(i.rgid);
        if (i.egid != i.rgid) {
            out.byte(sep);
            putGroup(i.egid);
        }
        for (groupList(i)) |x| if (x != i.rgid and x != i.egid) {
            out.byte(sep);
            putGroup(x);
        };
        return;
    }
    put("uid=", i.ruid, userName(i.ruid));
    put(" gid=", i.rgid, groupName(i.rgid));
    if (i.euid != i.ruid) put(" euid=", i.euid, userName(i.euid));
    if (i.egid != i.rgid) put(" egid=", i.egid, groupName(i.egid));
    for (groupList(i), 0..) |x, k| put(if (k == 0) " groups=" else ",", x, groupName(x));
}

/// Group ids with the primary group first and no repeat of it.
fn groupList(i: Ids) []const u32 {
    if (i.user) |x| return users.groupsOf(x.name, x.gid);
    const b = core.alloc(u32, 65537);
    b[0] = i.egid;
    const got = sys.getgroups(b[1..]) catch |e| {
        core.fail(e, "failed to get groups for the current process", .{});
        ok = false;
        return b[0..1];
    };
    var n: usize = 1;
    for (got) |x| if (x != i.egid) {
        b[n] = x;
        n += 1;
    };
    return b[0..n];
}

fn put(label: []const u8, id: u32, name: ?[]const u8) void {
    out.print("{s}{d}", .{ label, id });
    if (name) |n| out.print("({s})", .{n});
}

fn userName(id: u32) ?[]const u8 {
    return if (users.byUid(id)) |x| x.name else null;
}

fn groupName(id: u32) ?[]const u8 {
    return if (users.groupByGid(id)) |x| x.name else null;
}

fn putUser(id: u32) void {
    if (by_name) {
        if (userName(id)) |n| return out.write(n);
        core.warn("cannot find name for user ID {d}", .{id});
        ok = false;
    }
    out.print("{d}", .{id});
}

fn putGroup(id: u32) void {
    if (by_name) {
        if (groupName(id)) |n| return out.write(n);
        core.warn("cannot find name for group ID {d}", .{id});
        ok = false;
    }
    out.print("{d}", .{id});
}
