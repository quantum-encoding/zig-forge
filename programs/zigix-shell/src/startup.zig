//! From the command line to running: options, the environment, start-up files, and reading
//! commands from a file, standard input or the user.
const std = @import("std");
const ast = @import("ast.zig");
const mem = @import("mem.zig");
const sysm = @import("sys.zig");
const parser = @import("parser.zig");
const shell = @import("shell.zig");
const jobs = @import("jobs.zig");
const builtins = @import("builtins.zig");
const history = @import("history.zig");
const edit = @import("edit.zig");
const complete = @import("complete.zig");
const Shell = shell.Shell;
const Source = shell.Source;
const Error = shell.Error;
const Allocator = std.mem.Allocator;

const default_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

/// Run a shell with this command line, to its end.
pub fn main(sh: *Shell, argv: []const []const u8, env: []const ?[*:0]const u8) noreturn {
    sh.root_pid = sh.sys.getpid();
    const r = start(sh, argv, env);
    sh.exitWith(r);
}

fn usage(sh: *Shell, comptime fmt: []const u8, args: anytype) Error {
    sh.warn(fmt, args);
    sh.status = 2;
    return error.Exit;
}

fn start(sh: *Shell, argv: []const []const u8, env: []const ?[*:0]const u8) Error!void {
    if (argv.len > 0) sh.arg0 = argv[0];
    sh.login = sh.arg0.len > 0 and sh.arg0[0] == '-';
    var command = false;
    var monitor: ?bool = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const s = argv[i];
        if (std.mem.eql(u8, s, "--") or std.mem.eql(u8, s, "-")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, s, "--login")) {
            sh.login = true;
            continue;
        }
        if (s.len < 2 or (s[0] != '-' and s[0] != '+')) break;
        const on = s[0] == '-';
        for (s[1..]) |c| switch (c) {
            'c' => command = on,
            'i' => sh.opts.interactive = on,
            's' => sh.opts.stdin = on,
            'l' => sh.login = on,
            'm' => monitor = on,
            'o' => {
                i += 1;
                if (i >= argv.len) return usage(sh, "-o needs an argument", .{});
                if (std.mem.eql(u8, argv[i], "monitor")) {
                    monitor = on;
                } else if (!builtins.setOption(sh, 0, argv[i], on)) return usage(sh, "{s}: no such option", .{argv[i]});
            },
            else => if (!builtins.setOption(sh, c, "", on)) return usage(sh, "{c}{c}: no such option", .{ s[0], c }),
        };
    }
    var rest = argv[@min(i, argv.len)..];
    var text: []const u8 = "";
    var file: ?[]const u8 = null;
    if (command) {
        if (rest.len == 0) return usage(sh, "-c needs an argument", .{});
        text = rest[0];
        rest = rest[1..];
        if (rest.len > 0) {
            sh.arg0 = rest[0];
            rest = rest[1..];
        }
        sh.opts.stdin = false;
    } else if (!sh.opts.stdin and rest.len > 0) {
        file = rest[0];
        rest = rest[1..];
    } else {
        sh.opts.stdin = true;
        if (rest.len == 0 and sh.sys.isatty(0) and sh.sys.isatty(2)) sh.opts.interactive = true;
    }
    try sh.setArgs(rest);
    try importEnv(sh, env);

    // A shell started with SIGCHLD ignored would never learn how its children end.
    if ((sh.sys.sigQuery(sh.sys.n.chld) catch .default) == .ignore) _ = sh.sys.sigaction(sh.sys.n.chld, .default) catch {};
    if (sh.opts.interactive) sh.applyOwnSignals();
    if (monitor orelse (sh.opts.interactive and sh.sys.isatty(0))) {
        sh.opts.monitor = true;
        jobs.enable(sh, true);
    }

    const trusted = sh.sys.getuid(true) == sh.sys.getuid(false) and sh.sys.getgid(true) == sh.sys.getgid(false);
    if (sh.login) {
        try startupFile(sh, "/etc/profile");
        if (trusted) if (sh.get("HOME")) |h| {
            const path = try std.mem.concatWithSentinel(sh.stk.allocator(), u8, &.{ h, "/.profile" }, 0);
            try startupFile(sh, path);
        };
    }
    if (sh.opts.interactive and trusted) if (sh.get("ENV")) |e| if (e.len > 0) {
        const path = try sh.stk.allocator().dupeSentinel(u8, sh.prompt("ENV", ""), 0);
        try startupFile(sh, path);
    };
    sh.status = 0;

    if (command) return sh.runText(text, 1, true);
    if (file) |f| {
        const path = try sh.gpa.dupeSentinel(u8, f, 0);
        sh.arg0 = path;
        return script_file(sh, path);
    }
    if (sh.opts.interactive) return interact(sh);
    var s: Source = .{ .fd = 0, .shared = true };
    s.seekable = if (sh.sys.seekBy(0, 0)) true else |_| false;
    try readSource(sh, &s);
}

