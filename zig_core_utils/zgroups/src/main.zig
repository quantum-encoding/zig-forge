//! zgroups - print group memberships, as GNU groups does.

const core = @import("core");
const sys = core.sys;
const users = core.users;
const out = core.out;

pub const std_options = core.std_options;

const help =
    \\Usage: zgroups [OPTION]... [USERNAME]...
    \\Print group memberships for each USERNAME or, if no USERNAME is specified, for
    \\the current process (which may differ if the groups database has changed).
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zgroups", help, run);
}

const O = enum { help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{ .{ .id = .help, .l = "help" }, .{ .id = .version, .l = "version" } };

var ok = true;

fn run(args: []const []const u8) u8 {
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .help => core.help(),
        .version => core.version(),
    };
    const names = p.operands.items;
    if (names.len == 0) {
        const real = sys.getgid();
        const effective = sys.getegid();
        const buf = core.alloc(u32, 65536);
        const extra = sys.getgroups(buf) catch |e| core.dieErr(1, e, "failed to get groups for the current process", .{});
        put(real);
        if (effective != real) {
            out.byte(' ');
            put(effective);
        }
        var last = effective;
        for (extra) |g| {
            // The kernel sorts the list, so equal ones are neighbours.
            if (g == real or g == effective or g == last) continue;
            out.byte(' ');
            put(g);
            last = g;
        }
        out.byte('\n');
    }
    for (names) |n| {
        const user = users.byName(n) orelse {
            core.warn("{f}: no such user", .{core.q(n)});
            ok = false;
            continue;
        };
        out.print("{s} :", .{n});
        for (users.groupsOf(n, user.gid)) |g| {
            out.byte(' ');
            put(g);
        }
        out.byte('\n');
    }
    return if (ok) 0 else 1;
}

/// The name of a group, or its number and a complaint when it has none.
fn put(gid: u32) void {
    if (users.groupByGid(gid)) |g| return out.write(g.name);
    core.warn("cannot find name for group ID {d}", .{gid});
    ok = false;
    out.print("{d}", .{gid});
}
