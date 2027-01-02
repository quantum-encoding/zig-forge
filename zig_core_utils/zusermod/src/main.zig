//! usermod: change a user.

const std = @import("std");
const core = @import("core");
const c = @import("common");
const accounts = c.accounts;
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zusermod [OPTION]... NAME
    \\Change a user.
    \\
    \\  -a, --append            with -G, stay in the groups that are not in LIST
    \\  -c, --comment TEXT      full name or other text about the user
    \\  -d, --home DIR          the home directory
    \\  -e, --expiredate DATE   YYYY-MM-DD; after it nobody can log in as the user; "" never
    \\  -f, --inactive DAYS     how long after its end a password can still be changed
    \\  -g, --gid GROUP         the user's own group, by name or number
    \\  -G, --groups LIST       the other groups, with commas between, and no more
    \\  -l, --login NEW         the name
    \\  -L, --lock              lock the password; keys for ssh still work, unlike with -e 1
    \\  -m, --move-home         with -d, move what is in the old one
    \\  -o, --non-unique        with -u, allow a number that is in use
    \\  -p, --password HASH     the password, encrypted. Others can see it in the list of
    \\                          processes; see passwd
    \\  -r, --remove            with -G, leave the groups in LIST instead
    \\  -s, --shell FILE        the login shell
    \\  -u, --uid NUMBER        the user's number; files in the home directory follow
    \\  -U, --unlock            unlock the password
    \\  -R, --root DIR          change the root directory to DIR first
    \\  -P, --prefix DIR        work on the files in DIR/etc
    \\      --help              display this help and exit
    \\      --version           output version information and exit
    \\
    \\Exit status: 0 all well, 1 the files cannot be changed, 2 usage, 3 a bad value, 4 the
    \\number is in use, 6 no such user or group, 8 the user has running processes, 9 the
    \\name is in use, 12 the home directory was not moved or changed.
    \\
;

const Id = enum { append, comment, home, expire, inactive, gid, groups, login, lock, move, non_unique, password, remove, shell, uid, unlock, root, prefix, help, version };
const Parser = core.opts.Parser(Id);

pub fn main(i: core.Init) u8 {
    return core.start(i, "zusermod", help, run);
}

