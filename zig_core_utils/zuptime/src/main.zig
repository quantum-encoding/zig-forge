//! zuptime - tell how long the system has been running, as procps uptime does.

const std = @import("std");
const core = @import("core");
const out = core.out;

pub const std_options = core.std_options;

const help =
    \\
    \\Usage:
    \\ zuptime [options]
    \\
    \\Options:
    \\ -p, --pretty   show uptime in pretty format
    \\ -h, --help     display this help and exit
    \\ -s, --since    system up since
    \\ -V, --version  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zuptime", help, run);
}

const O = enum { pretty, since, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .pretty, .s = 'p', .l = "pretty" },
    .{ .id = .since, .s = 's', .l = "since" },
    .{ .id = .help, .s = 'h', .l = "help" },
    .{ .id = .version, .s = 'V', .l = "version" },
};

fn usage() noreturn {
    core.errOut().write(help);
    core.exit(1);
}

fn usageHint(_: []const []const u8) void {
    usage();
}

fn run(args: []const []const u8) u8 {
    var what: ?O = null;
    var p: P = .init(args, &options);
    p.hint = usageHint;
    while (p.next()) |o| switch (o.id) {
        .help => core.help(),
        .version => core.version(),
        .since => what = .since,
        .pretty => what = what orelse .pretty,
    };
    if (p.operands.items.len > 0) usage();
    const up = core.digest.host.uptime() orelse core.die(1, "cannot find out how long the system has been running", .{});
    const now = core.sys.now(.real);
    const zone: core.time.Zone = .local();
    if (what == .since) {
        const t = zone.tm(.{ .sec = core.digest.host.startTime() orelse now.sec });
        out.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}\n", .{ @as(u32, @intCast(@max(t.year, 0))), t.month, t.day, t.hour, t.min, t.sec });
        return 0;
    }
    if (what == .pretty) {
        pretty(up);
        return 0;
    }
    const t = zone.tm(now);
    out.print(" {d:0>2}:{d:0>2}:{d:0>2} up ", .{ t.hour, t.min, t.sec });
    const days = up / 86400;
    const hours = up / 3600 % 24;
    const minutes = up / 60 % 60;
    if (days > 0) out.print("{d} {s}, ", .{ days, if (days == 1) "day" else "days" });
    if (hours > 0) out.print("{d: >2}:{d:0>2}, ", .{ hours, minutes }) else out.print("{d} min, ", .{minutes});
    const n = core.digest.login.countUsers();
    out.print("{d: >2} {s}, ", .{ n, if (n == 1) "user" else "users" });
    const l = core.digest.host.loadAverages() orelse .{ "0.00", "0.00", "0.00" };
    out.print(" load average: {s}, {s}, {s}\n", .{ l[0], l[1], l[2] });
    return 0;
}

/// "up 2 weeks, 3 days, 1 hour, 5 minutes", leaving out what is zero except the minutes.
fn pretty(up: u64) void {
    const units = [_]struct { u64, u64, []const u8 }{
        .{ 10 * 365 * 86400, std.math.maxInt(u64), "decade" }, .{ 365 * 86400, 10, "year" },
        .{ 7 * 86400, 0, "week" },                             .{ 86400, 7, "day" },
        .{ 3600, 24, "hour" },                                 .{ 60, 60, "minute" },
    };
    out.write("up ");
    var some = false;
    for (units) |u| {
        // Weeks are those that no whole year takes up.
        const n = if (u[1] == 0) up % (365 * 86400) / u[0] else if (u[0] == 86400) up % (365 * 86400) / 86400 % 7 else up / u[0] % u[1];
        if (n == 0 and u[0] != 60) continue;
        out.print("{s}{d} {s}{s}", .{ if (some) ", " else "", n, u[2], if (n == 1) "" else "s" });
        some = true;
    }
    out.byte('\n');
}
