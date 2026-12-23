//! zbench - run commands many times and compare how long they take.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const out = core.out;
const host = core.digest.host;

pub const std_options = core.std_options;

const help =
    \\Usage: zbench [OPTION]... COMMAND...
    \\Run each COMMAND many times and show how long it takes.
    \\
    \\  -r, --runs=NUM              measured runs of each command (10)
    \\  -w, --warmup=NUM            runs before those, not measured (3)
    \\  -n, --name=NAME             show the next COMMAND as NAME
    \\  -p, --prepare=CMD           run CMD before each run, not measured
    \\  -c, --cleanup=CMD           run CMD after each run, not measured
    \\  -S, --shell=SHELL           run commands with SHELL -c (/bin/sh)
    \\  -i, --ignore-failure        go on when a command fails
    \\  -u, --time-unit=UNIT        show times in s, ms, us or ns
    \\      --show-output           do not discard what the commands write
    \\      --export-json=FILE      also write the results, with every time, to FILE
    \\      --export-markdown=FILE  also write a table of the results to FILE
    \\  -h, --help                  display this help and exit
    \\      --version               output version information and exit
    \\
    \\FILE can be - for standard output. Commands read from /dev/null. Times include
    \\starting the shell, usually about a millisecond, which matters for very short
    \\commands.
    \\
    \\Exit status is 1 if a command fails, unless -i is given.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zbench", help, run);
}

const O = enum { runs, warmup, name, prepare, cleanup, shell, ignore, unit, show, json, markdown, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .runs, .s = 'r', .l = "runs", .arg = .required },
    .{ .id = .warmup, .s = 'w', .l = "warmup", .arg = .required },
    .{ .id = .name, .s = 'n', .l = "name", .arg = .required },
    .{ .id = .prepare, .s = 'p', .l = "prepare", .arg = .required },
    .{ .id = .cleanup, .s = 'c', .l = "cleanup", .arg = .required },
    .{ .id = .shell, .s = 'S', .l = "shell", .arg = .required },
    .{ .id = .ignore, .s = 'i', .l = "ignore-failure" },
    .{ .id = .unit, .s = 'u', .l = "time-unit", .arg = .required },
    .{ .id = .show, .l = "show-output" },
    .{ .id = .json, .l = "export-json", .arg = .required },
    .{ .id = .markdown, .l = "export-markdown", .arg = .required },
    .{ .id = .help, .s = 'h', .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Unit = enum { s, ms, us, ns };

var shell: []const u8 = "/bin/sh";
var show = false;
var unit: ?Unit = null;

const Command = struct {
    text: []const u8,
    name: []const u8,
    /// Seconds, in the order of the runs.
    times: []f64,
    codes: []u8,
    /// Seconds of processor time of all measured runs.
    user: f64 = 0,
    system: f64 = 0,
    sum: Summary = undefined,
};

fn run(args: []const []const u8) u8 {
    var runs: usize = 10;
    var warmup: usize = 3;
    var prepare: ?[]const u8 = null;
    var cleanup: ?[]const u8 = null;
    var ignore = false;
    var json: ?[]const u8 = null;
    var markdown: ?[]const u8 = null;
    var names: std.AutoHashMapUnmanaged(usize, []const u8) = .empty;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .runs => runs = number(o.value.?, 1),
        .warmup => warmup = number(o.value.?, 0),
        .name => names.put(core.arena, p.operands.items.len, o.value.?) catch core.oom(),
        .prepare => prepare = o.value,
        .cleanup => cleanup = o.value,
        .shell => shell = o.value.?,
        .ignore => ignore = true,
        .unit => unit = std.meta.stringToEnum(Unit, o.value.?) orelse
            core.usageErr(1, "invalid unit {f}", .{core.q(o.value.?)}),
        .show => show = true,
        .json => json = o.value,
        .markdown => markdown = o.value,
        .help => core.help(),
        .version => core.version(),
    };
    const texts = p.operands.items;
    if (texts.len == 0) core.usageErr(1, "missing command", .{});
    if (names.contains(texts.len)) core.usageErr(1, "a name without a command after it", .{});

    // Opened first: results that cannot be kept are better known beforehand. What a
    // file holds stays until there are results.
    const json_fd = create(json);
    const markdown_fd = create(markdown);

    var ok = true;
    const commands = core.alloc(Command, texts.len);
    for (commands, texts, 0..) |*c, text, i| {
        c.* = .{ .text = text, .name = names.get(i) orelse text, .times = core.alloc(f64, runs), .codes = core.alloc(u8, runs) };
        if (i > 0) out.byte('\n');
        out.print("{s}\n", .{c.name});
        out.flush();
        for (0..warmup + runs) |k| {
            progress(k, warmup, runs);
            if (prepare) |x| aside(x, "prepare");
            const r = once(c.text, show);
            if (cleanup) |x| aside(x, "cleanup");
            if (r.code != 0 and !ignore) {
                clearProgress();
                core.warn("{f} failed with status {d}; use -i to go on", .{ core.q(c.text), r.code });
                return 1;
            }
            if (k < warmup) continue;
            c.times[k - warmup] = r.time;
            c.codes[k - warmup] = r.code;
            c.user += r.user;
            c.system += r.system;
        }
        clearProgress();
        c.sum = summary(c.times);
        result(c);
        out.flush();
    }
    if (commands.len > 1) compare(commands);

    if (json_fd) |fd| ok = keep(fd, json.?, commands, writeJson) and ok;
    if (markdown_fd) |fd| ok = keep(fd, markdown.?, commands, writeMarkdown) and ok;
    return @intFromBool(!ok);
}