/// A script named on the command line: here first, then in $PATH.
fn script_file(sh: *Shell, name: [:0]const u8) Error!void {
    var path = name;
    if (std.mem.indexOfScalar(u8, name, '/') == null) if (sh.sys.stat(name, true)) |_| {} else |_| {
        switch (try sh.search(sh.stk.allocator(), name, null)) {
            .path => |p| path = p,
            else => {},
        }
    };
    readFile(sh, path, true) catch |e| switch (e) {
        error.Unreadable => {
            const st = sh.sys.stat(path, true);
            const missing = if (st) |_| false else |x| x == error.NoEnt or x == error.NotDir;
            sh.warn("cannot open {s}: {s}", .{ name, if (missing) "No such file" else "Permission denied" });
            sh.status = if (missing) 127 else 126;
        },
        else => |o| return o,
    };
}

fn startupFile(sh: *Shell, path: [:0]const u8) Error!void {
    readFile(sh, path, false) catch |e| switch (e) {
        error.Unreadable, error.Return => {},
        error.Exit => return error.Exit,
        else => |o| sh.settle(o),
    };
}

fn importEnv(sh: *Shell, env: []const ?[*:0]const u8) Error!void {
    for (env) |e| {
        const s = std.mem.span(e orelse break);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        const n = s[0..eq];
        if (!ast.isName(n)) {
            try sh.foreign_env.append(sh.gpa, try sh.gpa.dupe(u8, s));
            continue;
        }
        // Splitting must not depend on who started the shell.
        if (std.mem.eql(u8, n, "IFS") or std.mem.eql(u8, n, "LINENO")) continue;
        try sh.assign(n, s[eq + 1 ..]);
        (try sh.slot(n)).exported = true;
    }
    const all = sh.opts.allexport;
    sh.opts.allexport = false;
    defer sh.opts.allexport = all;
    try sh.assign("IFS", " \t\n");
    try sh.assign("OPTIND", "1");
    try sh.assign("PS1", if (sh.sys.getuid(true) == 0) "# " else "$ ");
    if (sh.get("PS2") == null) try sh.assign("PS2", "> ");
    if (sh.get("PS4") == null) try sh.assign("PS4", "+ ");
    if (sh.get("PATH") == null) try sh.assign("PATH", default_path);
    var buf: [24]u8 = undefined;
    try sh.assign("PPID", std.fmt.bufPrint(&buf, "{d}", .{sh.sys.getppid()}) catch return error.OutOfMemory);
    const here = if (sh.get("PWD")) |p| namesHere(sh, p) else false;
    if (!here) {
        var cwd: [4096]u8 = undefined;
        if (sh.sys.getcwd(&cwd)) |p| try sh.assignExported("PWD", p) else |_| try sh.unset("PWD");
    }
}

/// Whether a path is an absolute name of the working directory, without dots.
pub fn namesHere(sh: *Shell, p: []const u8) bool {
    if (p.len == 0 or p[0] != '/') return false;
    var it = std.mem.tokenizeScalar(u8, p, '/');
    while (it.next()) |c| if (std.mem.eql(u8, c, ".") or std.mem.eql(u8, c, "..")) return false;
    const m = sh.stk.mark();
    defer sh.stk.release(m);
    const z = sh.stk.allocator().dupeSentinel(u8, p, 0) catch return false;
    const a = sh.sys.stat(z, true) catch return false;
    const b = sh.sys.stat(".", true) catch return false;
    return a.dev == b.dev and a.ino == b.ino;
}

