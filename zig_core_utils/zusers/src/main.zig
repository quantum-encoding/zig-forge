//! zusers - print the names of those logged in, as GNU users does.

const std = @import("std");
const core = @import("core");
const login = core.digest.login;

pub const std_options = core.std_options;

const help =
    \\Usage: zusers [OPTION]... [FILE]
    \\Output who is currently logged in according to FILE.
    \\If FILE is not specified, use systemd's sessions or else /run/utmp.
    \\/var/log/wtmp as FILE is common.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zusers", help, run);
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
    const files = p.operands.items;
    if (files.len > 1) core.usageErr(1, "extra operand {f}", .{core.q(files[1])});
    const file = if (files.len == 1) files[0] else null;
    var r = login.Reader.open(file) catch |e| core.dieErr(1, e, "{f}", .{core.qf(file.?)});
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    while (r.next() catch |e| core.dieErr(1, e, "{f}", .{core.qf(file orelse "login records")})) |e| {
        if (!e.isUser() or (file == null and e.isStale())) continue;
        names.append(core.arena, core.dupe(e.user)) catch core.oom();
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    for (names.items, 0..) |n, i| core.out.print("{s}{f}", .{ if (i > 0) " " else "", login.clean(n) });
    if (names.items.len > 0) core.out.byte('\n');
    return 0;
}