fn number(s: []const u8, min: usize) usize {
    const n = std.fmt.parseInt(u31, s, 10) catch 0;
    const digits = std.mem.indexOfNone(u8, s, "0123456789") == null and s.len > 0;
    if (!digits or n < min or (n == 0 and std.mem.trim(u8, s, "0").len > 0)) core.usageErr(1, "invalid number of runs: {f}", .{core.q(s)});
    return n;
}

// ── Running ─────────────────────────────────────────────────────────────────

const Run = struct { time: f64, user: f64, system: f64, code: u8 };

fn once(text: []const u8, visible: bool) Run {
    const start = sys.now(.mono);
    const pid = sys.fork() catch |e| core.dieErr(1, e, "cannot fork", .{});
    if (pid == 0) {
        const in = sys.open("/dev/null", .{ .mode = .rw }) catch sys.exit(126);
        sys.dup2(in, 0) catch sys.exit(126);
        if (!visible) for ([_]sys.fd_t{ 1, 2 }) |fd| sys.dup2(in, fd) catch sys.exit(126);
        sys.exit(core.proc.execStatus(core.proc.exec(&.{ shell, "-c", text }, core.environ)));
    }
    const u = host.waitUsage(pid) catch |e| core.dieErr(1, e, "error waiting for child process", .{});
    const end = sys.now(.mono);
    const ns = (end.sec - start.sec) * 1000000000 + end.nsec - @as(i64, start.nsec);
    const signal: u8 = @intCast(u.status & 0x7f);
    // Stopping zbench from the keyboard reaches the command first.
    if (signal == core.proc.sig("INT") or signal == core.proc.sig("QUIT")) {
        clearProgress();
        sys.exit(128 + signal);
    }
    return .{
        .time = @as(f64, @floatFromInt(ns)) / 1e9,
        .user = @as(f64, @floatFromInt(u.user)) / 1e6,
        .system = @as(f64, @floatFromInt(u.system)) / 1e6,
        .code = if (signal != 0) 128 + signal else @truncate(u.status >> 8),
    };
}

