//! zenv - run a command in a changed environment, as GNU env does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const proc = core.proc;

pub const std_options = core.std_options;

const help =
    \\Usage: zenv [OPTION]... [-] [NAME=VALUE]... [COMMAND [ARG]...]
    \\Set each NAME to VALUE in the environment and run COMMAND.
    \\
    \\  -a, --argv0=ARG      pass ARG as the zeroth argument of COMMAND
    \\  -i, --ignore-environment
    \\                       start with an empty environment
    \\  -0, --null           end each output line with NUL, not newline
    \\  -u, --unset=NAME     remove variable from the environment
    \\  -C, --chdir=DIR      change working directory to DIR
    \\  -S, --split-string=S  process and split S into separate arguments;
    \\                       used to pass multiple arguments on shebang lines
    \\      --block-signal[=SIG]    block delivery of SIG signal(s) to COMMAND
    \\      --default-signal[=SIG]  reset handling of SIG signal(s) to the default
    \\      --ignore-signal[=SIG]   set handling of SIG signal(s) to do nothing
    \\      --list-signal-handling  list non default signal handling to stderr
    \\  -v, --debug          print verbose information for each processing step
    \\      --help           display this help and exit
    \\      --version        output version information and exit
    \\
    \\A mere - implies -i.  If no COMMAND, print the resulting environment.
    \\
    \\Exit status: 125 if env itself fails; 126 if COMMAND cannot be run;
    \\127 if COMMAND cannot be found; otherwise the exit status of COMMAND.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zenv", help, run);
}

