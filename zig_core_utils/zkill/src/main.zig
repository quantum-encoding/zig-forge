//! zkill - send a signal to processes, as procps kill does.
//!
//! A negative operand is a process group. "-N" is a signal only where one is
//! still expected, so it can never be mistaken for a process or the reverse:
//! a number that is no signal is an error unless a signal was given before it.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const proc = core.proc;
const out = core.out;
const signalNumber = core.digest.pgrep.signalNumber;

pub const std_options = core.std_options;

const help =
    \\
    \\Usage:
    \\ zkill [options] <pid> [...]
    \\
    \\Options:
    \\ <pid> [...]            send signal to every <pid> listed; a negative <pid>
    \\                        means a process group
    \\ -<signal>, -s, --signal <signal>
    \\                        specify the <signal> to be sent
    \\ -q, --queue <value>    integer value to be sent with the signal
    \\ -l, --list=[<signal>]  list all signal names, or convert one to a name
    \\ -L, --table            list all signal names in a nice table
    \\
    \\ -h, --help     display this help and exit
    \\ -V, --version  output version information and exit
    \\
    \\Write -- before a negative <pid> if no signal is given.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zkill", help, run);
}

fn usage() noreturn {
    core.errOut().write(help);
    core.exit(1);
}

fn run(args: []const []const u8) u8 {
    if (args.len == 0) usage();
    var signal: ?u8 = null;
    var value: ?i32 = null;
    var targets: std.ArrayListUnmanaged([]const u8) = .empty;
    var done = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (done or a.len < 2 or a[0] != '-') {
            targets.append(core.arena, a) catch core.oom();
            continue;
        }
        if (std.mem.eql(u8, a, "--")) {
            done = true;
            continue;
        }
        // Before the options, or "-stop" and "-quit" would be taken for -s and -q.
        if (signal == null and signalNumber(a[1..]) != null) {
            signal = signalNumber(a[1..]);
        } else if (option(a, "-s", "--signal")) |v| {
            const name = v orelse next(args, &i, 's');
            signal = signalNumber(name) orelse core.die(1, "unknown signal name {s}", .{name});
        } else if (option(a, "-q", "--queue")) |v| {
            const n = v orelse next(args, &i, 'q');
            value = std.fmt.parseInt(i32, n, 10) catch
                core.die(1, "must be an integer value to be passed with the signal.: '{s}'", .{n});
        } else if (option(a, "-l", "--list")) |v| {
            const next_is = i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-");
            if (v orelse if (next_is) args[i + 1] else null) |s| return convert(s);
            return list();
        } else if (std.mem.eql(u8, a, "-L") or isLong(a, "--table")) {
            return table();
        } else if (std.mem.eql(u8, a, "-h") or isLong(a, "--help")) {
            core.help();
        } else if (std.mem.eql(u8, a, "-V") or isLong(a, "--version")) {
            core.version();
        } else if (std.ascii.isDigit(a[1])) {
            if (signal == null) core.die(1, "{s} is no signal; for a process group write -- before it", .{a[1..]});
            targets.append(core.arena, a) catch core.oom();
        } else if (a[1] == '-') {
            core.warn("unrecognized option '{s}'", .{a});
            usage();
        } else {
            core.warn("invalid argument {c}", .{a[1]});
            usage();
        }
    }
    if (targets.items.len == 0) usage();

    var status: u8 = 0;
    for (targets.items) |t| {
        // The whole of a number that fits: a part of it would be another process.
        const pid = std.fmt.parseInt(sys.pid_t, t, 10) catch core.die(1, "failed to parse argument: '{s}'", .{t});
        const s = signal orelse proc.sig("TERM");
        (if (value) |v| core.digest.host.sigqueue(pid, s, v) else sys.kill(pid, s)) catch |e| {
            core.fail(e, "({d})", .{pid});
            status = 1;
        };
    }
    return status;
}

/// Null if `a` is another option, else its value, which may be missing.
fn option(a: []const u8, comptime short: []const u8, comptime long: []const u8) ??[]const u8 {
    if (std.mem.startsWith(u8, a, short)) return if (a.len > 2) a[2..] else @as(?[]const u8, null);
    const eq = std.mem.indexOfScalar(u8, a, '=') orelse a.len;
    if (!isLong(a[0..eq], long)) return null;
    return if (eq < a.len) a[eq + 1 ..] else @as(?[]const u8, null);
}

/// A long option may be shortened to its first letter, "--s", as all differ there.
fn isLong(a: []const u8, comptime long: []const u8) bool {
    return a.len > 2 and std.mem.startsWith(u8, long, a);
}

fn next(args: []const []const u8, i: *usize, c: u8) []const u8 {
    i.* += 1;
    if (i.* < args.len) return args[i.*];
    core.warn("invalid argument {c}", .{c});
    usage();
}

/// A number, also that of an exit status, gives a name and a name its number.
fn convert(s: []const u8) u8 {
    if (std.fmt.parseInt(u32, s, 10)) |n| {
        if (proc.signalName(@truncate(if (n > 128 and n < 256) n - 128 else @min(n, 255)))) |x| {
            out.print("{s}\n", .{x});
            return 0;
        }
    } else |_| if (signalNumber(s)) |n| {
        out.print("{d}\n", .{n});
        return 0;
    }
    core.warn("unknown signal name {s}", .{s});
    return 1;
}

fn list() u8 {
    var column: usize = 0;
    for (1..32) |n| {
        const x = proc.signalName(@intCast(n)) orelse continue;
        if (n > 1) {
            const full = column > 73;
            out.byte(if (full) '\n' else ' ');
            column = if (full) 0 else column + 1;
        }
        out.write(x);
        column += x.len;
    }
    out.byte('\n');
    return 0;
}

fn table() u8 {
    for (1..32) |n| {
        out.print("{d: >2} ", .{n});
        const x = proc.signalName(@intCast(n)) orelse "";
        if (n % 7 == 0) out.write(x) else out.left(x, 8);
        if (n % 7 == 0) out.byte('\n');
    }
    out.byte('\n');
    return 0;
}
