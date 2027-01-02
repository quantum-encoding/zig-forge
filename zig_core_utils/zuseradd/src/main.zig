//! useradd: make a user, with a group and a home directory.

const std = @import("std");
const core = @import("core");
const c = @import("common");
const accounts = c.accounts;
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zuseradd [OPTION]... NAME
    \\Make a user.
    \\
    \\  -b, --base-dir DIR       home directories are made in DIR (/home)
    \\  -c, --comment TEXT       full name or other text about the user
    \\  -d, --home-dir DIR       the home directory
    \\  -e, --expiredate DATE    YYYY-MM-DD; after it nobody can log in as the user
    \\  -f, --inactive DAYS      how long after its end a password can still be changed
    \\  -g, --gid GROUP          name or number of the user's own group, which must exist
    \\  -G, --groups LIST        other groups, with commas between
    \\  -k, --skel DIR           what is copied into the home directory (/etc/skel)
    \\  -m, --create-home        make the home directory
    \\  -M, --no-create-home     do not
    \\  -N, --no-user-group      do not make a group with the user's name
    \\  -U, --user-group         make one
    \\  -o, --non-unique         with -u, allow a number that is in use
    \\  -p, --password HASH      the password, encrypted. Others can see it in the list of
    \\                           processes; without it the account is locked, see passwd
    \\      --password-fd N      read it, encrypted, from descriptor N, where others cannot see it
    \\  -r, --system             a system account
    \\  -s, --shell FILE         the login shell
    \\  -u, --uid NUMBER         the user's number
    \\      --whole              with -m: the user and the home directory, or neither
    \\  -R, --root DIR           change the root directory to DIR first
    \\  -P, --prefix DIR         work on the files in DIR/etc
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
    \\Exit status: 0 all well, 1 the files cannot be changed, 2 usage, 3 a bad value, 4 the
    \\number is in use, 6 no such group, 9 the name is in use, 12 the home directory was
    \\not made, 19 a bad name.
    \\
;

const Id = enum { base, comment, home, expire, inactive, gid, groups, skel, make, no_make, no_group, group, non_unique, password, password_fd, whole, system, shell, uid, root, prefix, nothing, help, version };
const Parser = core.opts.Parser(Id);

pub fn main(i: core.Init) u8 {
    return core.start(i, "zuseradd", help, run);
}