const O = enum { argv0, ignore_env, zero, unset, chdir, split, block, default, ignore, list, debug, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .argv0, .s = 'a', .l = "argv0", .arg = .required },
    .{ .id = .ignore_env, .s = 'i', .l = "ignore-environment" },
    .{ .id = .zero, .s = '0', .l = "null" },
    .{ .id = .unset, .s = 'u', .l = "unset", .arg = .required },
    .{ .id = .chdir, .s = 'C', .l = "chdir", .arg = .required },
    .{ .id = .split, .s = 'S', .l = "split-string", .arg = .required },
    .{ .id = .block, .l = "block-signal", .arg = .optional },
    .{ .id = .default, .l = "default-signal", .arg = .optional },
    .{ .id = .ignore, .l = "ignore-signal", .arg = .optional },
    .{ .id = .list, .l = "list-signal-handling" },
    .{ .id = .debug, .s = 'v', .l = "debug" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const failed = 125;

const Handling = enum { keep, default, ignore };
var handling: [65]Handling = @splat(.keep);
var blocked: [65]bool = @splat(false);
/// Set when the signal came from a list naming it, so a failure is an error.
var explicit: [65]bool = @splat(false);
var debug = false;

var vars: std.ArrayListUnmanaged(?[*:0]const u8) = .empty;

fn trace(comptime fmt: []const u8, args: anytype) void {
    if (debug) core.errOut().print(fmt ++ "\n", args);
}

fn run(args: []const []const u8) u8 {
    var clear = false;
    var zero = false;
    var list = false;
    var dir: ?[]const u8 = null;
    var argv0: ?[]const u8 = null;
    var unset: std.ArrayListUnmanaged([]const u8) = .empty;
    core.write_error_status = failed;

    var p: P = .init(args, &options);
    p.posix = true;
    p.usage_status = failed;
    while (p.next()) |o| switch (o.id) {
        .argv0 => argv0 = o.value,
        .ignore_env => clear = true,
        .zero => zero = true,
        .unset => unset.append(core.arena, o.value.?) catch core.oom(),
        .chdir => dir = o.value,
        .split => {
            // The pieces take the place of -S and may themselves hold options.
            const words = split(o.value.?);
            if (debug and words.len > 0) {
                trace("split -S:  {f}", .{core.q(o.value.?)});
                for (words, 0..) |w, k| trace("{s}{f}", .{ if (k == 0) " into:    " else "     &    ", core.q(w) });
            }
            p.args = std.mem.concat(core.arena, []const u8, &.{ words, p.args[p.i..] }) catch core.oom();
            p.i = 0;
        },
        .block => signals(o.value, null),
        .default => signals(o.value, .default),
        .ignore => signals(o.value, .ignore),
        .list => list = true,
        .debug => debug = true,
        .help => core.help(),
        .version => core.version(),
    };
    var rest: []const []const u8 = p.operands.items;
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "-")) {
        clear = true;
        rest = rest[1..];
    }

    if (clear) {
        trace("cleaning environ", .{});
    } else {
        for (core.environ) |e| vars.append(core.arena, e.?) catch core.oom();
        for (unset.items) |n| {
            if (n.len == 0 or std.mem.indexOfScalar(u8, n, '=') != null)
                core.dieErr(failed, error.EINVAL, "cannot unset {f}", .{core.qa(n)});
            trace("unset:    {s}", .{n});
            var i: usize = 0;
            while (i < vars.items.len) {
                if (isVar(vars.items[i].?, n)) _ = vars.orderedRemove(i) else i += 1;
            }
        }
    }
    while (rest.len > 0) : (rest = rest[1..]) {
        const eq = std.mem.indexOfScalar(u8, rest[0], '=') orelse break;
        trace("setenv:   {s}", .{rest[0]});
        const v = core.dupeZ(rest[0]);
        for (vars.items) |*e| {
            if (isVar(e.*.?, rest[0][0..eq])) {
                e.* = v;
                break;
            }
        } else vars.append(core.arena, v) catch core.oom();
    }

    const env = vars.toOwnedSliceSentinel(core.arena, null) catch core.oom();
    if (rest.len == 0) {
        if (dir != null) core.usageErr(failed, "must specify command with --chdir (-C)", .{});
        if (argv0 != null) core.usageErr(failed, "must specify command with --argv0 (-a)", .{});
        for (env) |e| {
            core.out.write(std.mem.span(e.?));
            core.out.byte(if (zero) 0 else '\n');
        }
        return 0;
    }
    if (zero) core.usageErr(failed, "cannot specify --null (-0) with command", .{});

    for (1..proc.max_signal + 1) |s| {
        if (handling[s] != .keep) sys.onSignal(@intCast(s), if (handling[s] == .ignore) .ignore else .default) catch |e| {
            if (explicit[s]) core.dieErr(failed, e, "failed to set signal action for signal {d}", .{s});
        };
        if (blocked[s]) sys.maskSignal(@intCast(s), true);
    }
    if (list) for (1..proc.max_signal + 1) |s| if (sys.isIgnored(@intCast(s))) {
        core.errOut().print("{s: <10} ({d: >2}): IGNORE\n", .{ proc.signalName(@intCast(s)) orelse "RT", s });
    };
    if (dir) |d| {
        trace("chdir:    {f}", .{core.qa(d)});
        sys.chdir(d) catch |e| core.dieErr(failed, e, "cannot change directory to {f}", .{core.qa(d)});
    }

    const argv = core.arena.allocSentinel(?[*:0]const u8, rest.len, null) catch core.oom();
    for (rest, argv) |a, *q| q.* = core.dupeZ(a);
    if (argv0) |a| argv[0] = core.dupeZ(a);
    if (debug) {
        if (argv0) |a| trace("argv0:     {f}", .{core.q(a)});
        trace("executing: {s}", .{rest[0]});
        for (argv, 0..) |a, k| trace("   arg[{d}]= {f}", .{ k, core.q(std.mem.span(a.?)) });
    }
    core.out.flush();
    var path: []const u8 = "/bin:/usr/bin";
    for (env) |e| if (isVar(e.?, "PATH")) {
        path = std.mem.span(e.?)[5..];
    };
    const e = proc.execPath(rest[0], argv, env, path);
    core.fail(e, "{f}", .{core.qa(rest[0])});
    if (e == error.ENOENT and std.mem.indexOfAny(u8, rest[0], " \t\n") != null)
        core.warn("use -[v]S to pass options in shebang lines", .{});
    return proc.execStatus(e);
}

