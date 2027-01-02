//! userdel: remove a user, and with -r what is theirs.

const std = @import("std");
const core = @import("core");
const c = @import("common");
const accounts = c.accounts;
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zuserdel [OPTION]... NAME
    \\Remove a user, their group if nobody else is in it, and their place in other groups.
    \\
    \\  -f, --force       even if the user has running processes, and with -r even a home
    \\                    directory that is not theirs
    \\  -r, --remove      remove the home directory and the mailbox as well
    \\      --whole       with -r: the user and the home directory, or neither
    \\  -R, --root DIR    change the root directory to DIR first
    \\  -P, --prefix DIR  work on the files in DIR/etc
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
    \\Files elsewhere stay, and belong to whoever gets the user's number next.
    \\
    \\Exit status: 0 all well, 1 the files cannot be changed, 2 usage, 6 no such user, 8 the
    \\user has running processes, 12 the home directory is still there, 13 something is
    \\mounted in it, 14 a rule of zsudo's or another (RUN_RULES in login.defs) names the user.
    \\With 1 to 8, 13 and 14 nothing has changed.
    \\
;

const Id = enum { force, remove, whole, root, prefix, help, version };
const Parser = core.opts.Parser(Id);

pub fn main(i: core.Init) u8 {
    return core.start(i, "zuserdel", help, run);
}

