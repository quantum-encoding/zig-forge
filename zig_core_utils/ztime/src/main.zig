//! ztime - run a command and report what it used, as GNU time does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const out = core.out;

pub const std_options = core.std_options;

const help =
    \\Usage: ztime [OPTIONS] COMMAND [ARG]...
    \\Run COMMAND, then print system resource usage.
    \\
    \\  -a, --append              with -o FILE, append instead of overwriting
    \\  -f, --format=FORMAT       use the specified FORMAT instead of the default
    \\  -o, --output=FILE         write to FILE instead of STDERR
    \\  -p, --portability         print the three times that POSIX asks for
    \\  -q, --quiet               do not print information about abnormal program
    \\                            termination (non-zero exit codes or signals)
    \\  -v, --verbose             print all resource usage information
    \\  -h, --help                display this help and exit
    \\  -V, --version             output version information and exit
    \\
    \\In FORMAT, with \t, \n and \\ for tab, newline and backslash:
    \\  %%  a literal '%'                     %K  average total size in kB (0)
    \\  %C  command line and arguments       %k  signals delivered
    \\  %c  involuntary context switches     %M  maximum resident set size in kB
    \\  %D  average unshared data in kB (0)  %O  file system outputs
    \\  %E  elapsed time as [h:]m:s          %P  percent of CPU this job got
    \\  %e  elapsed seconds                  %p  average stack in kB (0)
    \\  %F  major page faults                %R  minor page faults
    \\  %I  file system inputs               %r  socket messages received
    \\  %S  system time in seconds           %W  swaps
    \\  %s  socket messages sent             %w  voluntary context switches
    \\  %t  average resident set in kB (0)   %X  average shared text in kB (0)
    \\  %U  user time in seconds             %x  exit status of command
    \\                                       %Z  page size in bytes
    \\The environment variable TIME, if set, is the default for FORMAT.
    \\
    \\Exit status: that of COMMAND, 128 and the number of the signal that ended it,
    \\125 if time itself fails, 126 if COMMAND cannot be run, 127 if not found.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "ztime", help, run);
}

const O = enum { append, format, output, portable, quiet, verbose, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .append, .s = 'a', .l = "append" },
    .{ .id = .format, .s = 'f', .l = "format", .arg = .required },
    .{ .id = .output, .s = 'o', .l = "output", .arg = .required },
    .{ .id = .portable, .s = 'p', .l = "portability" },
    .{ .id = .quiet, .s = 'q', .l = "quiet" },
    .{ .id = .verbose, .s = 'v', .l = "verbose" },
    .{ .id = .help, .s = 'h', .l = "help" },
    .{ .id = .version, .s = 'V', .l = "version" },
};

const usual = "%Uuser %Ssystem %Eelapsed %PCPU (%Xavgtext+%Davgdata %Mmaxresident)k\n" ++
    "%Iinputs+%Ooutputs (%Fmajor+%Rminor)pagefaults %Wswaps";
const posix = "real %e\nuser %U\nsys %S";
const long = "\tCommand being timed: \"%C\"\n\tUser time (seconds): %U\n\tSystem time (seconds): %S\n" ++
    "\tPercent of CPU this job got: %P\n\tElapsed (wall clock) time (h:mm:ss or m:ss): %E\n" ++
    "\tAverage shared text size (kbytes): %X\n\tAverage unshared data size (kbytes): %D\n" ++
    "\tAverage stack size (kbytes): %p\n\tAverage total size (kbytes): %K\n" ++
    "\tMaximum resident set size (kbytes): %M\n\tAverage resident set size (kbytes): %t\n" ++
    "\tMajor (requiring I/O) page faults: %F\n\tMinor (reclaiming a frame) page faults: %R\n" ++
    "\tVoluntary context switches: %w\n\tInvoluntary context switches: %c\n\tSwaps: %W\n" ++
    "\tFile system inputs: %I\n\tFile system outputs: %O\n\tSocket messages sent: %s\n" ++
    "\tSocket messages received: %r\n\tSignals delivered: %k\n\tPage size (bytes): %Z\n\tExit status: %x";

const failed = 125;