pub fn slurp(sh: *Shell, a: Allocator, path: [:0]const u8) ![]u8 {
    const fd = try sh.sys.open(path, .{ .cloexec = true, .noctty = true }, 0);
    defer sh.sys.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = sh.sys.read(fd, &buf) catch |e| {
            if (e == error.Intr) continue;
            return e;
        };
        if (n == 0) return out.items;
        try out.appendSlice(a, buf[0..n]);
    }
}

// ---- Reading commands ----

/// Run the commands of a file in this shell: `.`, scripts, start-up files.
pub fn readFile(sh: *Shell, path: [:0]const u8, is_script: bool) (Error || error{Unreadable})!void {
    const low = sh.sys.open(path, .{ .cloexec = true, .noctty = true }, 0) catch return error.Unreadable;
    const st = sh.sys.fstat(low) catch null;
    if (st != null and st.?.kind == .dir) {
        sh.sys.close(low);
        return error.Unreadable;
    }
    const fd = sh.sys.dupHigh(low, 10) catch {
        sh.sys.close(low);
        return error.Unreadable;
    };
    sh.sys.close(low);
    const s = try sh.gpa.create(Source);
    defer sh.gpa.destroy(s);
    s.* = .{ .fd = fd };
    if (is_script) {
        // A program is no script, even when it is given as one.
        s.len = sh.sys.read(fd, &s.buf) catch 0;
        const line = std.mem.sliceTo(s.buf[0..s.len], '\n');
        if (std.mem.indexOfScalar(u8, line, 0) != null) {
            sh.warn("{s}: cannot execute binary file", .{path});
            sh.status = 126;
            sh.sys.close(fd);
            return;
        }
    }
    const lineno = sh.lineno;
    defer if (!is_script) {
        sh.lineno = lineno;
    };
    try readSource(sh, s);
}

fn readSource(sh: *Shell, s: *Source) Error!void {
    s.prev = sh.source;
    sh.source = s;
    defer {
        sh.source = s.prev;
        if (!s.shared) sh.sys.close(s.fd);
    }
    var in: Input = .{ .sh = sh, .source = s };
    var p: parser.Parser = undefined;
    p.init(sh.gpa, sh.guard);
    defer p.deinit();
    p.reader = .{ .ctx = &in, .more = Input.more };
    try sh.runParser(&p, false);
}

const Input = struct {
    sh: *Shell,
    source: *Source,

    fn more(ctx: *anyopaque, buf: *std.ArrayList(u8), gpa: Allocator) parser.Error!bool {
        const in: *Input = @ptrCast(@alignCast(ctx));
        const from = buf.items.len;
        const got = try in.line(buf, gpa);
        if (in.sh.opts.verbose) in.sh.writeAll(2, buf.items[from..]) catch {};
        return got;
    }

    fn line(in: *Input, buf: *std.ArrayList(u8), gpa: Allocator) parser.Error!bool {
        const s = in.source;
        const sh = in.sh;
        var any = false;
        if (s.shared) {
            s.pos = 0;
            s.len = 0;
            // A command may have made this another file.
            s.seekable = if (sh.sys.seekBy(s.fd, 0)) true else |_| false;
        }
        while (true) {
            if (s.pos == s.len) {
                s.pos = 0;
                s.len = 0;
                const one = s.shared and !s.seekable;
                s.len = sh.sys.read(s.fd, if (one) s.buf[0..1] else &s.buf) catch |e| switch (e) {
                    error.Intr => {
                        sh.poll() catch |x| {
                            sh.reader_error = x;
                            return error.Interrupted;
                        };
                        continue;
                    },
                    error.Again => {
                        _ = sh.sys.poll(s.fd, -1);
                        continue;
                    },
                    else => 0,
                };
                if (s.len == 0) return any;
            }
            const have = s.buf[s.pos..s.len];
            const end = if (std.mem.indexOfScalar(u8, have, '\n')) |n| n + 1 else have.len;
            // NUL has no meaning in a script; other shells drop it too.
            for (have[0..end]) |c| if (c != 0) try buf.append(gpa, c);
            any = true;
            s.pos += end;
            if (have[end - 1] != '\n') continue;
            if (s.shared and s.seekable and s.pos < s.len) sh.sys.seekBy(s.fd, -@as(i64, @intCast(s.len - s.pos))) catch {};
            return true;
        }
    }
};