fn run(args: []const []const u8) u8 {
    var p: Parser = .init(args, &.{
        .{ .id = .base, .s = 'b', .l = "base-dir", .arg = .required },
        .{ .id = .comment, .s = 'c', .l = "comment", .arg = .required },
        .{ .id = .home, .s = 'd', .l = "home-dir", .arg = .required },
        .{ .id = .expire, .s = 'e', .l = "expiredate", .arg = .required },
        .{ .id = .inactive, .s = 'f', .l = "inactive", .arg = .required },
        .{ .id = .gid, .s = 'g', .l = "gid", .arg = .required },
        .{ .id = .groups, .s = 'G', .l = "groups", .arg = .required },
        .{ .id = .skel, .s = 'k', .l = "skel", .arg = .required },
        .{ .id = .make, .s = 'm', .l = "create-home" },
        .{ .id = .no_make, .s = 'M', .l = "no-create-home" },
        .{ .id = .no_group, .s = 'N', .l = "no-user-group" },
        .{ .id = .group, .s = 'U', .l = "user-group" },
        .{ .id = .non_unique, .s = 'o', .l = "non-unique" },
        .{ .id = .password, .s = 'p', .l = "password", .arg = .required },
        .{ .id = .password_fd, .l = "password-fd", .arg = .required },
        .{ .id = .whole, .l = "whole" },
        .{ .id = .system, .s = 'r', .l = "system" },
        .{ .id = .shell, .s = 's', .l = "shell", .arg = .required },
        .{ .id = .uid, .s = 'u', .l = "uid", .arg = .required },
        .{ .id = .root, .s = 'R', .l = "root", .arg = .required },
        .{ .id = .prefix, .s = 'P', .l = "prefix", .arg = .required },
        .{ .id = .nothing, .s = 'l', .l = "no-log-init" },
        .{ .id = .help, .s = 'h', .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    p.usage_status = 2;
    var base: ?[]const u8 = null;
    var comment: []const u8 = "";
    var home: ?[]const u8 = null;
    var expire: ?[]const u8 = null;
    var inactive: ?[]const u8 = null;
    var own_group: ?[]const u8 = null;
    var groups: []const u8 = "";
    var skel: ?[]const u8 = null;
    var make: ?bool = null;
    var user_group: ?bool = null;
    var non_unique = false;
    var password: ?[]const u8 = null;
    var whole = false;
    var system = false;
    var shell: ?[]const u8 = null;
    var wanted: ?u32 = null;
    var root: ?[]const u8 = null;
    var prefix: ?[]const u8 = null;
    while (p.next()) |o| switch (o.id) {
        .base => base = c.homeOrDie(o.value.?),
        .comment => comment = c.textOrDie(o.value.?, "comment"),
        .home => home = c.homeOrDie(o.value.?),
        .expire => expire = c.expiryOrDie(o.value.?),
        .inactive => inactive = c.inactiveOrDie(o.value.?),
        .gid => own_group = o.value,
        .groups => groups = o.value.?,
        .skel => skel = o.value,
        .make => make = true,
        .no_make => make = false,
        .no_group => user_group = false,
        .group => user_group = true,
        .non_unique => non_unique = true,
        .password => password = c.textOrDie(o.value.?, "field"),
        .password_fd => password = fromDescriptor(o.value.?),
        .whole => whole = true,
        .system => system = true,
        .shell => shell = c.shellOrDie(o.value.?),
        .uid => wanted = accounts.number(o.value.?) orelse core.die(3, "invalid user ID '{s}'", .{o.value.?}),
        .root => root = o.value,
        .prefix => prefix = o.value,
        .nothing => {},
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len != 1) core.usageErr(2, "one name is needed", .{});
    if (own_group != null and user_group == true) core.usageErr(2, "options -U and -g conflict", .{});
    if (non_unique and wanted == null) core.usageErr(2, "-o flag is only allowed with the -u flag", .{});
    const name = p.operands.items[0];
    if (!accounts.isNewName(name)) core.die(19, "invalid user name '{s}': a-z, 0-9, - and _, with a letter or _ first, at most 32", .{name});

    var s = c.store.open(c.enter(root, prefix));
    const setting = accounts.setting;
    if (c.find(&s, .passwd, name) != null) core.die(9, "user '{s}' already exists", .{name});
    // One left over from a user that is gone would let its password in.
    if (c.find(&s, .shadow, name) != null) core.die(9, "user '{s}' has an entry in /etc/shadow but none in /etc/passwd", .{name});
    const with_group = own_group == null and (user_group orelse
        std.ascii.eqlIgnoreCase(setting(s.defs, "USERGROUPS_ENAB") orelse "yes", "yes"));
    if (with_group and c.find(&s, .group, name) != null)
        core.die(9, "group {s} exists - if you want to add this user to that group, use -g.", .{name});

    const users = s.table(.passwd);
    if (wanted) |u| if (!non_unique and users.hasId(accounts.passwd.uid, u)) core.die(4, "UID {d} is not unique", .{u});
    const chosen = c.groupList(&s, groups);
    const range = c.limits(&s, "UID", system);
    const uid = wanted orelse users.freeId(accounts.passwd.uid, range[0], range[1], system) orelse
        core.die(4, "no number is free between {d} and {d}", .{ range[0], range[1] });
    const gid: u32 = if (with_group) gid: {
        const t = s.table(.group);
        // The user's own number if it can be.
        if (!t.hasId(accounts.group.gid, uid)) break :gid uid;
        const r = c.limits(&s, "GID", system);
        break :gid t.freeId(accounts.group.gid, r[0], r[1], system) orelse core.die(4, "no number is free between {d} and {d}", .{ r[0], r[1] });
    } else gid: {
        const g = own_group orelse setting(s.defaults, "GROUP") orelse core.die(6, "say which group with -g", .{});
        const i = c.groupOf(&s, g) orelse core.die(6, "group '{s}' does not exist", .{g});
        break :gid accounts.number(s.table(.group).get(i, accounts.group.gid)) orelse core.die(6, "group '{s}' has no number", .{g});
    };
    const dir = home orelse c.homeOrDie(core.join(base orelse setting(s.defaults, "HOME") orelse "/home", name));
    const days = struct {
        fn f(defs: []const u8, n: []const u8, sys_account: bool) []const u8 {
            if (sys_account) return "";
            return c.print("{d}", .{accounts.settingNumber(defs, n) orelse return ""});
        }
    }.f;
    c.add(&s, .passwd, &.{ name, "x", c.print("{d}", .{uid}), c.print("{d}", .{gid}), comment, dir, shell orelse c.shellOrDie(setting(s.defaults, "SHELL") orelse "/bin/sh") });
    c.add(&s, .shadow, &.{
        name,
        password orelse "!",
        c.today(),
        days(s.defs, "PASS_MIN_DAYS", system),
        days(s.defs, "PASS_MAX_DAYS", system),
        days(s.defs, "PASS_WARN_AGE", system),
        inactive orelse c.inactiveOrDie(setting(s.defaults, "INACTIVE") orelse ""),
        expire orelse c.expiryOrDie(setting(s.defaults, "EXPIRE") orelse ""),
        "",
    });
    if (with_group) c.addGroup(&s, name, gid, null, "");
    for (chosen) |g| c.member(&s, g, name, true);
    const own: c.Owner = .{ .uid = uid, .gid = gid };
    const create = make orelse (!system and std.ascii.eqlIgnoreCase(setting(s.defs, "CREATE_HOME") orelse "no", "yes"));
    const from = skel orelse setting(s.defaults, "SKEL") orelse "/etc/skel";
    const together = create and whole and if (sys.lstat(s.path(dir))) |_| false else |e| e == error.ENOENT;
    if (together) homeFirst(&s, name, dir, from, own);
    // The user appears last, when the locked password and the groups are there.
    c.store.commit(&s, &.{ .shadow, .gshadow, .group, .passwd });

    var status: u8 = 0;
    if (together) {
        c.store.staged.finish(&s, dir) catch |e| {
            core.fail(e, "cannot create {f}; the next change of an account will try again", .{core.qa(dir)});
            status = 12;
        };
    } else if (create and !c.makeHome(&s, dir, from, own)) status = 12;
    if (!system) c.makeMailbox(&s, name, own);
    core.exit(status);
}

/// Make the home directory under another name, and have it on the disk. Without it there is no account.
fn homeFirst(s: *c.Store, name: []const u8, dir: []const u8, skel: []const u8, own: c.Owner) void {
    c.store.countSteps();
    const new = c.store.staged.begin(s, .make, name, dir) catch |e| core.dieErr(12, e, "cannot create {f}", .{core.qa(dir)}) orelse
        core.die(3, "invalid home directory '{s}'", .{dir});
    // `newHome` puts the prefix before it again.
    if (!c.newHome(s, new[s.prefix.len..], skel, own)) core.exit(12);
    sys.syncAll();
}

fn fromDescriptor(v: []const u8) []const u8 {
    const fd = accounts.number(v) orelse core.die(3, "invalid descriptor '{s}'", .{v});
    if (fd > 1 << 20) core.die(3, "invalid descriptor '{s}'", .{v});
    const text = core.input.readAll(@intCast(fd)) catch |e| core.dieErr(1, e, "cannot read the password from descriptor {d}", .{fd});
    // Nothing at all would be an account that is open to everybody, and is more likely a writer that has failed.
    if (text.len == 0 or text.len > 512 or !accounts.isText(text)) core.die(3, "no encrypted password on descriptor {d}", .{fd});
    return text;
}