fn run(args: []const []const u8) u8 {
    var p: Parser = .init(args, &.{
        .{ .id = .append, .s = 'a', .l = "append" },
        .{ .id = .comment, .s = 'c', .l = "comment", .arg = .required },
        .{ .id = .home, .s = 'd', .l = "home", .arg = .required },
        .{ .id = .expire, .s = 'e', .l = "expiredate", .arg = .required },
        .{ .id = .inactive, .s = 'f', .l = "inactive", .arg = .required },
        .{ .id = .gid, .s = 'g', .l = "gid", .arg = .required },
        .{ .id = .groups, .s = 'G', .l = "groups", .arg = .required },
        .{ .id = .login, .s = 'l', .l = "login", .arg = .required },
        .{ .id = .lock, .s = 'L', .l = "lock" },
        .{ .id = .move, .s = 'm', .l = "move-home" },
        .{ .id = .non_unique, .s = 'o', .l = "non-unique" },
        .{ .id = .password, .s = 'p', .l = "password", .arg = .required },
        .{ .id = .remove, .s = 'r', .l = "remove" },
        .{ .id = .shell, .s = 's', .l = "shell", .arg = .required },
        .{ .id = .uid, .s = 'u', .l = "uid", .arg = .required },
        .{ .id = .unlock, .s = 'U', .l = "unlock" },
        .{ .id = .root, .s = 'R', .l = "root", .arg = .required },
        .{ .id = .prefix, .s = 'P', .l = "prefix", .arg = .required },
        .{ .id = .help, .s = 'h', .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    p.usage_status = 2;
    var append = false;
    var leave = false;
    var comment: ?[]const u8 = null;
    var home: ?[]const u8 = null;
    var expire: ?[]const u8 = null;
    var inactive: ?[]const u8 = null;
    var own_group: ?[]const u8 = null;
    var groups: ?[]const u8 = null;
    var login: ?[]const u8 = null;
    var lock = false;
    var unlock = false;
    var move = false;
    var non_unique = false;
    var password: ?[]const u8 = null;
    var shell: ?[]const u8 = null;
    var number: ?u32 = null;
    var root: ?[]const u8 = null;
    var prefix: ?[]const u8 = null;
    while (p.next()) |o| switch (o.id) {
        .append => append = true,
        .remove => leave = true,
        .comment => comment = c.textOrDie(o.value.?, "field"),
        .home => home = c.homeOrDie(o.value.?),
        .expire => expire = c.expiryOrDie(o.value.?),
        .inactive => inactive = c.inactiveOrDie(o.value.?),
        .gid => own_group = o.value,
        .groups => groups = o.value,
        .login => login = o.value,
        .lock => lock = true,
        .unlock => unlock = true,
        .move => move = true,
        .non_unique => non_unique = true,
        .password => password = c.textOrDie(o.value.?, "field"),
        .shell => shell = c.shellOrDie(o.value.?),
        .uid => number = accounts.number(o.value.?) orelse core.die(3, "invalid user ID '{s}'", .{o.value.?}),
        .root => root = o.value,
        .prefix => prefix = o.value,
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len != 1) core.usageErr(2, "one name is needed", .{});
    if ((append or leave) and groups == null) core.usageErr(2, "options --append and --remove go only with --groups", .{});
    if (append and leave) core.usageErr(2, "options --append and --remove cannot be combined", .{});
    if (@as(u8, @intFromBool(lock)) + @intFromBool(unlock) + @intFromBool(password != null) > 1) core.usageErr(2, "the -L, -p, and -U flags are exclusive", .{});
    if (non_unique and number == null) core.usageErr(2, "-o flag is only allowed with the -u flag", .{});
    if (move and home == null) core.usageErr(2, "-m flag is only allowed with the -d flag", .{});
    const name = p.operands.items[0];

    var s = c.store.open(c.enter(root, prefix));
    const i = c.find(&s, .passwd, name) orelse core.die(6, "user '{s}' does not exist", .{name});
    const users = s.table(.passwd);
    const F = accounts.passwd;
    const old: c.Owner = .{
        .uid = accounts.number(users.get(i, F.uid)) orelse core.die(1, "the entry for '{s}' has no number; please fix this first", .{name}),
        .gid = accounts.number(users.get(i, F.gid)) orelse core.die(1, "the entry for '{s}' has no group; please fix this first", .{name}),
    };
    var new = old;
    const old_home = users.get(i, F.home);

    if (login) |l| {
        if (std.mem.eql(u8, l, name)) {
            login = null;
        } else {
            if (!accounts.isNewName(l)) core.die(3, "invalid user name '{s}': a-z, 0-9, - and _, with a letter or _ first, at most 32", .{l});
            if (c.find(&s, .passwd, l) != null or c.find(&s, .shadow, l) != null) core.die(9, "user '{s}' already exists", .{l});
            c.noRules(&s, name);
        }
    }
    if (number) |u| if (u != old.uid) {
        if (!non_unique and users.hasId(F.uid, u)) core.die(4, "UID '{d}' already exists", .{u});
        new.uid = u;
    };
    if (own_group) |g| {
        const k = c.groupOf(&s, g) orelse core.die(6, "group '{s}' does not exist", .{g});
        new.gid = accounts.number(s.table(.group).get(k, accounts.group.gid)) orelse core.die(6, "group '{s}' has no number", .{g});
    }
    // Under a new number or name running programs would be somebody else's.
    if (login != null or new.uid != old.uid or move) if (c.inUse(&s, root != null, old.uid)) |pid|
        core.die(8, "user {s} is currently used by process {d}", .{ name, pid });

    if (groups) |list| {
        const chosen = c.groupList(&s, list);
        if (!append and !leave) for (0..s.table(.group).lines.items.len) |g| {
            if (!accounts.isEntry(s.table(.group).lines.items[g])) continue;
            if (std.mem.indexOfScalar(usize, chosen, g) == null and s.table(.group).hasMember(g, accounts.group.members, name)) c.member(&s, g, name, false);
        };
        for (chosen) |g| c.member(&s, g, name, !leave);
    }
    if (comment) |v| c.set(&s, .passwd, i, F.comment, v);
    if (home) |v| c.set(&s, .passwd, i, F.home, v);
    if (shell) |v| c.set(&s, .passwd, i, F.shell, v);
    if (new.uid != old.uid) c.set(&s, .passwd, i, F.uid, c.print("{d}", .{new.uid}));
    if (new.gid != old.gid) c.set(&s, .passwd, i, F.gid, c.print("{d}", .{new.gid}));

    if (lock or unlock or password != null or expire != null or inactive != null) {
        const S = accounts.shadow;
        const k = c.find(&s, .shadow, name) orelse new: {
            c.add(&s, .shadow, &.{ name, "!", c.today(), "", "", "", "", "", "" });
            break :new c.find(&s, .shadow, name) orelse core.die(1, "the entry for '{s}' was lost", .{name});
        };
        const now = s.table(.shadow).get(k, S.password);
        if (lock and !std.mem.startsWith(u8, now, "!")) c.set(&s, .shadow, k, S.password, c.print("!{s}", .{now}));
        if (unlock and std.mem.startsWith(u8, now, "!")) {
            if (now.len == 1) core.die(1, "unlocking the user's password would result in a passwordless account.\nYou should set a password with usermod -p to unlock this user's password.", .{});
            c.set(&s, .shadow, k, S.password, now[1..]);
        }
        if (password) |v| {
            c.set(&s, .shadow, k, S.password, v);
            c.set(&s, .shadow, k, S.changed, c.today());
        }
        if (inactive) |v| c.set(&s, .shadow, k, S.inactive, v);
        if (expire) |v| c.set(&s, .shadow, k, S.expires, v);
    }
    if (login) |l| {
        c.set(&s, .passwd, i, 0, l);
        if (c.find(&s, .shadow, name)) |k| c.set(&s, .shadow, k, 0, l);
        s.table(.group).changeMemberAll(accounts.group.members, name, l) catch |e| c.broken(&s, .group, name, e);
        if (s.has(.gshadow)) for ([_]usize{ accounts.gshadow.admins, accounts.gshadow.members }) |f|
            s.table(.gshadow).changeMemberAll(f, name, l) catch |e| c.broken(&s, .gshadow, name, e);
    }
    c.store.commit(&s, &.{ .shadow, .gshadow, .group, .passwd });

    var ok = true;
    const box = c.mailbox(&s, name);
    if (box) |b| if (login) |l| {
        const to = c.mailbox(&s, l) orelse b;
        sys.renameAt(sys.cwd, b, sys.cwd, to, .noreplace) catch |e| if (e != error.ENOENT) {
            core.fail(e, "cannot rename {f}", .{core.qa(b)});
            ok = false;
        };
    };
    var at = s.path(old_home);
    if (move) if (home) |h| if (!std.mem.eql(u8, h, old_home)) {
        ok = moveHome(at, s.path(h)) and ok;
        at = s.path(h);
    };
    if (new.uid != old.uid or new.gid != old.gid) {
        if (accounts.isPath(old_home) and std.mem.trim(u8, old_home, "/").len > 0) ok = c.giveAway(at, old, new) and ok;
        if (c.mailbox(&s, login orelse name)) |b|
            // Its group is the one for mail, or was the user's; either way it can stay.
            ok = c.giveFile(b, old, .{ .uid = new.uid, .gid = old.gid }) and ok;
    }
    core.exit(if (ok) 0 else 12);
}

fn moveHome(from: []const u8, to: []const u8) bool {
    const st = sys.lstat(from) catch |e| {
        // Nothing to move, as shadow-utils sees it.
        if (e == error.ENOENT) return true;
        core.fail(e, "{f}", .{core.qf(from)});
        return false;
    };
    if (!st.isDir()) {
        core.warn("{f} is not a directory, not moved", .{core.qf(from)});
        return false;
    }
    if (sys.lstat(to)) |_| {
        core.warn("directory {f} exists", .{core.qf(to)});
        return false;
    } else |e| if (e != error.ENOENT) {
        core.fail(e, "{f}", .{core.qf(to)});
        return false;
    }
    var bad: []const u8 = to;
    const at = core.fs.enter(to, 0o755, null, &bad) catch |e| {
        core.fail(e, "cannot create {f}", .{core.qa(bad)});
        return false;
    };
    defer at.close();
    sys.renameAt(sys.cwd, from, at.dir, at.name, .noreplace) catch |e| {
        if (e == error.EXDEV) {
            core.warn("{f} is on another file system; move it with zmv {f} {f}", .{ core.qf(to), core.qa(from), core.qa(to) });
        } else if (e == error.ENOSYS or e == error.EINVAL) {
            // No such call here. That nothing has the name was seen above, and only root can
            // make something where homes are.
            sys.renameAt(sys.cwd, from, at.dir, at.name, .replace) catch |x| {
                core.fail(x, "cannot move {f} to {f}", .{ core.qa(from), core.qa(to) });
                return false;
            };
            return true;
        } else core.fail(e, "cannot move {f} to {f}", .{ core.qa(from), core.qa(to) });
        return false;
    };
    return true;
}