fn run(args: []const []const u8) u8 {
    var p: Parser = .init(args, &.{
        .{ .id = .force, .s = 'f', .l = "force" },
        .{ .id = .remove, .s = 'r', .l = "remove" },
        .{ .id = .whole, .l = "whole" },
        .{ .id = .root, .s = 'R', .l = "root", .arg = .required },
        .{ .id = .prefix, .s = 'P', .l = "prefix", .arg = .required },
        .{ .id = .help, .s = 'h', .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    p.usage_status = 2;
    var force = false;
    var remove = false;
    var whole = false;
    var root: ?[]const u8 = null;
    var prefix: ?[]const u8 = null;
    while (p.next()) |o| switch (o.id) {
        .force => force = true,
        .remove => remove = true,
        .whole => whole = true,
        .root => root = o.value,
        .prefix => prefix = o.value,
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len != 1) core.usageErr(2, "one name is needed", .{});
    const name = p.operands.items[0];

    var s = c.store.open(c.enter(root, prefix));
    const i = c.find(&s, .passwd, name) orelse core.die(6, "user '{s}' does not exist", .{name});
    const users = s.table(.passwd);
    const home = users.get(i, accounts.passwd.home);
    const uid = accounts.number(users.get(i, accounts.passwd.uid)) orelse core.die(1, "the entry for '{s}' has no number; please fix this first", .{name});
    const gid = accounts.number(users.get(i, accounts.passwd.gid));
    if (!force) if (c.inUse(&s, root != null, uid)) |pid| core.die(8, "user {s} is currently used by process {d}", .{ name, pid });

    c.noRules(&s, name);
    if (remove and accounts.isPath(home)) nothingMounted(s.path(trimmed(home)));

    users.remove(i);
    if (c.find(&s, .shadow, name)) |k| s.table(.shadow).remove(k);
    const m = accounts.group.members;
    s.table(.group).changeMemberAll(m, name, null) catch |e| c.broken(&s, .group, name, e);
    if (s.has(.gshadow)) for ([_]usize{ accounts.gshadow.admins, accounts.gshadow.members }) |f|
        s.table(.gshadow).changeMemberAll(f, name, null) catch |e| c.broken(&s, .gshadow, name, e);
    if (std.ascii.eqlIgnoreCase(accounts.setting(s.defs, "USERGROUPS_ENAB") orelse "yes", "yes")) if (c.find(&s, .group, name)) |g| {
        const t = s.table(.group);
        const id = accounts.number(t.get(g, accounts.group.gid));
        if (t.get(g, m).len > 0) {
            core.warn("group {s} not removed because it has other members.", .{name});
        } else if (id == null or gid == null or id.? != gid.?) {
            core.warn("group {s} not removed because it is not the primary group of user {s}.", .{ name, name });
        } else if (users.hasId(accounts.passwd.gid, id.?)) {
            core.warn("group {s} is the primary group of another user and is not removed.", .{name});
        } else {
            t.remove(g);
            if (c.find(&s, .gshadow, name)) |k| s.table(.gshadow).remove(k);
        }
    };
    const together = remove and whole and accounts.isPath(home) and if (sys.lstat(s.path(home))) |_| true else |e| e != error.ENOENT;
    if (together) {
        c.store.countSteps();
        if (removable(&s, home, uid, force) != .yes) core.exit(12);
        _ = (c.store.staged.begin(&s, .remove, name, trimmed(home)) catch |e| core.dieErr(1, e, "cannot remove {f}", .{core.qa(s.path(home))})) orelse core.exit(12);
    }
    // The user goes first, and then what belonged to the entry.
    c.store.commit(&s, &.{ .passwd, .shadow, .group, .gshadow });
    if (!remove) core.exit(0);
    var ok = true;
    if (together) c.store.staged.take(&s, trimmed(home)) catch |e| {
        core.fail(e, "cannot remove {f}; the next change of an account will try again", .{core.qa(s.path(home))});
        ok = false;
    } else ok = removeHome(&s, home, uid, force);
    if (c.mailbox(&s, name)) |box| removeMailbox(box, uid, force) catch |e| {
        core.fail(e, "cannot remove {f}", .{core.qa(box)});
        ok = false;
    };
    core.exit(if (ok) 0 else 12);
}

fn removeMailbox(box: []const u8, uid: u32, force: bool) sys.Error!void {
    const st = sys.lstat(box) catch |e| return if (e == error.ENOENT) {} else e;
    if (st.uid != uid and !force) return core.warn("{f} not owned by the user, not removing", .{core.qf(box)});
    return sys.unlinkAt(sys.cwd, box);
}

fn removeHome(s: *c.Store, home: []const u8, uid: u32, force: bool) bool {
    switch (removable(s, home, uid, force)) {
        .yes => {},
        .nothing => return true,
        .no => return false,
    }
    var r: core.remove.Remover = .{ .o = .{ .recursive = true, .one_file_system = true } };
    r.remove(s.path(trimmed(home)));
    return r.ok;
}

/// Whether the home directory may go. It says why not.
fn removable(s: *c.Store, home: []const u8, uid: u32, force: bool) enum { yes, no, nothing } {
    if (!accounts.isPath(home)) return .nothing;
    const plain = trimmed(home);
    const path = s.path(plain);
    if (plain.len == 0) {
        core.warn("the home directory is /, not removing", .{});
        return .no;
    }
    // Somebody else's home may be the same, or lie in this one.
    for (s.table(.passwd).lines.items) |l| {
        if (!accounts.isEntry(l)) continue;
        const other = trimmed(accounts.field(l, accounts.passwd.home));
        if (std.mem.eql(u8, other, plain) or std.mem.startsWith(u8, other, plain) and other[plain.len] == '/') {
            core.warn("not removing directory {f} (would remove home of user {s})", .{ core.qf(path), accounts.field(l, 0) });
            return .no;
        }
    }
    const st = sys.lstat(path) catch |e| {
        if (e == error.ENOENT) {
            core.warn("home directory {f} not found", .{core.qf(path)});
            return .nothing;
        }
        core.fail(e, "{f}", .{core.qf(path)});
        return .no;
    };
    if (!st.isDir()) {
        core.warn("{f} is not a directory, not removing", .{core.qf(path)});
        return .no;
    }
    if (st.uid != uid and !force) {
        core.warn("{f} not owned by the user, not removing", .{core.qf(path)});
        return .no;
    }
    if (core.fs.isMounted(st)) {
        core.warn("{f} is a mount point, not removing", .{core.qf(path)});
        return .no;
    }
    return .yes;
}

/// Leave if another file system, or another part of this one, is mounted somewhere below `home`: removing would stop there,
/// with the user gone. It says where.
fn nothingMounted(home: []const u8) void {
    const st = sys.stat(home) catch return;
    const all = core.fs.mounts() catch |e| core.dieErr(13, e, "cannot see what is mounted in {f}", .{core.qa(home)});
    for (all) |m| {
        // By what the folders are, as links can lead to a home.
        var at: []const u8 = m.on;
        while (std.mem.lastIndexOfScalar(u8, at, '/')) |cut| {
            at = at[0..cut];
            const x = sys.stat(if (at.len == 0) "/" else at) catch continue;
            if (x.same(st)) core.die(13, "{f} is mounted in the home directory; unmount it first", .{core.qf(m.on)});
        }
    }
}

/// Without slashes at the end or twice in a row.
fn trimmed(path: []const u8) []const u8 {
    var r: std.ArrayListUnmanaged(u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |x| if (!std.mem.eql(u8, x, ".")) {
        r.append(core.arena, '/') catch core.oom();
        r.appendSlice(core.arena, x) catch core.oom();
    };
    return r.items;
}
