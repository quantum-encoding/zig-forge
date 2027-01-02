//! groupadd: make a group.

const std = @import("std");
const core = @import("core");
const c = @import("common");
const accounts = c.accounts;

pub const std_options = core.std_options;

const help =
    \\Usage: zgroupadd [OPTION]... NAME
    \\Make a group.
    \\
    \\  -f, --force           if the group exists, that is no error; if the number of -g is
    \\                        in use, take another
    \\  -g, --gid NUMBER      the group's number
    \\  -o, --non-unique      with -g, allow a number that is in use
    \\  -p, --password HASH   a password for the group, encrypted. Better none
    \\  -r, --system          a system group
    \\  -U, --users LIST      its members, with commas between
    \\  -R, --root DIR        change the root directory to DIR first
    \\  -P, --prefix DIR      work on the files in DIR/etc
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\Exit status: 0 all well, 2 usage, 3 a bad value, 4 the number is in use, 9 the name
    \\is in use, 10 the files cannot be changed.
    \\
;

const Id = enum { force, gid, non_unique, password, system, users, root, prefix, help, version };
const Parser = core.opts.Parser(Id);

pub fn main(i: core.Init) u8 {
    return core.start(i, "zgroupadd", help, run);
}

fn run(args: []const []const u8) u8 {
    c.store.failure = 10;
    var p: Parser = .init(args, &.{
        .{ .id = .force, .s = 'f', .l = "force" },
        .{ .id = .gid, .s = 'g', .l = "gid", .arg = .required },
        .{ .id = .non_unique, .s = 'o', .l = "non-unique" },
        .{ .id = .password, .s = 'p', .l = "password", .arg = .required },
        .{ .id = .system, .s = 'r', .l = "system" },
        .{ .id = .users, .s = 'U', .l = "users", .arg = .required },
        .{ .id = .root, .s = 'R', .l = "root", .arg = .required },
        .{ .id = .prefix, .s = 'P', .l = "prefix", .arg = .required },
        .{ .id = .help, .s = 'h', .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    p.usage_status = 2;
    var force = false;
    var wanted: ?u32 = null;
    var non_unique = false;
    var password: ?[]const u8 = null;
    var system = false;
    var users: []const u8 = "";
    var root: ?[]const u8 = null;
    var prefix: ?[]const u8 = null;
    while (p.next()) |o| switch (o.id) {
        .force => force = true,
        .gid => wanted = accounts.number(o.value.?) orelse core.die(3, "invalid group ID '{s}'", .{o.value.?}),
        .non_unique => non_unique = true,
        .password => password = c.textOrDie(o.value.?, "field"),
        .system => system = true,
        .users => users = o.value.?,
        .root => root = o.value,
        .prefix => prefix = o.value,
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len != 1) core.usageErr(2, "one name is needed", .{});
    if (non_unique and wanted == null) core.usageErr(2, "-o flag is only allowed with the -g flag", .{});
    const name = p.operands.items[0];
    if (!accounts.isNewName(name)) core.die(3, "'{s}' is not a valid group name", .{name});

    var s = c.store.open(c.enter(root, prefix));
    if (c.find(&s, .group, name) != null) {
        if (force) core.exit(0);
        core.die(9, "group '{s}' already exists", .{name});
    }
    if (c.find(&s, .gshadow, name) != null) core.die(9, "group '{s}' has an entry in /etc/gshadow but none in /etc/group", .{name});
    const t = s.table(.group);
    if (wanted) |g| if (!non_unique and t.hasId(accounts.group.gid, g)) {
        if (!force) core.die(4, "GID '{d}' already exists", .{g});
        wanted = null;
    };
    const range = c.limits(&s, "GID", system);
    const gid = wanted orelse t.freeId(accounts.group.gid, range[0], range[1], system) orelse
        core.die(4, "no number is free between {d} and {d}", .{ range[0], range[1] });
    c.addGroup(&s, name, gid, password, "");
    const at = c.find(&s, .group, name) orelse core.die(10, "group '{s}' was lost", .{name});
    var it = std.mem.tokenizeScalar(u8, users, ',');
    while (it.next()) |u| {
        if (c.find(&s, .passwd, u) == null) core.die(10, "invalid member username {s}", .{u});
        c.member(&s, at, u, true);
    }
    c.store.commit(&s, &.{ .gshadow, .group });
    core.exit(0);
}
