//! zchroot - run a command with another root directory, as GNU chroot does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const users = core.users;

pub const std_options = core.std_options;

const help =
    \\Usage: zchroot [OPTION]... NEWROOT [COMMAND [ARG]...]
    \\Run COMMAND with root directory set to NEWROOT.
    \\
    \\      --groups=G_LIST        specify supplementary groups as g1,g2,..,gN
    \\      --userspec=USER:GROUP  specify user and group (ID or name) to use
    \\      --skip-chdir           do not change working directory to '/'
    \\      --help                 display this help and exit
    \\      --version              output version information and exit
    \\
    \\If no command is given, run '"$SHELL" -i' (default: '/bin/sh -i').
    \\
    \\Exit status:
    \\  125  if the chroot command itself fails
    \\  126  if COMMAND is found but cannot be invoked
    \\  127  if COMMAND cannot be found
    \\  -    the exit status of COMMAND otherwise
    \\
;

const failed = 125;

pub fn main(i: core.Init) u8 {
    core.write_error_status = failed;
    return core.start(i, "zchroot", help, run);
}

/// Who the command is to run as.
const Who = struct {
    uid: ?u32 = null,
    gid: ?u32 = null,
    groups: ?[]const u32 = null,

    /// Fill in from the user and group files of the present root. Names that mean
    /// nothing there leave what is known, unless `last`, when they are fatal.
    fn look(w: *Who, spec: ?[]const u8, list: ?[]const u8, last: bool) void {
        if (spec) |s| {
            var dotted = false;
            if (core.fs.Owner.parse(s, &dotted)) |o| {
                if (dotted and last) core.warn("warning: '.' should be ':'", .{});
                if (o.uid) |x| w.uid = x;
                if (o.gid) |x| w.gid = x;
            } else |e| if (last) core.die(failed, "{s}", .{switch (e) {
                error.InvalidUser => "invalid user",
                error.InvalidGroup => "invalid group",
                error.InvalidSpec => "invalid spec",
            }});
        }
        var name: ?[]const u8 = null;
        if (w.uid) |u| if (list == null or w.gid == null) {
            if (users.byUid(u)) |x| {
                name = x.name;
                if (w.gid == null) w.gid = x.gid;
            } else if (w.gid == null and last) core.die(failed, "no group specified for unknown uid: {d}", .{u});
        };
        if (list) |l| {
            if (l.len == 0) {
                w.groups = &.{};
            } else if (named(l, last and w.groups == null)) |g| {
                w.groups = g;
            } else if (last and w.groups == null) core.exit(failed);
        } else if (name) |n| if (w.gid) |g| {
            w.groups = users.groupsOf(n, g);
        };
    }

    fn named(list: []const u8, loud: bool) ?[]const u32 {
        var r: std.ArrayListUnmanaged(u32) = .empty;
        var good = true;
        var it = std.mem.tokenizeScalar(u8, list, ',');
        while (it.next()) |s| {
            const g = users.gidOf(std.mem.trimStart(u8, s, " \t")) orelse {
                good = false;
                if (!loud) return null;
                core.warn("invalid group {f}", .{core.q(s)});
                continue;
            };
            r.append(core.arena, g) catch core.oom();
        }
        if (good and r.items.len == 0) {
            if (loud) core.warn("invalid group list {f}", .{core.q(list)});
            return null;
        }
        return if (good) r.items else null;
    }
};

fn run(args: []const []const u8) u8 {
    const O = enum { groups, userspec, skip, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .groups, .l = "groups", .arg = .required },
        .{ .id = .userspec, .l = "userspec", .arg = .required },
        .{ .id = .skip, .l = "skip-chdir" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    p.posix = true;
    p.usage_status = failed;
    var list: ?[]const u8 = null;
    var spec: ?[]const u8 = null;
    var skip = false;
    while (p.next()) |x| switch (x.id) {
        .groups => list = x.value,
        // A colon at the end asks for nothing more.
        .userspec => spec = if (std.mem.endsWith(u8, x.value.?, ":")) x.value.?[0 .. x.value.?.len - 1] else x.value,
        .skip => skip = true,
        .help => core.help(),
        .version => core.version(),
    };
    const a = p.operands.items;
    if (a.len == 0) core.usageErr(failed, "missing operand", .{});
    const root = a[0];
    const same = if (core.fs.canonical(root, .all, false)) |c| std.mem.eql(u8, c, "/") else |_| false;
    if (skip and !same)
        core.usageErr(failed, "option --skip-chdir only permitted if NEWROOT is old {f}", .{core.qa("/")});

    var who: Who = .{};
    if (!same) who.look(spec, list, false);
    sys.chroot(root) catch |e| core.dieErr(failed, e, "cannot change root directory to {f}", .{core.qa(root)});
    // Until this a name like "../.." still leads out.
    if (!skip) sys.chdir("/") catch |e| core.dieErr(failed, e, "cannot chdir to root directory", .{});
    // The new root's own names come first; ids found outside serve where it has none.
    users.forget();
    who.look(spec, list, true);

    if (who.uid != null or list != null) sys.setgroups(who.groups orelse &.{}) catch |e|
        core.dieErr(failed, e, "failed to set supplemental groups", .{});
    if (who.gid) |g| sys.setgid(g) catch |e| core.dieErr(failed, e, "failed to set group-ID", .{});
    if (who.uid) |u| sys.setuid(u) catch |e| core.dieErr(failed, e, "failed to set user-ID", .{});

    const command: []const []const u8 = if (a.len > 1) a[1..] else blk: {
        const shell = core.getenv("SHELL") orelse "/bin/sh";
        const c = core.alloc([]const u8, 2);
        c[0] = shell;
        c[1] = "-i";
        break :blk c;
    };
    const e = core.proc.exec(command, core.environ);
    core.fail(e, "failed to run command {f}", .{core.q(command[0])});
    return core.proc.execStatus(e);
}