fn isVar(e: [*:0]const u8, name: []const u8) bool {
    const s = std.mem.span(e);
    return s.len > name.len and s[name.len] == '=' and std.mem.startsWith(u8, s, name);
}

/// Record a --*-signal option. Without a list it applies to every signal; null
/// for `h` means block.
fn signals(names: ?[]const u8, h: ?Handling) void {
    const v = names orelse {
        for (1..proc.max_signal + 1) |s| {
            if (h) |x| handling[s] = x else blocked[s] = true;
        }
        return;
    };
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |n| {
        const s = proc.parseSignal(n) orelse core.usageErr(failed, "{f}: invalid signal", .{core.q(n)});
        if (s == 0) core.usageErr(failed, "{f}: invalid signal", .{core.q(n)});
        explicit[s] = true;
        if (h) |x| handling[s] = x else blocked[s] = true;
    }
}

/// Split the argument of -S into words by env's own quoting rules.
fn split(s: []const u8) []const []const u8 {
    var words: std.ArrayListUnmanaged([]const u8) = .empty;
    var w: std.ArrayListUnmanaged(u8) = .empty;
    var in_word = false;
    var dq = false;
    var sq = false;
    const S = struct {
        fn end(ws: *std.ArrayListUnmanaged([]const u8), word: *std.ArrayListUnmanaged(u8), in: *bool) void {
            if (!in.*) return;
            ws.append(core.arena, word.toOwnedSlice(core.arena) catch core.oom()) catch core.oom();
            in.* = false;
        }
        fn add(word: *std.ArrayListUnmanaged(u8), in: *bool, t: []const u8) void {
            word.appendSlice(core.arena, t) catch core.oom();
            in.* = true;
        }
    };
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        switch (c) {
            '\'' => if (!dq) {
                sq = !sq;
                in_word = true;
                continue;
            },
            '"' => if (!sq) {
                dq = !dq;
                in_word = true;
                continue;
            },
            ' ', '\t', '\n', 0x0b, 0x0c, '\r' => if (!sq and !dq) {
                S.end(&words, &w, &in_word);
                continue;
            },
            '#' => if (!in_word and !sq and !dq) break,
            '\\' => {
                const n: u8 = if (i + 1 < s.len) s[i + 1] else 0;
                if (sq and n != '\\' and n != '\'') {
                    S.add(&w, &in_word, "\\");
                    continue;
                }
                i += 1;
                switch (n) {
                    '"', '#', '$', '\'', '\\' => S.add(&w, &in_word, s[i .. i + 1]),
                    '_' => if (dq) S.add(&w, &in_word, " ") else S.end(&words, &w, &in_word),
                    'c' => {
                        if (dq) core.die(failed, "'\\c' must not appear in double-quoted -S string", .{});
                        break;
                    },
                    'f' => S.add(&w, &in_word, "\x0c"),
                    'n' => S.add(&w, &in_word, "\n"),
                    'r' => S.add(&w, &in_word, "\r"),
                    't' => S.add(&w, &in_word, "\t"),
                    'v' => S.add(&w, &in_word, "\x0b"),
                    0 => core.die(failed, "invalid backslash at end of string in -S", .{}),
                    else => core.die(failed, "invalid sequence '\\{c}' in -S", .{n}),
                }
                continue;
            },
            '$' => if (!sq) {
                const e = if (i + 1 < s.len and s[i + 1] == '{') std.mem.indexOfScalarPos(u8, s, i, '}') else null;
                const name = if (e) |k| s[i + 2 .. k] else "";
                var good = name.len > 0 and !std.ascii.isDigit(name[0]);
                for (name) |x| if (!std.ascii.isAlphanumeric(x) and x != '_') {
                    good = false;
                };
                if (!good) core.die(failed, "only ${{VARNAME}} expansion is supported, error at: {s}", .{s[i..]});
                i = e.?;
                if (core.getenv(name)) |v| S.add(&w, &in_word, v);
                continue;
            },
            else => {},
        }
        S.add(&w, &in_word, s[i .. i + 1]);
    }
    if (sq or dq) core.die(failed, "no terminating quote in -S string", .{});
    S.end(&words, &w, &in_word);
    return words.items;
}