fn aside(text: []const u8, comptime what: []const u8) void {
    const r = once(text, show);
    if (r.code == 0) return;
    clearProgress();
    core.die(1, "the " ++ what ++ " command {f} failed with status {d}", .{ core.q(text), r.code });
}

fn progress(k: usize, warmup: usize, runs: usize) void {
    if (show or !sys.isatty(2)) return;
    const w = core.errOut();
    if (k < warmup) w.print("\r\x1b[K  warming up {d}/{d}", .{ k + 1, warmup }) else w.print("\r\x1b[K  run {d}/{d}", .{ k - warmup + 1, runs });
    w.flush();
}

fn clearProgress() void {
    if (show or !sys.isatty(2)) return;
    core.errOut().write("\r\x1b[K");
    core.errOut().flush();
}

// ── Results ─────────────────────────────────────────────────────────────────

const Summary = struct { mean: f64, deviation: f64, median: f64, min: f64, max: f64 };

/// The deviation is that of a sample: divided by one less than the number of times.
fn summary(times: []const f64) Summary {
    const sorted = core.alloc(f64, times.len);
    @memcpy(sorted, times);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    const n: f64 = @floatFromInt(sorted.len);
    var total: f64 = 0;
    for (sorted) |x| total += x;
    const mean = total / n;
    var squares: f64 = 0;
    for (sorted) |x| squares += (x - mean) * (x - mean);
    const half = sorted.len / 2;
    return .{
        .mean = mean,
        .deviation = if (sorted.len > 1) @sqrt(squares / (n - 1)) else 0,
        .median = if (sorted.len % 2 == 1) sorted[half] else (sorted[half - 1] + sorted[half]) / 2,
        .min = sorted[0],
        .max = sorted[sorted.len - 1],
    };
}

const Time = struct {
    seconds: f64,
    unit: Unit,

    pub fn format(t: Time, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (t.unit) {
            .s => try w.print("{d:.3} s", .{t.seconds}),
            .ms => try w.print("{d:.3} ms", .{t.seconds * 1e3}),
            .us => try w.print("{d:.1} us", .{t.seconds * 1e6}),
            .ns => try w.print("{d:.0} ns", .{t.seconds * 1e9}),
        }
    }
};

fn unitFor(seconds: f64) Unit {
    return unit orelse if (seconds >= 1) .s else if (seconds >= 1e-3) .ms else .us;
}

fn result(c: *const Command) void {
    const s = c.sum;
    const u = unitFor(s.mean);
    const n: f64 = @floatFromInt(c.times.len);
    out.print("  mean    {f} +- {f}\n", .{ Time{ .seconds = s.mean, .unit = u }, Time{ .seconds = s.deviation, .unit = u } });
    out.print("  median  {f}\n", .{Time{ .seconds = s.median, .unit = u }});
    out.print("  range   {f} to {f}\n", .{ Time{ .seconds = s.min, .unit = u }, Time{ .seconds = s.max, .unit = u } });
    out.print("  cpu     {f} user, {f} system\n", .{ Time{ .seconds = c.user / n, .unit = u }, Time{ .seconds = c.system / n, .unit = u } });
    out.print("  runs    {d}\n", .{c.times.len});
    var bad: usize = 0;
    for (c.codes) |x| bad += @intFromBool(x != 0);
    if (bad > 0) out.print("  failed  {d}\n", .{bad});
}

fn fastest(commands: []const Command) usize {
    var best: usize = 0;
    for (commands, 0..) |c, i| {
        if (c.sum.mean < commands[best].sum.mean) best = i;
    }
    return best;
}

fn compare(commands: []const Command) void {
    const best = fastest(commands);
    out.print("\n{s}\nis the fastest:\n", .{commands[best].name});
    for (commands, 0..) |c, i| {
        if (i != best) out.print("  {d:.2} times as fast as {s}\n", .{ c.sum.mean / commands[best].sum.mean, c.name });
    }
}

// ── Files ───────────────────────────────────────────────────────────────────