/// Run a script the system would not execute, in a shell as new as if it had.
pub fn script(sh: *Shell, path: [:0]const u8, args: []const []const u8, env: [:null]const ?[*:0]const u8) Error!void {
    const new = try sh.gpa.create(Shell);
    new.* = .init(sh.gpa, sh.sys, sh.guard);
    // Descriptors that exec would have closed.
    if (sh.tty >= 0) sh.sys.close(sh.tty);
    for (sh.saved.items) |s| if (s.copy >= 0) sh.sys.close(s.copy);
    var s = sh.source;
    while (s) |x| : (s = x.prev) if (!x.shared) sh.sys.close(x.fd);
    // Signals exec would have put back; ignored ones stay so.
    for (sh.sys.signals) |x| if ((sh.sys.sigQuery(x.num) catch .default) == .catch_it) {
        _ = sh.sys.sigaction(x.num, .default) catch {};
    };
    const argv = try sh.gpa.alloc([]const u8, args.len + 1);
    argv[0] = "sh";
    argv[1] = path;
    for (args[1..], argv[2..]) |x, *y| y.* = x;
    main(new, argv, env);
}

// ---- With a user ----

/// True, once, when leaving would abandon stopped jobs.
pub fn warnStopped(sh: *Shell) bool {
    if (!sh.jobctl or !jobs.anyStopped(sh)) return false;
    defer sh.warned_at = sh.commands;
    // Asking again right away means it.
    if (sh.warned_at) |n| if (sh.commands <= n + 1) return false;
    sh.writeAll(2, "You have stopped jobs.\n") catch {};
    return true;
}

const Terminal = struct {
    sh: *Shell,
    in: Input,
    editor: edit.Editor,
    editing: bool,

    fn more(ctx: *anyopaque, buf: *std.ArrayList(u8), gpa: Allocator) parser.Error!bool {
        const t: *Terminal = @ptrCast(@alignCast(ctx));
        const sh = t.sh;
        const m = sh.stk.mark();
        defer sh.stk.release(m);
        if (!sh.continued) jobs.report(sh) catch {};
        const text = if (sh.continued) sh.prompt("PS2", "> ") else sh.prompt("PS1", "$ ");
        sh.continued = true;
        const from = buf.items.len;
        if (!t.editing) {
            sh.writeAll(2, text) catch {};
            const got = try t.in.line(buf, gpa);
            if (sh.opts.verbose) sh.writeAll(2, buf.items[from..]) catch {};
            return got;
        }
        const prompt = try sh.stk.allocator().dupe(u8, text);
        const line = t.editor.readLine(prompt) catch |e| switch (e) {
            error.Interrupted => return error.Interrupted,
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => return false,
        } orelse return false;
        try buf.appendSlice(gpa, line);
        try buf.append(gpa, '\n');
        if (sh.opts.verbose) sh.writeAll(2, buf.items[from..]) catch {};
        return true;
    }
};

const Host = struct {
    fn sh(ctx: *anyopaque) *Shell {
        return @ptrCast(@alignCast(ctx));
    }
    fn read(ctx: *anyopaque, ms: i32) edit.Error!?u8 {
        const s = sh(ctx);
        var b: [1]u8 = undefined;
        while (true) {
            if (ms >= 0) {
                if (!s.sys.poll(0, ms)) return null;
            } else {
                s.applySignal(s.sys.n.chld);
                // Blocked, so that none comes between the look and the wait.
                s.sys.sigBlock(true);
                const speaks = s.trapPending() or (s.opts.notify and sysm.pending[s.sys.n.chld]);
                if (!speaks) s.sys.waitRead(0);
                s.sys.sigBlock(false);
                if (speaks) {
                    s.sys.rawMode(0, false) catch {};
                    s.writeAll(2, "\r\n") catch {};
                    if (s.opts.notify) jobs.report(s) catch {};
                    s.poll() catch |x| {
                        s.reader_error = x;
                        return error.Interrupted;
                    };
                    s.sys.rawMode(0, true) catch {};
                    return null;
                }
                if (!s.sys.poll(0, 0)) continue;
            }
            const n = s.sys.read(0, &b) catch |e| switch (e) {
                error.Intr, error.Again => continue,
                else => return error.Failed,
            };
            return if (n == 0) error.Failed else b[0];
        }
    }
    fn write(ctx: *anyopaque, bytes: []const u8) void {
        sh(ctx).writeAll(2, bytes) catch {};
    }
    fn columns(ctx: *anyopaque) u16 {
        return if (sh(ctx).sys.winsize(2)) |w| w.cols else 0;
    }
    fn rawMode(ctx: *anyopaque, on: bool) void {
        sh(ctx).sys.rawMode(0, on) catch {};
    }
    fn historyAt(ctx: *anyopaque, back: usize) ?[]const u8 {
        const h = sh(ctx).history.entries.items;
        return if (back < h.len) h[h.len - 1 - back] else null;
    }
    fn completions(ctx: *anyopaque, a: Allocator, line: []const u8, at: usize) edit.Error!edit.Completions {
        return complete.find(sh(ctx), a, line, at);
    }
};

