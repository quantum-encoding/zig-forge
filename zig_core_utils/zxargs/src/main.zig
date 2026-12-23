//! zxargs - build and run command lines from standard input, as GNU xargs does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zxargs [OPTION]... COMMAND [INITIAL-ARGS]...
    \\Run COMMAND with arguments INITIAL-ARGS and more arguments read from input.
    \\
    \\  -0, --null                   items are separated by a null, not whitespace;
    \\                                 disables quote and backslash processing
    \\  -a, --arg-file=FILE          read arguments from FILE, not standard input
    \\  -d, --delimiter=CHARACTER    items in input stream are separated by CHARACTER;
    \\                                 disables quote and backslash processing
    \\  -E END, -e[END], --eof[=END]  set logical EOF string
    \\  -I R, -i[R], --replace[=R]   replace R in INITIAL-ARGS with whole lines read
    \\                                 from standard input, one command for each
    \\  -L, -l, --max-lines=N        use at most N non-blank input lines per command
    \\  -n, --max-args=N             use at most N arguments per command line
    \\  -o, --open-tty               reopen stdin as /dev/tty in the child process
    \\  -P, --max-procs=N            run at most N processes at a time
    \\  -p, --interactive            prompt before running commands
    \\      --process-slot-var=VAR   set environment variable VAR in child processes
    \\  -r, --no-run-if-empty        if there are no arguments, do not run COMMAND
    \\  -s, --max-chars=N            limit length of command line to N
    \\      --show-limits            show limits on command-line length
    \\  -t, --verbose                print commands before executing them
    \\  -x, --exit                   exit if the size (see -s) is exceeded
    \\      --help                   display this help and exit
    \\      --version                output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zxargs", help, run);
}

