//! znice - run a command with another priority, as GNU nice does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: znice [OPTION] [COMMAND [ARG]...]
    \\Run COMMAND with an adjusted niceness, which affects process scheduling.
    \\With no COMMAND, print the current niceness. Niceness values range from
    \\-20 (most favorable to the process) to 19 (least favorable to the process).
    \\
    \\  -n, --adjustment=N   add integer N to the niceness (default 10)
    \\  -N                   the same, for a number N
    \\      --help           display this help and exit
    \\      --version        output version information and exit
    \\
    \\Exit status: 125 if nice itself fails, 126 if COMMAND cannot be run, 127 if
    \\COMMAND cannot be found, otherwise the exit status of COMMAND.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "znice", help, run);
}

const O = enum { adjustment, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .adjustment, .s = 'n', .l = "adjustment", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const failed = 125;

fn run(args: []const []const u8) u8 {
    core.write_error_status = failed;
    var given: ?[]const u8 = null;
    var rest = args;
    while (rest.len > 0) {
        if (isNumberOption(rest[0])) {
            given = rest[0][1..];
            rest = rest[1..];
            continue;
        }
        var p: P = .init(rest, &options);
        p.posix = true;
        p.usage_status = failed;
        const o = p.next() orelse {
            rest = p.operands.items;
            break;
        };
        switch (o.id) {
            .adjustment => given = o.value,
            .help => core.help(),
            .version => core.version(),
        }
        rest = rest[p.i..];
    }
    const by = if (given) |g| parse(g) orelse core.die(failed, "invalid adjustment {f}", .{core.q(g)}) else 10;
    if (rest.len == 0) {
        if (given != null) core.usageErr(failed, "a command must be given with an adjustment", .{});
        const n = sys.getPriority() catch |e| core.dieErr(failed, e, "cannot get niceness", .{});
        core.out.print("{d}\n", .{n});
        return 0;
    }
    const now = sys.getPriority() catch |e| core.dieErr(failed, e, "cannot get niceness", .{});
    sys.setPriority(now + by) catch |e| {
        // Not being allowed to is no reason not to run the command.
        core.fail(e, "cannot set niceness", .{});
        if (core.errOut().failed() or (e != error.EPERM and e != error.EACCES)) return failed;
    };
    const e = core.proc.exec(rest, core.environ);
    core.fail(e, "{f}", .{core.q(rest[0])});
    return core.proc.execStatus(e);
}

/// "-5", "--5" and "-+5" are numbers, not options.
fn isNumberOption(a: []const u8) bool {
    if (a.len < 2 or a[0] != '-') return false;
    const i: usize = if (a[1] == '-' or a[1] == '+') 2 else 1;
    return i < a.len and std.ascii.isDigit(a[i]);
}

/// A number, limited to what can make a difference.
fn parse(s: []const u8) ?i32 {
    var v: []const u8 = std.mem.trimStart(u8, s, " \t\n\x0b\x0c\r");
    const minus = v.len > 0 and v[0] == '-';
    if (v.len > 0 and (minus or v[0] == '+')) v = v[1..];
    if (v.len == 0) return null;
    var n: i32 = 0;
    for (v) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = @min(n * 10 + (c - '0'), 39);
    }
    return if (minus) -n else n;
}