fn interact(sh: *Shell) Error!void {
    const tty = sh.sys.isatty(0) and sh.sys.isatty(2);
    try history.load(sh);
    const source = try sh.gpa.create(Source);
    defer sh.gpa.destroy(source);
    source.* = .{ .fd = 0, .shared = true };
    const term = sh.get("TERM") orelse "";
    var t: Terminal = .{
        .sh = sh,
        .in = .{ .sh = sh, .source = source },
        .editing = tty,
        .editor = .{
            .gpa = sh.gpa,
            .utf8 = sh.utf8,
            .paste = for ([_][]const u8{ "xterm", "zterm", "screen", "tmux" }) |x| {
                if (std.mem.startsWith(u8, term, x)) break true;
            } else false,
            .host = .{
                .ctx = sh,
                .read = Host.read,
                .write = Host.write,
                .columns = Host.columns,
                .rawMode = Host.rawMode,
                .history = Host.historyAt,
                .complete = Host.completions,
            },
        },
    };
    defer t.editor.deinit();
    var p: parser.Parser = undefined;
    p.init(sh.gpa, sh.guard);
    defer p.deinit();
    p.reader = .{ .ctx = &t, .more = Terminal.more };
    const base = sh.stk.mark();
    var ends: u32 = 0;
    while (true) {
        t.editor.utf8 = sh.utf8;
        sh.commands += 1;
        once(sh, &p) catch |e| {
            // Whatever was under way is over: back to the prompt.
            sh.restoreFds(0);
            sh.stk.release(base);
            sh.tested = 0;
            sh.loops = 0;
            sysm.pending[sh.sys.n.int] = false;
            switch (e) {
                error.Exit => return error.Exit,
                error.Eof => {
                    if (warnStopped(sh)) {
                        p.ended = false;
                        p.reset();
                        continue;
                    }
                    if (tty and sh.opts.ignoreeof and ends < 50) {
                        ends += 1;
                        sh.writeAll(2, "Use \"exit\" to leave the shell.\n") catch {};
                        p.ended = false;
                        p.reset();
                        continue;
                    }
                    if (tty and t.editing) sh.writeAll(2, "\n") catch {};
                    return;
                },
                error.Return, error.Break, error.Continue, error.Fatal => {},
                error.Interrupted, error.TooDeep, error.OutOfMemory => |x| sh.settle(x),
            }
            p.reset();
            continue;
        };
        ends = 0;
    }
}

/// Read and run one command.
fn once(sh: *Shell, p: *parser.Parser) (Error || error{Eof})!void {
    const prog = try ast.Program.create(sh.gpa);
    defer prog.release(sh.gpa);
    p.aliases = &sh.aliases;
    p.alias_gen = sh.alias_gen;
    sh.continued = false;
    const more = p.next(prog) catch |e| switch (e) {
        error.Syntax => {
            history.add(sh, p.base.text[p.began..]) catch {};
            sh.say(p.err_line, "{s}", .{p.err});
            sh.status = 2;
            return error.Fatal;
        },
        error.Interrupted => {
            defer sh.reader_error = null;
            return sh.reader_error orelse error.Interrupted;
        },
        error.TooDeep => return error.TooDeep,
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (!more) return error.Eof;
    const root = prog.root orelse return;
    try history.add(sh, prog.text);
    sh.program = prog;
    defer sh.program = null;
    try sh.run(root, false);
    try sh.poll();
}
