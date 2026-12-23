//! ztimeout - run a command with a time limit, as GNU timeout does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const proc = core.proc;

pub const std_options = core.std_options;

const help =
    \\Usage: ztimeout [OPTION]... DURATION COMMAND [ARG]...
    \\Start COMMAND, and kill it if still running after DURATION.
    \\
    \\  -f, --foreground       when not running timeout directly from a shell prompt,
    \\                         allow COMMAND to read from the TTY and get TTY signals;
    \\                         in this mode, children of COMMAND will not be timed out
    \\  -k, --kill-after=DURATION
    \\                         also send a KILL signal if COMMAND is still running
    \\                         this long after the initial signal was sent
    \\  -p, --preserve-status  exit with the same status as COMMAND,
    \\                         even when the command times out
    \\  -s, --signal=SIGNAL    specify the signal to be sent on timeout;
    \\                         SIGNAL may be a name like 'HUP' or a number
    \\  -v, --verbose          diagnose to stderr any signal sent upon timeout
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
    \\DURATION is a floating point number with an optional suffix:
    \\'s' for seconds (the default), 'm' for minutes, 'h' for hours or 'd' for days.
    \\A duration of 0 disables the associated timeout.
    \\
    \\Exit status: 124 if COMMAND timed out and --preserve-status is not given;
    \\125 if timeout itself fails; 126 if COMMAND cannot be run; 127 if COMMAND
    \\cannot be found; 137 if COMMAND (or timeout itself) is sent the KILL signal;
    \\otherwise the exit status of COMMAND.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "ztimeout", help, run);
}

const O = enum { foreground, kill_after, preserve, signal, verbose, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .foreground, .s = 'f', .l = "foreground" },
    .{ .id = .kill_after, .s = 'k', .l = "kill-after", .arg = .required },
    .{ .id = .preserve, .s = 'p', .l = "preserve-status" },
    .{ .id = .signal, .s = 's', .l = "signal", .arg = .required },
    .{ .id = .verbose, .s = 'v', .l = "verbose" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const failed = 125;
const alrm = proc.sig("ALRM");
const kill_sig = proc.sig("KILL");

// Shared with the signal handler. The main flow only waits while it can run.
var child: sys.pid_t = 0;
var term_signal: u8 = proc.sig("TERM");
var kill_after: sys.Time = .{};
var foreground = false;
var verbose = false;
var timed_out = false;
var command: []const u8 = "";

fn run(args: []const []const u8) u8 {
    var preserve = false;
    var p: P = .init(args, &options);
    p.posix = true;
    p.usage_status = failed;
    core.write_error_status = failed;
    while (p.next()) |o| switch (o.id) {
        .foreground => foreground = true,
        .kill_after => kill_after = duration(o.value.?),
        .preserve => preserve = true,
        .signal => term_signal = proc.parseSignal(o.value.?) orelse
            core.usageErr(failed, "{f}: invalid signal", .{core.q(o.value.?)}),
        .verbose => verbose = true,
        .help => core.help(),
        .version => core.version(),
    };
    const rest = p.operands.items;
    if (rest.len < 2) core.usage(failed);
    const limit = duration(rest[0]);
    command = rest[1];

    // Lead a group of our own, so the signal reaches everything the command starts.
    if (!foreground) sys.setpgid(0, 0) catch {};
    // The command must not find the signals blocked, and the handler must know its
    // pid: hold them back until the fork is done.
    const forwarded = [_]u8{ alrm, proc.sig("INT"), proc.sig("QUIT"), proc.sig("HUP"), proc.sig("TERM"), term_signal };
    for (forwarded) |s| {
        if (s == kill_sig or s == 0 or s == proc.sig("STOP")) continue;
        sys.maskSignal(s, true);
        sys.onSignal(s, .{ .call = onSignal }) catch {};
    }
    // Writing to a terminal from the background must not stop us.
    const tty = [_]u8{ proc.sig("TTIN"), proc.sig("TTOU") };
    for (tty) |s| sys.onSignal(s, .ignore) catch {};
    sys.onSignal(proc.sig("CHLD"), .default) catch {};

    child = sys.fork() catch |e| core.dieErr(failed, e, "fork system call failed", .{});
    if (child == 0) {
        for (tty) |s| sys.onSignal(s, .default) catch {};
        for (forwarded) |s| if (s != 0) sys.maskSignal(s, false);
        const e = proc.exec(rest[1..], core.environ);
        core.fail(e, "failed to run command {f}", .{core.qa(command)});
        sys.exit(proc.execStatus(e));
    }
    if (limit.sec != 0 or limit.nsec != 0) sys.alarm(limit) catch |e| core.fail(e, "warning: timer", .{});
    for (forwarded) |s| if (s != 0) sys.maskSignal(s, false);

    const w = (sys.wait(child, .{}, false) catch |e| core.dieErr(failed, e, "error waiting for command", .{})).?;
    switch (w.exit) {
        .exited => |s| return if (timed_out and !preserve) 124 else s,
        .stopped => unreachable,
        .signaled => |s| {
            if (!timed_out) {
                // Die the same way, without leaving a second core file.
                sys.noCoreDumps();
                sys.onSignal(s, .default) catch {};
                sys.maskSignal(s, false);
                sys.kill(sys.getpid(), s) catch {};
            }
            // A shell reports 137 for KILL; so does this, even without -p.
            return if (timed_out and !preserve and s != kill_sig) 124 else 128 + s;
        },
    }
}

fn duration(s: []const u8) sys.Time {
    return core.time.parseDuration(s) orelse core.usageErr(failed, "invalid time interval {f}", .{core.q(s)});
}

fn onSignal(n: c_int) callconv(.c) void {
    var s: u8 = @intCast(n);
    if (s == alrm) {
        timed_out = true;
        s = term_signal;
    }
    if (child == 0) sys.exit(128 +| s);
    if (kill_after.sec != 0 or kill_after.nsec != 0) {
        term_signal = kill_sig;
        const k = kill_after;
        kill_after = .{};
        sys.alarm(k) catch {};
    }
    if (verbose) {
        const name = proc.signalName(s) orelse "EXIT";
        core.warn("sending signal {s} to command {f}", .{ name, core.q(command) });
    }
    send(child, s);
    if (!foreground) {
        send(0, s);
        if (s != kill_sig and s != proc.sig("CONT")) {
            send(child, proc.sig("CONT"));
            send(0, proc.sig("CONT"));
        }
    }
}

/// Send to one process, or with 0 to our group while ignoring our own copy.
fn send(pid: sys.pid_t, s: u8) void {
    if (pid == 0) sys.onSignal(s, .ignore) catch {};
    sys.kill(pid, s) catch {};
}
