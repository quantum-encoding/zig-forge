//! ztee - copy standard input to files and to standard output, as GNU tee does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: ztee [OPTION]... [FILE]...
    \\Copy standard input to each FILE, and also to standard output.
    \\
    \\  -a, --append              append to the given FILEs, do not overwrite
    \\  -i, --ignore-interrupts   ignore interrupt signals
    \\  -p                        the same as --output-error=warn-nopipe
    \\      --output-error[=MODE] what to do on a write error; see below
    \\      --help                display this help and exit
    \\      --version             output version information and exit
    \\
    \\MODE is one of:
    \\  warn           report errors writing to any output
    \\  warn-nopipe    report errors writing to any output that is not a pipe
    \\  exit           stop on an error writing to any output
    \\  exit-nopipe    stop on an error writing to any output that is not a pipe
    \\
    \\Without --output-error, stop at once when writing to a pipe nobody reads, and
    \\report errors on other outputs. An output that failed gets nothing more; the
    \\others are still written.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "ztee", help, run);
}

const O = enum { append, ignore, p, output_error, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .append, .s = 'a', .l = "append" },
    .{ .id = .ignore, .s = 'i', .l = "ignore-interrupts" },
    .{ .id = .p, .s = 'p' },
    .{ .id = .output_error, .l = "output-error", .arg = .optional },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const OnError = enum {
    /// A broken pipe ends the program through its signal.
    signal,
    warn,
    warn_nopipe,
    exit,
    exit_nopipe,

    fn stops(m: OnError) bool {
        return m == .exit or m == .exit_nopipe;
    }
};

const SIGINT = 2;
const SIGPIPE = 13;

const Output = struct { fd: ?sys.fd_t, name: []const u8 };

var mode: OnError = .signal;
var status: u8 = 0;
var buf: [131072]u8 = undefined;

fn run(args: []const []const u8) u8 {
    var append = false;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .append => append = true,
        .ignore => sys.onSignal(SIGINT, .ignore) catch |e| core.dieErr(1, e, "cannot ignore interrupts", .{}),
        .p, .output_error => mode = if (o.value) |v| core.opts.choice(OnError, "--output-error", v, &.{
            .{ "warn", .warn }, .{ "warn-nopipe", .warn_nopipe }, .{ "exit", .exit }, .{ "exit-nopipe", .exit_nopipe },
        }, 1) else .warn_nopipe,
        .help => core.help(),
        .version => core.version(),
    };
    if (mode != .signal) sys.onSignal(SIGPIPE, .ignore) catch |e| core.dieErr(1, e, "cannot ignore broken pipes", .{});

    const names = p.operands.items;
    const outputs = core.alloc(Output, names.len + 1);
    outputs[0] = .{ .fd = 1, .name = "standard output" };
    var left = outputs.len;
    for (names, outputs[1..]) |name, *o| {
        o.* = .{ .fd = null, .name = name };
        o.fd = sys.open(name, .{ .mode = .w, .create = true, .append = append, .trunc = !append }) catch |e| {
            problem(e, name);
            left -= 1;
            continue;
        };
    }

    const polls = core.alloc(sys.Poll, outputs.len + 1);
    while (left > 0) {
        if (mode == .warn_nopipe) {
            waitForInput(outputs, polls, &left);
            if (left == 0) break;
        }
        const n = sys.read(0, &buf) catch |e| {
            core.fail(e, "read error", .{});
            status = 1;
            break;
        };
        if (n == 0) break;
        for (outputs) |*o| {
            const fd = o.fd orelse continue;
            sys.writeAll(fd, buf[0..n]) catch |e| {
                if (e != error.EPIPE or mode == .exit or mode == .warn) problem(e, o.name);
                o.fd = null;
                left -= 1;
            };
        }
    }
    for (outputs) |o| if (o.fd) |fd| sys.closeChecked(fd) catch |e| problem(e, o.name);
    return status;
}

/// Wait for input, and meanwhile let go of pipes that lose their reader, so that the
/// program ends with the last of them even if no more input comes.
fn waitForInput(outputs: []Output, polls: []sys.Poll, left: *usize) void {
    polls[0] = .{ .fd = 0, .want = .{ .in = true } };
    for (outputs, polls[1..]) |o, *p| p.* = .{ .fd = o.fd orelse -1, .want = .{ .band = true } };
    while (left.* > 0) {
        _ = sys.poll(polls, null) catch |e| if (e == error.EINTR) continue else return;
        for (outputs, polls[1..]) |*o, *p| {
            // Some systems cannot poll everything; writing will tell then.
            if (p.got.invalid) p.fd = -1;
            if (p.fd < 0 or !(p.got.err or p.got.hup)) continue;
            p.fd = -1;
            o.fd = null;
            left.* -= 1;
        }
        if (@as(u16, @bitCast(polls[0].got)) != 0) return;
    }
}

/// Report a failed output, and stop here in the modes that ask for it.
fn problem(e: sys.Error, name: []const u8) void {
    core.fail(e, "{f}", .{core.qf(name)});
    status = 1;
    if (mode.stops()) core.exit(1);
}