fn create(path: ?[]const u8) ?sys.fd_t {
    const f = path orelse return null;
    if (std.mem.eql(u8, f, "-")) return 1;
    return sys.open(f, .{ .mode = .w, .create = true }) catch |e| core.dieErr(1, e, "{f}", .{core.qf(f)});
}

fn keep(fd: sys.fd_t, path: []const u8, commands: []const Command, write: *const fn (*core.Out, []const Command) void) bool {
    if (fd == 1) {
        out.byte('\n');
        write(out, commands);
        return true;
    }
    var b: [4096]u8 = undefined;
    var w: core.Out = .init(fd, &b);
    if (sys.fstat(fd)) |st| {
        if (st.isReg()) sys.truncate(fd, 0) catch |e| core.dieErr(1, e, "{f}", .{core.qf(path)});
    } else |_| {}
    write(&w, commands);
    w.flush();
    if (w.err) |e| {
        sys.close(fd);
        core.fail(e, "{f}", .{core.qf(path)});
        return false;
    }
    sys.closeChecked(fd) catch |e| {
        core.fail(e, "{f}", .{core.qf(path)});
        return false;
    };
    return true;
}

/// The fields and units of hyperfine's file.
fn writeJson(w: *core.Out, commands: []const Command) void {
    w.write("{\n  \"results\": [");
    for (commands, 0..) |c, i| {
        const n: f64 = @floatFromInt(c.times.len);
        w.write(if (i > 0) ",\n    {\n      \"command\": " else "\n    {\n      \"command\": ");
        jsonString(w, c.name);
        w.print(",\n      \"mean\": {d},\n      \"stddev\": ", .{c.sum.mean});
        if (c.times.len > 1) w.print("{d}", .{c.sum.deviation}) else w.write("null");
        w.print(",\n      \"median\": {d},\n      \"user\": {d},\n      \"system\": {d},\n      \"min\": {d},\n      \"max\": {d},\n      \"runs\": {d},\n      \"times\": [", .{
            c.sum.median, c.user / n, c.system / n, c.sum.min, c.sum.max, c.times.len,
        });
        for (c.times, 0..) |t, k| w.print("{s}{d}", .{ if (k > 0) ", " else "", t });
        w.write("],\n      \"exit_codes\": [");
        for (c.codes, 0..) |x, k| w.print("{s}{d}", .{ if (k > 0) ", " else "", x });
        w.write("]\n    }");
    }
    w.write("\n  ]\n}\n");
}

fn jsonString(w: *core.Out, s: []const u8) void {
    w.byte('"');
    var i: usize = 0;
    while (i < s.len) {
        const c = core.text.decode(s[i..]) orelse {
            w.write("\u{fffd}");
            i += 1;
            continue;
        };
        switch (s[i]) {
            '"', '\\' => |x| {
                w.byte('\\');
                w.byte(x);
            },
            0...0x1f, 0x7f => |x| w.print("\\u{x:0>4}", .{x}),
            else => w.write(s[i..][0..c.len]),
        }
        i += c.len;
    }
    w.byte('"');
}

fn writeMarkdown(w: *core.Out, commands: []const Command) void {
    const best = commands[fastest(commands)].sum.mean;
    const u = unitFor(best);
    w.write("| Command | Mean | Min | Max | Relative |\n|:---|---:|---:|---:|---:|\n");
    for (commands) |c| {
        w.write("| `");
        for (c.name) |x| switch (x) {
            '|' => w.write("\\|"),
            '\n' => w.byte(' '),
            else => w.byte(x),
        };
        w.print("` | {f} +- {f} | {f} | {f} | {d:.2} |\n", .{
            Time{ .seconds = c.sum.mean, .unit = u }, Time{ .seconds = c.sum.deviation, .unit = u },
            Time{ .seconds = c.sum.min, .unit = u },  Time{ .seconds = c.sum.max, .unit = u },
            c.sum.mean / best,
        });
    }
}
