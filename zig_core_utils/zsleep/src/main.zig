//! zsleep - pause for a time, as GNU sleep does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zsleep NUMBER[SUFFIX]...
    \\  or:  zsleep OPTION
    \\Pause for NUMBER seconds, where NUMBER is an integer or floating-point.
    \\SUFFIX may be 's','m','h', or 'd', for seconds, minutes, hours, days.
    \\With multiple arguments, pause for the sum of their values.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zsleep", help, run);
}

const O = enum { help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{ .{ .id = .help, .l = "help" }, .{ .id = .version, .l = "version" } };

fn run(args: []const []const u8) u8 {
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len == 0) core.usageErr(1, "missing operand", .{});
    var sum: sys.Time = .{};
    var ok = true;
    for (p.operands.items) |a| {
        const t = core.time.parseDuration(std.mem.trimStart(u8, a, " \t\n\x0b\x0c\r")) orelse {
            core.warn("invalid time interval {f}", .{core.q(a)});
            ok = false;
            continue;
        };
        const nsec = sum.nsec + t.nsec;
        sum = .{ .sec = sum.sec +| t.sec +| nsec / 1000000000, .nsec = nsec % 1000000000 };
    }
    if (!ok) core.usage(1);
    // In steps, because a kernel may refuse to sleep for longer than some years.
    const step = 10000000;
    while (sum.sec > 0 or sum.nsec > 0) {
        var t: sys.Time = .{ .sec = @min(sum.sec, step), .nsec = sum.nsec };
        sum.sec -= t.sec;
        sum.nsec = 0;
        while (!sys.sleep(&t)) {
            if (t.sec == 0 and t.nsec == 0) break;
        }
    }
    return 0;
}