fn run(args: []const []const u8) u8 {
    core.write_error_status = failed;
    var format = core.getenv("TIME") orelse usual;
    var file: ?[]const u8 = null;
    var append = false;
    var quiet = false;
    var p: P = .init(args, &options);
    p.posix = true;
    p.usage_status = failed;
    while (p.next()) |o| switch (o.id) {
        .append => append = true,
        .format => format = o.value.?,
        .output => file = o.value,
        .portable => {
            format = posix;
            quiet = true;
        },
        .quiet => quiet = true,
        .verbose => format = long,
        .help => core.help(),
        .version => core.version(),
    };
    const command = p.operands.items;
    if (command.len == 0) core.usageErr(failed, "missing program to run", .{});

    // Opened first: a report that cannot be written is better known beforehand.
    var fd: sys.fd_t = 2;
    if (file) |f| fd = sys.open(f, .{ .mode = .w, .create = true, .trunc = !append, .append = append }) catch |e|
        core.dieErr(failed, e, "{f}", .{core.qf(f)});

    const start = sys.now(.mono);
    const pid = sys.fork() catch |e| core.dieErr(failed, e, "cannot fork", .{});
    if (pid == 0) {
        const e = core.proc.exec(command, core.environ);
        core.fail(e, "cannot run {s}", .{command[0]});
        sys.exit(core.proc.execStatus(e));
    }
    // These from the keyboard are for the command; its report is still wanted.
    for ([_]u8{ core.proc.sig("INT"), core.proc.sig("QUIT") }) |s| sys.onSignal(s, .ignore) catch {};
    const u = core.digest.host.waitUsage(pid) catch |e| core.dieErr(failed, e, "error waiting for child process", .{});
    const end = sys.now(.mono);

    const signal: u8 = @intCast(u.status & 0x7f);
    const status: u8 = @truncate(u.status >> 8);
    var buf: [4096]u8 = undefined;
    var w: core.Out = .init(fd, &buf);
    if (!quiet) {
        if (signal != 0) {
            w.print("Command terminated by signal {d}\n", .{signal});
        } else if (status != 0) w.print("Command exited with non-zero status {d}\n", .{status});
    }
    const ns = (end.sec - start.sec) * 1000000000 + end.nsec - @as(i64, start.nsec);
    report(&w, format, &u, @intCast(@divTrunc(@max(ns, 0), 1000)), command, status);
    w.flush();
    if (w.err) |e| core.dieErr(failed, e, "{f}", .{core.qf(file orelse "standard error")});
    if (fd != 2) sys.closeChecked(fd) catch |e| core.dieErr(failed, e, "{f}", .{core.qf(file.?)});
    return if (signal != 0) 128 + signal else status;
}

fn report(w: *core.Out, format: []const u8, u: *const core.digest.host.Usage, real: u64, command: []const []const u8, status: u8) void {
    var i: usize = 0;
    while (i < format.len) : (i += 1) {
        const c = format[i];
        if (c != '%' and c != '\\') {
            w.byte(c);
            continue;
        }
        i += 1;
        if (i == format.len) {
            w.byte('?');
            if (c == '%') return;
            w.byte('\\');
            break;
        }
        if (c == '\\') {
            switch (format[i]) {
                't' => w.byte('\t'),
                'n' => w.byte('\n'),
                '\\' => w.byte('\\'),
                else => |x| {
                    w.write("?\\");
                    w.byte(x);
                },
            }
            continue;
        }
        switch (format[i]) {
            '%' => w.byte('%'),
            'C' => for (command, 0..) |a, k| {
                if (k > 0) w.byte(' ');
                w.write(a);
            },
            'E' => {
                const s = real / 1000000;
                if (s >= 3600) {
                    w.print("{d}:{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60, s % 60 });
                } else w.print("{d}:{d:0>2}.{d:0>2}", .{ s / 60, s % 60, real / 10000 % 100 });
            },
            'e' => seconds(w, real),
            'U' => seconds(w, u.user),
            'S' => seconds(w, u.system),
            'P' => {
                if (real > 0) w.print("{d}%", .{(u.user + u.system) * 100 / real}) else w.write("?%");
            },
            // No system has kept these averages for decades.
            'D', 'K', 'p', 't', 'X' => w.byte('0'),
            'F' => w.print("{d}", .{u.major_faults}),
            'R' => w.print("{d}", .{u.minor_faults}),
            'I' => w.print("{d}", .{u.in_blocks}),
            'O' => w.print("{d}", .{u.out_blocks}),
            'M' => w.print("{d}", .{u.max_rss}),
            'W' => w.print("{d}", .{u.swaps}),
            'c' => w.print("{d}", .{u.involuntary}),
            'w' => w.print("{d}", .{u.voluntary}),
            'k' => w.print("{d}", .{u.signals}),
            'r' => w.print("{d}", .{u.received}),
            's' => w.print("{d}", .{u.sent}),
            'x' => w.print("{d}", .{status}),
            'Z' => w.print("{d}", .{sys.pageSize()}),
            else => |x| {
                w.byte('?');
                w.byte(x);
            },
        }
    }
    w.byte('\n');
}

fn seconds(w: *core.Out, us: u64) void {
    w.print("{d}.{d:0>2}", .{ us / 1000000, us / 10000 % 100 });
}
