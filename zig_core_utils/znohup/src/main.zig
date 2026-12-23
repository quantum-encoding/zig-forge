//! znohup - run a command that outlives its terminal, as GNU nohup does.

const core = @import("core");
const sys = core.sys;
const host = core.digest.host;

pub const std_options = core.std_options;

const help =
    \\Usage: znohup COMMAND [ARG]...
    \\  or:  znohup OPTION
    \\Run COMMAND, ignoring hangup signals.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
    \\If standard input is a terminal, redirect it from an unreadable file.
    \\If standard output is a terminal, append output to 'nohup.out' if possible,
    \\'$HOME/nohup.out' otherwise.
    \\If standard error is a terminal, redirect it to standard output.
    \\To save output to FILE, use 'znohup COMMAND > FILE'.
    \\
    \\Exit status: 125 if nohup itself fails, 126 if COMMAND cannot be run, 127 if
    \\COMMAND cannot be found, otherwise the exit status of COMMAND.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "znohup", help, run);
}

const O = enum { help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{ .{ .id = .help, .l = "help" }, .{ .id = .version, .l = "version" } };

var failed: u8 = 125;

fn run(args: []const []const u8) u8 {
    if (core.getenv("POSIXLY_CORRECT") != null) failed = 127;
    core.write_error_status = failed;
    var p: P = .init(args, &options);
    p.posix = true;
    p.usage_status = failed;
    while (p.next()) |o| switch (o.id) {
        .help => core.help(),
        .version => core.version(),
    };
    const command = p.operands.items;
    if (command.len == 0) core.usageErr(failed, "missing operand", .{});

    const in_tty = sys.isatty(0);
    const out_tty = sys.isatty(1);
    const err_tty = sys.isatty(2);
    if (in_tty) {
        // Open for writing only, so that a command that reads learns of its mistake.
        const fd = sys.open("/dev/null", .{ .mode = .w }) catch |e|
            core.dieErr(failed, e, "failed to render standard input unusable", .{});
        move(fd, 0) catch |e| core.dieErr(failed, e, "failed to render standard input unusable", .{});
        if (!out_tty and !err_tty) core.warn("ignoring input", .{});
    }
    // With standard output closed, standard error needs the file.
    var target: sys.fd_t = 1;
    if (out_tty or (err_tty and !sys.isOpen(1))) {
        const file = openLog();
        target = file.fd;
        core.warn("{s}appending output to {f}", .{ if (in_tty) "ignoring input and " else "", core.qa(file.name) });
        if (out_tty) {
            move(file.fd, 1) catch |e| core.dieErr(failed, e, "failed to redirect standard output", .{});
            target = 1;
        }
    }
    // Where to complain if the command cannot start.
    var saved: ?sys.fd_t = null;
    if (err_tty) {
        saved = host.dupHigh(2) catch null;
        if (!out_tty) core.warn("{s}redirecting stderr to stdout", .{if (in_tty) "ignoring input and " else ""});
        sys.dup2(target, 2) catch |e| core.dieErr(failed, e, "failed to redirect standard error", .{});
    }
    sys.onSignal(core.proc.sig("HUP"), .ignore) catch |e| core.dieErr(failed, e, "failed to ignore the hangup signal", .{});
    const e = core.proc.exec(command, core.environ);
    if (saved) |fd| sys.dup2(fd, 2) catch {};
    core.fail(e, "failed to run command {f}", .{core.qa(command[0])});
    return core.proc.execStatus(e);
}

fn move(from: sys.fd_t, to: sys.fd_t) sys.Error!void {
    if (from == to) return;
    try sys.dup2(from, to);
    sys.close(from);
}

const Log = struct { fd: sys.fd_t, name: []const u8 };

/// nohup.out here or in the home directory, readable by its owner alone.
fn openLog() Log {
    const how: sys.Open = .{ .mode = .w, .create = true, .append = true, .perm = 0o600 };
    const old = sys.umask(0o177);
    defer _ = sys.umask(old);
    const here = "nohup.out";
    const first: sys.Error = if (sys.open(here, how)) |fd| return .{ .fd = fd, .name = here } else |e| e;
    var second: ?sys.Error = null;
    var there: []const u8 = "";
    if (core.getenv("HOME")) |home| {
        there = core.join(home, here);
        if (sys.open(there, how)) |fd| return .{ .fd = fd, .name = there } else |e| second = e;
    }
    core.fail(first, "failed to open {f}", .{core.qa(here)});
    if (second) |e| core.fail(e, "failed to open {f}", .{core.qa(there)});
    core.exit(failed);
}