const O = enum { null, file, delimiter, eof, eof_opt, replace, replace_opt, lines, lines_opt, args, tty, procs, ask, slot, no_empty, chars, limits, trace, exit, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .null, .s = '0', .l = "null" },
    .{ .id = .file, .s = 'a', .l = "arg-file", .arg = .required },
    .{ .id = .delimiter, .s = 'd', .l = "delimiter", .arg = .required },
    .{ .id = .eof, .s = 'E', .arg = .required },
    .{ .id = .eof_opt, .s = 'e', .l = "eof", .arg = .optional },
    .{ .id = .replace, .s = 'I', .arg = .required },
    .{ .id = .replace_opt, .s = 'i', .l = "replace", .arg = .optional },
    .{ .id = .lines, .s = 'L', .arg = .required },
    .{ .id = .lines_opt, .s = 'l', .l = "max-lines", .arg = .optional },
    .{ .id = .args, .s = 'n', .l = "max-args", .arg = .required },
    .{ .id = .tty, .s = 'o', .l = "open-tty" },
    .{ .id = .procs, .s = 'P', .l = "max-procs", .arg = .required },
    .{ .id = .ask, .s = 'p', .l = "interactive" },
    .{ .id = .slot, .l = "process-slot-var", .arg = .required },
    .{ .id = .no_empty, .s = 'r', .l = "no-run-if-empty" },
    .{ .id = .chars, .s = 's', .l = "max-chars", .arg = .required },
    .{ .id = .limits, .l = "show-limits" },
    .{ .id = .trace, .s = 't', .l = "verbose" },
    .{ .id = .exit, .s = 'x', .l = "exit" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

/// Space Linux and macOS certainly allow for arguments and environment together,
/// less the 2 KiB POSIX asks to leave free.
const system_limit = if (sys.is_linux) 2 * 1024 * 1024 - 2048 else 1024 * 1024 - 2048;

var delim: ?u8 = null;
var eof: ?[]const u8 = null;
var replace: ?[]const u8 = null;
var max_lines: usize = 0;
var max_args: usize = 0;
var max_procs: usize = 1;
var limit: usize = 128 * 1024;
var strict = false;
var trace = false;
var asks = false;
var reopen = false;
var slot_var: ?[]const u8 = null;
var input: sys.fd_t = 0;

var command: []const []const u8 = &.{"echo"};
/// Bytes the fixed arguments take, with their terminators.
var base: usize = 0;
var status: u8 = 0;
/// Running children by slot; 0 marks a free one.
var running: std.ArrayListUnmanaged(sys.pid_t) = .empty;
var active: usize = 0;

/// Arguments waiting for a command, in memory reused from one command to the next.
var mem: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
var waiting: std.ArrayListUnmanaged([]const u8) = .empty;
var size: usize = 0;
var lines: usize = 0;

fn number(o: P.Item, letter: u8, least: usize) usize {
    const v = o.value.?;
    const n = std.fmt.parseInt(isize, v, 10) catch core.usageErr(1, "invalid number \"{s}\" for -{c} option", .{ v, letter });
    if (n < @as(isize, @intCast(least))) core.usageErr(1, "value {s} for -{c} option should be >= {d}", .{ v, letter, least });
    return @intCast(n);
}

fn override(old: []const u8, new: []const u8) void {
    core.warn("warning: options {s} and {s} are mutually exclusive, ignoring previous {s} value", .{ old, new, old });
}

fn delimiterOf(s: []const u8) u8 {
    if (s.len == 1) return s[0];
    if (s.len >= 2 and s[0] == '\\') {
        if (s.len == 2) switch (s[1]) {
            'a' => return 7,
            'b' => return 8,
            'f' => return 12,
            'n' => return '\n',
            'r' => return '\r',
            't' => return '\t',
            'v' => return 11,
            '\\' => return '\\',
            '0' => return 0,
            else => {},
        };
        const hex = s[1] == 'x';
        if (std.fmt.parseInt(u8, s[if (hex) 2 else 1..], if (hex) 16 else 8)) |v| return v else |_| {}
        core.die(1, "Invalid escape sequence {s} in input delimiter specification.", .{s});
    }
    core.die(1, "Invalid input delimiter specification {s}: the delimiter must be either a single character or an escape sequence starting with \\.", .{s});
}

fn run(args: []const []const u8) u8 {
    var skip_empty = false;
    var limits = false;
    var chars_given = false;
    var p: P = .init(args, &options);
    p.posix = true;
    while (p.next()) |o| switch (o.id) {
        .null => delim = 0,
        .file => {
            input = sys.open(o.value.?, .{}) catch |e| core.dieErr(1, e, "Cannot open input file {f}", .{core.qa(o.value.?)});
        },
        .delimiter => delim = delimiterOf(o.value.?),
        .eof, .eof_opt => eof = if (o.value) |v| (if (v.len > 0) v else null) else null,
        .replace, .replace_opt => {
            replace = o.value orelse "{}";
            if (max_args > 0) override("--max-args", "--replace/-I/-i");
            if (max_lines > 0) override("--max-lines", "--replace/-I/-i");
            max_args = 0;
            max_lines = 0;
        },
        .lines, .lines_opt => {
            max_lines = if (o.value != null) number(o, 'L', 1) else 1;
            if (max_args > 0) override("--max-args", "-L");
            if (replace != null) override("--replace", "-L");
            max_args = 0;
            replace = null;
        },
        .args => {
            max_args = number(o, 'n', 1);
            if (max_lines > 0) override("--max-lines", "--max-args/-n");
            max_lines = 0;
            // "-n 1" after -I changes nothing and is let through.
            if (replace != null and max_args != 1) {
                override("--replace", "--max-args/-n");
                replace = null;
            } else if (replace != null) max_args = 0;
        },
        .tty => reopen = true,
        .procs => max_procs = number(o, 'P', 0),
        .ask => {
            asks = true;
            trace = true;
        },
        .slot => {
            if (std.mem.indexOfScalar(u8, o.value.?, '=') != null) core.die(1, "option --process-slot-var may not be set to a value which includes '='", .{});
            slot_var = o.value;
        },
        .no_empty => skip_empty = true,
        .chars => {
            limit = number(o, 's', 1);
            chars_given = true;
        },
        .limits => limits = true,
        .trace => trace = true,
        .exit => strict = true,
        .help => core.help(),
        .version => core.version(),
    };
    if (max_procs == 0) max_procs = std.math.maxInt(u31);
    if (p.operands.items.len > 0) command = p.operands.items;
    for (command) |c| base += c.len + 1;
    if (replace != null or max_lines > 0) strict = true;

    var env: usize = 0;
    for (core.environ) |e| env += std.mem.span(e.?).len + 1;
    const most = @max(system_limit -| env, 4096);
    if (limits) {
        const e = core.errOut();
        e.print("Your environment variables take up {d} bytes\n", .{env});
        e.print("POSIX upper limit on argument length (this system): {d}\n", .{system_limit});
        e.write("POSIX smallest allowable upper limit on argument length (all systems): 4096\n");
        e.print("Maximum length of command we could actually use: {d}\n", .{most});
        e.print("Size of command buffer we are actually using: {d}\n", .{@min(limit, most)});
        e.print("Maximum parallelism (--max-procs must be no greater): {d}\n", .{std.math.maxInt(i32)});
    }
    if (limit > most) {
        if (chars_given) core.warn("value for -s option should be <= {d}", .{most});
        limit = most;
    }
    if (base > limit) core.die(1, "cannot fit single argument within argument list size limit", .{});

    var ran = false;
    if (replace != null) {
        ran = byLine();
    } else {
        ran = byItem();
        if (waiting.items.len > 0 or (!ran and !skip_empty)) start(waiting.items);
    }
    while (active > 0) reap();
    return status;
}

/// Run one command for each line, with the line in place of the replace string.
fn byLine() bool {
    var in: core.input.Lines = .init(input, delim orelse '\n');
    var it: Items = .{ .in = &in, .whole = true };
    const r = replace.?;
    var ran = false;
    while (it.next()) |x| {
        const a = mem.allocator();
        const argv = a.alloc([]const u8, command.len) catch core.oom();
        var total: usize = 0;
        for (command, argv, 0..) |c, *w, i| {
            // The command's own name is not subject to replacement.
            w.* = if (i == 0 or r.len == 0) c else std.mem.replaceOwned(u8, a, c, r, x.text) catch core.oom();
            total += w.len + 1;
        }
        if (total > limit) core.die(1, "argument list too long", .{});
        spawn(argv);
        ran = true;
        _ = mem.reset(.retain_capacity);
    }
    return ran;
}

/// Gather items into commands as large as the limits allow.
fn byItem() bool {
    var in: core.input.Lines = .init(input, delim orelse '\n');
    var it: Items = .{ .in = &in, .whole = false };
    var ran = false;
    while (it.next()) |x| {
        const n = x.text.len + 1;
        if (base + n > limit) core.die(1, "argument line too long", .{});
        const full = base + size + n > limit;
        if (full and strict and waiting.items.len > 0) core.die(1, "argument list too long", .{});
        if (full or (max_args > 0 and waiting.items.len == max_args)) {
            start(waiting.items);
            ran = true;
        }
        waiting.append(core.arena, mem.allocator().dupe(u8, x.text) catch core.oom()) catch core.oom();
        size += n;
        if (x.ends_line) lines += 1;
        if (max_lines > 0 and lines == max_lines) {
            start(waiting.items);
            ran = true;
        }
    }
    return ran;
}

/// Splits the input into items: by a delimiter, or by blanks with shell-like quotes.
const Items = struct {
    in: *core.input.Lines,
    /// Items are whole lines less their leading blanks (-I).
    whole: bool,
    line: []const u8 = "",
    pos: usize = 0,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    done: bool = false,
    cut: bool = false,

    const Item = struct { text: []const u8, ends_line: bool };

    fn next(it: *Items) ?Item {
        if (it.done) return null;
        const x = (if (delim != null) it.raw() else it.quoted()) orelse {
            it.done = true;
            return null;
        };
        if (delim == null) if (eof) |e| if (std.mem.eql(u8, e, x.text)) {
            it.done = true;
            return null;
        };
        return x;
    }

    fn raw(it: *Items) ?Item {
        const l = it.get() orelse return null;
        return .{ .text = l, .ends_line = true };
    }

    fn get(it: *Items) ?[]const u8 {
        const l = (it.in.next() catch |e| core.dieErr(1, e, "read error", .{})) orelse return null;
        return l.text;
    }

    fn blank(c: u8) bool {
        return c == ' ' or c == '\t' or (c >= 11 and c <= 13);
    }

    fn quoted(it: *Items) ?Item {
        it.buf.clearRetainingCapacity();
        it.cut = false;
        while (true) {
            // Between items: leading blanks, and lines without anything else.
            while (it.pos < it.line.len and blank(it.line[it.pos])) it.pos += 1;
            if (it.pos < it.line.len) break;
            it.line = it.get() orelse return null;
            it.pos = 0;
        }
        var q: u8 = 0;
        while (it.pos < it.line.len) {
            const c = it.line[it.pos];
            it.pos += 1;
            if (q != 0) {
                if (c == q) q = 0 else it.put(c);
                continue;
            }
            switch (c) {
                '\'', '"' => {
                    q = c;
                },
                '\\' => {
                    if (it.pos < it.line.len) {
                        it.put(it.line[it.pos]);
                        it.pos += 1;
                    } else {
                        // A backslash at the end keeps the newline and goes on.
                        it.put('\n');
                        it.line = it.get() orelse "";
                        it.pos = 0;
                    }
                },
                else => {
                    if (!it.whole and blank(c)) {
                        it.pos -= 1;
                        break;
                    }
                    it.put(c);
                },
            }
        }
        if (q != 0) {
            // What came before the bad quote is still run.
            if (waiting.items.len > 0) start(waiting.items);
            while (active > 0) reap();
            core.die(1, "unmatched {s} quote; by default quotes are special to xargs unless you use the -0 option", .{if (q == '"') "double" else "single"});
        }
        // A line that ends in a blank continues on the next one, for -L.
        const ends = it.pos >= it.line.len;
        return .{ .text = it.buf.items, .ends_line = ends };
    }

    fn put(it: *Items, c: u8) void {
        // A null cannot be part of an argument; what follows it is lost.
        if (it.cut) return;
        if (c == 0) {
            it.cut = true;
            if (!warned) core.warn("WARNING: a NUL character occurred in the input.  It cannot be passed through in the argument list.  Did you mean to use the --null option?", .{});
            warned = true;
            return;
        }
        it.buf.append(core.arena, c) catch core.oom();
    }
    var warned = false;
};

/// Run the command with these further arguments and begin a new batch.
fn start(more: []const []const u8) void {
    const argv = std.mem.concat(mem.allocator(), []const u8, &.{ command, more }) catch core.oom();
    spawn(argv);
    waiting.clearRetainingCapacity();
    size = 0;
    lines = 0;
    _ = mem.reset(.retain_capacity);
}

fn spawn(argv: []const []const u8) void {
    if (trace) {
        const e = core.errOut();
        for (argv, 0..) |a, i| {
            if (i > 0) e.byte(' ');
            core.quote.put(e, a, .shell_escape, .{ .utf8 = core.utf8 });
        }
        if (asks) {
            if (!agreed()) return;
        } else e.byte('\n');
        e.flush();
    }
    while (active >= max_procs) reap();
    var slot: usize = 0;
    while (slot < running.items.len and running.items[slot] != 0) slot += 1;
    if (slot == running.items.len) running.append(core.arena, 0) catch core.oom();
    core.out.flush();
    const pid = sys.fork() catch |e| core.dieErr(1, e, "cannot fork", .{});
    if (pid == 0) {
        // The command must not take input meant for later commands.
        const fd = sys.open(if (reopen) "/dev/tty" else "/dev/null", .{}) catch |e| core.dieErr(126, e, "{s}", .{if (reopen) "/dev/tty" else "/dev/null"});
        if (input == 0 or reopen) sys.dup2(fd, 0) catch {};
        var env = core.environ;
        if (slot_var) |n| env = withVar(n, slot);
        const e = core.proc.exec(argv, env);
        core.fail(e, "{f}", .{core.qf(argv[0])});
        sys.exit(core.proc.execStatus(e));
    }
    running.items[slot] = pid;
    active += 1;
    // One at a time: a failure must stop the next command from being built.
    if (max_procs == 1) reap();
}

fn withVar(name: []const u8, slot: usize) [:null]const ?[*:0]const u8 {
    var l: std.ArrayListUnmanaged(?[*:0]const u8) = .empty;
    for (core.environ) |e| {
        const s = std.mem.span(e.?);
        if (s.len > name.len and s[name.len] == '=' and std.mem.startsWith(u8, s, name)) continue;
        l.append(core.arena, e) catch core.oom();
    }
    const v = std.fmt.allocPrint(core.arena, "{s}={d}", .{ name, slot }) catch core.oom();
    l.append(core.arena, core.dupeZ(v)) catch core.oom();
    return l.toOwnedSliceSentinel(core.arena, null) catch core.oom();
}

fn agreed() bool {
    const tty = struct {
        var fd: ?sys.fd_t = null;
    };
    if (tty.fd == null) tty.fd = sys.open("/dev/tty", .{}) catch |e| core.dieErr(1, e, "failed to open /dev/tty for reading", .{});
    core.errOut().write("?...");
    core.errOut().flush();
    var first: u8 = 0;
    var n: usize = 0;
    while (true) : (n += 1) {
        var c: [1]u8 = undefined;
        if ((sys.read(tty.fd.?, &c) catch 0) == 0 or c[0] == '\n') break;
        if (n == 0) first = c[0];
    }
    return first == 'y' or first == 'Y';
}

/// Wait for a child and take its result into account.
fn reap() void {
    const w = (sys.wait(-1, .{}, false) catch |e| core.dieErr(1, e, "error waiting for child process", .{})).?;
    const slot = std.mem.indexOfScalar(sys.pid_t, running.items, w.pid) orelse return;
    running.items[slot] = 0;
    active -= 1;
    switch (w.exit) {
        .exited => |s| switch (s) {
            0 => {},
            255 => stop(124, "exited with status 255; aborting", 0),
            126, 127 => {
                while (active > 0) reapQuietly();
                core.exit(s);
            },
            else => status = 123,
        },
        .signaled => |s| stop(125, "terminated by signal", s),
        .stopped => |s| stop(125, "stopped by signal", s),
    }
}

fn reapQuietly() void {
    _ = sys.wait(-1, .{}, false) catch {};
    active -= 1;
}

fn stop(code: u8, what: []const u8, sig: u8) noreturn {
    if (sig != 0) core.warn("{s}: {s} {d}", .{ command[0], what, sig }) else core.warn("{s}: {s}", .{ command[0], what });
    while (active > 0) reapQuietly();
    core.exit(code);
}
