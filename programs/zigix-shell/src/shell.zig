//! The shell: its state, and running the syntax tree.
const std = @import("std");
const ast = @import("ast.zig");
const mem = @import("mem.zig");
const sysm = @import("sys.zig");
const parser = @import("parser.zig");
const expand = @import("expand.zig");
const pattern = @import("pattern.zig");
const builtins = @import("builtins.zig");
const jobs = @import("jobs.zig");
const history = @import("history.zig");
const Allocator = std.mem.Allocator;
const Sys = sysm.Sys;
const Fd = sysm.Fd;
const Pid = sysm.Pid;
const Node = ast.Node;

pub const Error = error{
    /// `break` and `continue`, on the way to their loop; `skip` counts the loops.
    Break,
    Continue,
    /// `return`, on the way to its function or dot script.
    Return,
    /// `exit`, or an error under `set -e`.
    Exit,
    /// An error that ends a non-interactive shell. Its message is out, `status` is set.
    Fatal,
    /// SIGINT at an interactive shell: back to the prompt.
    Interrupted,
    TooDeep,
    OutOfMemory,
};

pub const Opts = struct {
    allexport: bool = false,
    errexit: bool = false,
    ignoreeof: bool = false,
    interactive: bool = false,
    monitor: bool = false,
    noclobber: bool = false,
    noexec: bool = false,
    noglob: bool = false,
    nolog: bool = false,
    nounset: bool = false,
    notify: bool = false,
    pipefail: bool = false,
    stdin: bool = false,
    verbose: bool = false,
    emacs: bool = false,
    vi: bool = false,
    xtrace: bool = false,
    hashall: bool = false,
};

pub const Option = struct { letter: u8, name: []const u8, field: std.meta.FieldEnum(Opts) };
pub const options = [_]Option{
    .{ .letter = 'a', .name = "allexport", .field = .allexport },
    .{ .letter = 'e', .name = "errexit", .field = .errexit },
    .{ .letter = 'h', .name = "hashall", .field = .hashall },
    .{ .letter = 0, .name = "ignoreeof", .field = .ignoreeof },
    .{ .letter = 'i', .name = "interactive", .field = .interactive },
    .{ .letter = 'm', .name = "monitor", .field = .monitor },
    .{ .letter = 'C', .name = "noclobber", .field = .noclobber },
    .{ .letter = 'n', .name = "noexec", .field = .noexec },
    .{ .letter = 'f', .name = "noglob", .field = .noglob },
    .{ .letter = 0, .name = "nolog", .field = .nolog },
    .{ .letter = 'b', .name = "notify", .field = .notify },
    .{ .letter = 'u', .name = "nounset", .field = .nounset },
    .{ .letter = 0, .name = "pipefail", .field = .pipefail },
    .{ .letter = 's', .name = "stdin", .field = .stdin },
    .{ .letter = 'v', .name = "verbose", .field = .verbose },
    .{ .letter = 0, .name = "emacs", .field = .emacs },
    .{ .letter = 0, .name = "vi", .field = .vi },
    .{ .letter = 'x', .name = "xtrace", .field = .xtrace },
};

pub fn option(o: *Opts, f: std.meta.FieldEnum(Opts)) *bool {
    return switch (f) {
        inline else => |t| &@field(o, @tagName(t)),
    };
}

pub const Var = struct {
    value: ?[]const u8 = null,
    exported: bool = false,
    readonly: bool = false,
};

/// A variable's state before a function's `local` or a command's own assignment.
const SavedVar = struct { name: []const u8, old: ?Var };

const Function = struct { program: *ast.Program, body: *const Node, refs: u32 = 1 };

const SigState = struct {
    /// "" ignores the signal, anything else is run.
    trap: ?[]const u8 = null,
    /// The trap was the parent shell's: `trap` shows it, it is not in force.
    stale: bool = false,
    probed: bool = false,
    /// Ignored since before this shell, which must leave it so.
    hard: bool = false,
    /// Ignored unless a trap says otherwise.
    ignored: bool = false,
    current: sysm.Action = .default,
};

const SavedFd = struct { fd: Fd, copy: Fd };

/// An open script, on the chain of those being read.
pub const Source = struct {
    fd: Fd,
    prev: ?*Source = null,
    buf: [4096]u8 = undefined,
    pos: usize = 0,
    len: usize = 0,
    /// Commands may read this input too, so the offset is kept where the shell has read to.
    shared: bool = false,
    seekable: bool = false,
    eof: bool = false,
};

const Target = struct { fd: Fd, op: ast.Redir.Op, text: []const u8 };

pub const Shell = struct {
    gpa: Allocator,
    stk: mem.Stack,
    sys: *const Sys,
    guard: mem.Guard,

    vars: std.StringHashMapUnmanaged(Var) = .empty,
    /// Environment entries that name no variable, handed on as they came.
    foreign_env: std.ArrayList([]const u8) = .empty,
    funcs: std.StringHashMapUnmanaged(*Function) = .empty,
    aliases: parser.Aliases = .empty,
    alias_gen: u32 = 0,
    hash: std.StringHashMapUnmanaged([]const u8) = .empty,

    arg0: []const u8 = "sh",
    args: [][]const u8 = &.{},
    /// `args` was allocated here (by `set` or `shift`), not by the caller of a function.
    args_owned: bool = false,
    opts: Opts = .{},
    utf8: bool = false,
    lineno: u32 = 0,
    /// LINENO is the shell's until a script assigns or unsets it.
    lineno_live: bool = true,
    status: u8 = 0,
    /// Of the last command substitution, for a command without a name.
    sub_status: ?u8 = null,
    /// Commands read from the user, and how many there were when the user was last told of
    /// stopped jobs.
    commands: u64 = 0,
    warned_at: ?u64 = null,
    /// Commands left to run; none more leaves the shell. For an embedder that must not wait.
    steps: ?u64 = null,
    root_pid: Pid = 0,
    last_bg: ?Pid = null,
    subshell: bool = false,
    /// This process was made for the redirections of an empty command.
    subshell_redir: bool = false,
    login: bool = false,

    /// Within a condition: errors do not end the shell under `set -e`.
    tested: u32 = 0,
    loops: u32 = 0,
    skip: u32 = 0,
    functions: u32 = 0,
    dots: u32 = 0,
    locals: std.ArrayList(SavedVar) = .empty,
    /// Where the running function's locals begin.
    frame: usize = 0,
    program: ?*ast.Program = null,
    /// Where getopts is within an argument; 0 before one.
    optpos: usize = 0,

    signals: [sysm.max_signal]SigState = @splat(.{}),
    exit_trap: ?[]const u8 = null,
    exit_trap_stale: bool = false,
    in_trap: bool = false,
    trap_status: u8 = 0,

    jobs: jobs.Table = .{},
    /// Job control is on: jobs have process groups of their own.
    jobctl: bool = false,
    tty: Fd = -1,
    pgrp: Pid = 0,
    /// The group that had the terminal before this shell.
    initial_pgrp: Pid = 0,

    out: std.ArrayList(u8) = .empty,
    write_failed: bool = false,
    saved: std.ArrayList(SavedFd) = .empty,
    source: ?*Source = null,
    history: history.History = .{},
    /// The prompt for the next line is $PS2.
    continued: bool = false,
    /// What a trap came to while a line was being read.
    reader_error: ?Error = null,

    pub fn init(gpa: Allocator, sys: *const Sys, guard: mem.Guard) Shell {
        return .{ .gpa = gpa, .stk = .{ .gpa = gpa }, .sys = sys, .guard = guard };
    }

    /// Frees everything. A shell process just exits; tests want to know nothing leaked.
    pub fn deinit(sh: *Shell) void {
        const g = sh.gpa;
        var v = sh.vars.iterator();
        while (v.next()) |e| {
            if (e.value_ptr.value) |x| g.free(x);
            g.free(e.key_ptr.*);
        }
        sh.vars.deinit(g);
        for (sh.foreign_env.items) |x| g.free(x);
        sh.foreign_env.deinit(g);
        var f = sh.funcs.iterator();
        while (f.next()) |e| {
            sh.dropFunction(e.value_ptr.*);
            g.free(e.key_ptr.*);
        }
        sh.funcs.deinit(g);
        sh.clearAliases();
        sh.aliases.deinit(g);
        sh.clearHash();
        sh.hash.deinit(g);
        sh.freeArgs();
        sh.locals.deinit(g);
        for (&sh.signals) |*s| if (s.trap) |t| g.free(t);
        if (sh.exit_trap) |t| g.free(t);
        sh.jobs.deinit(g);
        sh.out.deinit(g);
        sh.saved.deinit(g);
        sh.history.deinit(g);
        sh.stk.deinit();
    }

    // ---- Messages and output ----

    pub fn warn(sh: *Shell, comptime fmt: []const u8, args: anytype) void {
        sh.say(sh.lineno, fmt, args);
    }

    pub fn say(sh: *Shell, line: u32, comptime fmt: []const u8, args: anytype) void {
        const m = sh.stk.mark();
        defer sh.stk.release(m);
        const a = sh.stk.allocator();
        const text = std.fmt.allocPrint(a, fmt, args) catch "out of memory";
        const all = (if (line > 0 and !sh.opts.interactive)
            std.fmt.allocPrint(a, "{s}: {d}: {s}\n", .{ sh.arg0, line, text })
        else
            std.fmt.allocPrint(a, "{s}: {s}\n", .{ sh.arg0, text })) catch text;
        sh.writeAll(2, all) catch {};
    }

    pub fn fatal(sh: *Shell, comptime fmt: []const u8, args: anytype) Error {
        sh.warn(fmt, args);
        sh.status = 2;
        return error.Fatal;
    }

    pub fn writeAll(sh: *Shell, fd: Fd, bytes: []const u8) sysm.Error!void {
        var left = bytes;
        while (left.len > 0) {
            const n = sh.sys.write(fd, left) catch |e| switch (e) {
                error.Intr => continue,
                else => return e,
            };
            left = left[n..];
        }
    }

    /// Output of a built-in, sent when it ends or when there is much of it.
    pub fn put(sh: *Shell, bytes: []const u8) Error!void {
        try sh.out.appendSlice(sh.gpa, bytes);
        if (sh.out.items.len > 32 * 1024) sh.flush();
    }

    pub fn print(sh: *Shell, comptime fmt: []const u8, args: anytype) Error!void {
        try sh.out.print(sh.gpa, fmt, args);
        if (sh.out.items.len > 32 * 1024) sh.flush();
    }

    pub fn flush(sh: *Shell) void {
        if (sh.out.items.len == 0) return;
        defer sh.out.clearRetainingCapacity();
        if (sh.write_failed) return;
        sh.writeAll(1, sh.out.items) catch |e| {
            sh.write_failed = true;
            sh.warn("write error: {s}", .{sysm.message(e)});
        };
    }

    // ---- Variables ----

    pub fn get(sh: *Shell, name: []const u8) ?[]const u8 {
        const v = sh.vars.getPtr(name) orelse return null;
        return v.value;
    }

    /// The value of a parameter by any name, or null if it is not set.
    pub fn param(sh: *Shell, a: Allocator, name: []const u8) Error!?[]const u8 {
        const c = name[0];
        if (ast.nameStart(c)) {
            if (c == 'L' and sh.lineno_live and std.mem.eql(u8, name, "LINENO"))
                return try std.fmt.allocPrint(a, "{d}", .{sh.lineno});
            return sh.get(name);
        }
        if (std.ascii.isDigit(c)) {
            const n = std.fmt.parseInt(usize, name, 10) catch return null;
            if (n == 0) return sh.arg0;
            return if (n <= sh.args.len) sh.args[n - 1] else null;
        }
        return switch (c) {
            '#' => try std.fmt.allocPrint(a, "{d}", .{sh.args.len}),
            '?' => try std.fmt.allocPrint(a, "{d}", .{sh.status}),
            '$' => try std.fmt.allocPrint(a, "{d}", .{sh.root_pid}),
            '!' => if (sh.last_bg) |p| try std.fmt.allocPrint(a, "{d}", .{p}) else null,
            '-' => blk: {
                var s: std.ArrayList(u8) = .empty;
                for (options) |o| if (o.letter != 0 and option(&sh.opts, o.field).*) try s.append(a, o.letter);
                break :blk s.items;
            },
            else => null,
        };
    }

    pub fn ifs(sh: *Shell) []const u8 {
        return sh.get("IFS") orelse " \t\n";
    }

    /// Where the variable is, made if it was not there.
    pub fn slot(sh: *Shell, name: []const u8) Error!*Var {
        if (sh.vars.getPtr(name)) |v| return v;
        const key = try sh.gpa.dupe(u8, name);
        errdefer sh.gpa.free(key);
        const e = try sh.vars.getOrPut(sh.gpa, key);
        e.value_ptr.* = .{};
        return e.value_ptr;
    }

    /// For PWD and OLDPWD, which programs are told of: pwd -L needs the name that led here.
    pub fn assignExported(sh: *Shell, name: []const u8, value: []const u8) Error!void {
        try sh.assign(name, value);
        (try sh.slot(name)).exported = true;
    }

    pub fn assign(sh: *Shell, name: []const u8, value: []const u8) Error!void {
        const v = try sh.slot(name);
        if (v.readonly) return sh.fatal("{s}: is read only", .{name});
        const copy = try sh.gpa.dupe(u8, value);
        if (v.value) |old| sh.gpa.free(old);
        v.value = copy;
        if (sh.opts.allexport) v.exported = true;
        sh.changed(name);
    }

    pub fn unset(sh: *Shell, name: []const u8) Error!void {
        const e = sh.vars.getEntry(name) orelse {
            sh.changed(name);
            return;
        };
        if (e.value_ptr.readonly) return sh.fatal("{s}: is read only", .{name});
        const key = e.key_ptr.*;
        if (e.value_ptr.value) |x| sh.gpa.free(x);
        _ = sh.vars.remove(name);
        sh.changed(name);
        sh.gpa.free(key);
    }

    /// What some variables mean to the shell itself.
    fn changed(sh: *Shell, name: []const u8) void {
        switch (name[0]) {
            'P' => if (std.mem.eql(u8, name, "PATH")) sh.clearHash(),
            'O' => if (std.mem.eql(u8, name, "OPTIND")) {
                sh.optpos = 0;
            },
            'L' => if (std.mem.eql(u8, name, "LINENO")) {
                sh.lineno_live = false;
            } else if (std.mem.startsWith(u8, name, "L")) sh.setLocale(),
            else => {},
        }
    }

    pub fn setLocale(sh: *Shell) void {
        const l = for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |n| {
            const v = sh.get(n) orelse continue;
            if (v.len > 0) break v;
        } else "";
        sh.utf8 = std.ascii.endsWithIgnoreCase(l, "utf-8") or std.ascii.endsWithIgnoreCase(l, "utf8");
    }

    /// Remember a variable, to be put back by `restoreVars`.
    pub fn saveVar(sh: *Shell, name: []const u8) Error!void {
        var old: ?Var = null;
        if (sh.vars.get(name)) |v| {
            old = v;
            if (v.value) |x| old.?.value = try sh.gpa.dupe(u8, x);
        }
        try sh.locals.append(sh.gpa, .{ .name = try sh.gpa.dupe(u8, name), .old = old });
    }

    pub fn restoreVars(sh: *Shell, from: usize) void {
        while (sh.locals.items.len > from) {
            const s = sh.locals.pop().?;
            if (sh.vars.getPtr(s.name)) |v| {
                if (v.value) |x| sh.gpa.free(x);
                if (s.old) |o| v.* = o else {
                    const k = sh.vars.getKey(s.name).?;
                    _ = sh.vars.remove(s.name);
                    sh.gpa.free(k);
                }
            } else if (s.old) |o| {
                if (sh.slot(s.name)) |v| v.* = o else |_| if (o.value) |x| sh.gpa.free(x);
            }
            const optpos = sh.optpos;
            sh.changed(s.name);
            sh.optpos = optpos;
            sh.gpa.free(s.name);
        }
    }

    pub fn setArgs(sh: *Shell, new: []const []const u8) Error!void {
        const list = try sh.gpa.alloc([]const u8, new.len);
        for (new, 0..) |s, i| list[i] = try sh.gpa.dupe(u8, s);
        sh.freeArgs();
        sh.args = list;
        sh.args_owned = true;
    }

    fn freeArgs(sh: *Shell) void {
        if (!sh.args_owned) return;
        for (sh.args) |s| sh.gpa.free(s);
        sh.gpa.free(sh.args);
        sh.args_owned = false;
        sh.args = &.{};
    }

    pub fn clearAliases(sh: *Shell) void {
        var it = sh.aliases.iterator();
        while (it.next()) |e| {
            sh.gpa.free(e.key_ptr.*);
            sh.gpa.free(e.value_ptr.*);
        }
        sh.aliases.clearRetainingCapacity();
        sh.alias_gen += 1;
    }

    pub fn clearHash(sh: *Shell) void {
        var it = sh.hash.iterator();
        while (it.next()) |e| {
            sh.gpa.free(e.key_ptr.*);
            sh.gpa.free(e.value_ptr.*);
        }
        sh.hash.clearRetainingCapacity();
    }

    fn dropFunction(sh: *Shell, f: *Function) void {
        f.refs -= 1;
        if (f.refs > 0) return;
        f.program.release(sh.gpa);
        sh.gpa.destroy(f);
    }

    pub fn unsetFunction(sh: *Shell, name: []const u8) void {
        const e = sh.funcs.fetchRemove(name) orelse return;
        sh.gpa.free(e.key);
        sh.dropFunction(e.value);
    }

    fn define(sh: *Shell, name: []const u8, body: *const Node) Error!void {
        const f = try sh.gpa.create(Function);
        f.* = .{ .program = sh.program.?.retain(), .body = body };
        if (sh.funcs.getPtr(name)) |old| {
            sh.dropFunction(old.*);
            old.* = f;
        } else try sh.funcs.put(sh.gpa, try sh.gpa.dupe(u8, name), f);
    }

    pub fn home(sh: *Shell, a: Allocator, user: []const u8) ?[]const u8 {
        if (user.len == 0) return sh.get("HOME");
        var buf: [4096]u8 = undefined;
        return a.dupe(u8, sh.sys.homeOf(user, &buf) orelse return null) catch null;
    }

    // ---- Running text ----

    /// Parse and run a string: `eval`, traps, `sh -c`.
    pub fn runText(sh: *Shell, text: []const u8, line: u32, tail: bool) Error!void {
        var p: parser.Parser = undefined;
        p.init(sh.gpa, sh.guard);
        defer p.deinit();
        p.line = line;
        p.setText(text) catch return error.OutOfMemory;
        try sh.runParser(&p, tail);
    }

    /// Run what the parser gives, one complete command at a time.
    pub fn runParser(sh: *Shell, p: *parser.Parser, tail: bool) Error!void {
        const outer = sh.program;
        defer sh.program = outer;
        var ran = false;
        while (true) {
            const prog = try ast.Program.create(sh.gpa);
            defer prog.release(sh.gpa);
            p.aliases = &sh.aliases;
            p.alias_gen = sh.alias_gen;
            sh.continued = false;
            const more = p.next(prog) catch |e| switch (e) {
                error.Syntax => {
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
            if (!more) break;
            const root = prog.root orelse continue;
            sh.program = prog;
            ran = true;
            // With nothing left to read, the last command needs no process of its own.
            const last = tail and p.reader.more == parser.Reader.empty.more and
                std.mem.trim(u8, p.base.text[p.base.pos..], " \t\n").len == 0;
            try sh.run(root, last);
        }
        if (!ran) sh.status = 0;
    }

    /// The output of $(...), less its trailing newlines.
    pub fn commandOutput(sh: *Shell, a: Allocator, c: *const ast.CmdSub) Error![]const u8 {
        const fds = try sh.pipe();
        const pid = try sh.fork(null, .substitution);
        if (pid == 0) {
            sh.moveFd(fds[1], 1);
            if (fds[0] != 1) sh.sys.close(fds[0]);
            sh.exitWith(sh.substitute(c));
        }
        sh.sys.close(fds[1]);
        var out: std.ArrayList(u8) = .empty;
        var buf: [4096]u8 = undefined;
        var failed = false;
        while (true) {
            const n = sh.sys.read(fds[0], &buf) catch |e| switch (e) {
                error.Intr => continue,
                else => break,
            };
            if (n == 0) break;
            // Values hold no NUL.
            var rest: []const u8 = buf[0..n];
            while (std.mem.indexOfScalar(u8, rest, 0)) |z| {
                out.appendSlice(a, rest[0..z]) catch {
                    failed = true;
                };
                rest = rest[z + 1 ..];
            }
            out.appendSlice(a, rest) catch {
                failed = true;
            };
            if (failed) break;
        }
        sh.sys.close(fds[0]);
        sh.sub_status = sh.waitPid(pid);
        if (failed) return error.OutOfMemory;
        return std.mem.trimEnd(u8, out.items, "\n");
    }

    fn substitute(sh: *Shell, c: *const ast.CmdSub) Error!void {
        // Aliases may have come or gone since it was parsed, or may do so within it.
        if (c.text) |t| if (c.alias_gen != sh.alias_gen or std.mem.indexOf(u8, t, "alias") != null)
            return sh.runText(t, c.line, true);
        sh.program = c.body;
        if (c.body.root) |r| try sh.run(r, true) else sh.status = 0;
    }

    pub fn prompt(sh: *Shell, name: []const u8, default: []const u8) []const u8 {
        const text = sh.get(name) orelse default;
        if (std.mem.indexOfAny(u8, text, "$`\\") == null) return text;
        const status = sh.status;
        const sub = sh.sub_status;
        const x = sh.opts.xtrace;
        sh.opts.xtrace = false;
        defer {
            sh.status = status;
            sh.sub_status = sub;
            sh.opts.xtrace = x;
        }
        var p: parser.Parser = undefined;
        p.init(sh.gpa, sh.guard);
        defer p.deinit();
        p.a = sh.stk.allocator();
        p.setText(text) catch return text;
        const w = p.docText() catch return text;
        return expand.single(sh, sh.stk.allocator(), w) catch text;
    }

    // ---- Ending ----

    /// End this process, with the EXIT trap, after what `run` came to.
    pub fn exitWith(sh: *Shell, result: Error!void) noreturn {
        result catch |e| sh.settle(e);
        if (sh.exit_trap) |t| if (!sh.exit_trap_stale) {
            sh.exit_trap = null;
            const status = sh.status;
            sh.trap_status = status;
            sh.in_trap = true;
            sh.tested = 0;
            if (sh.runText(t, 1, false)) {
                sh.status = status;
            } else |e| switch (e) {
                error.Exit, error.Fatal => {},
                else => sh.status = status,
            }
        };
        sh.flush();
        if (!sh.subshell) {
            history.save(sh);
            jobs.leave(sh);
        }
        sh.sys.exit(sh.status);
    }

    /// Say what an error that got to the top was, and set `status`.
    pub fn settle(sh: *Shell, e: Error) void {
        switch (e) {
            error.TooDeep => {
                sh.warn("nested too deeply", .{});
                sh.status = 2;
            },
            error.OutOfMemory => {
                sh.warn("out of memory", .{});
                sh.status = 2;
            },
            error.Interrupted => sh.status = 128 + sh.sys.n.int,
            else => {},
        }
    }

    // ---- Signals ----

    fn probe(sh: *Shell, sig: u8) *SigState {
        const s = &sh.signals[sig];
        if (s.probed) return s;
        s.probed = true;
        s.current = sh.sys.sigQuery(sig) catch .default;
        if (s.current == .ignore) {
            if (sh.opts.interactive) s.ignored = true else s.hard = true;
        }
        return s;
    }

    /// A signal has come that a trap or the shell itself answers.
    pub fn trapPending(sh: *Shell) bool {
        for (sysm.pending[1..], sh.signals[1..sysm.max_signal], 1..) |p, s, i| {
            if (p and (i == sh.sys.n.int or s.trap != null and !s.stale)) return true;
        }
        return false;
    }

    /// Put the action in force that the traps and the shell's own needs ask for.
    pub fn applySignal(sh: *Shell, sig: u8) void {
        const n = sh.sys.n;
        if (sig == n.kill or sig == n.stop) return;
        const s = sh.probe(sig);
        if (s.hard) return;
        const own = sh.opts.interactive and !sh.subshell;
        const want: sysm.Action = if (s.trap != null and !s.stale)
            (if (s.trap.?.len == 0) .ignore else .catch_it)
        else if (s.ignored)
            .ignore
        else if (own and sig == n.int)
            .catch_it
        else if (own and sig == n.chld and sh.opts.notify)
            .catch_it
        else if (own and (sig == n.quit or sig == n.term))
            .ignore
        else if (sh.jobctl and (sig == n.tstp or sig == n.ttin or sig == n.ttou))
            .ignore
        else
            .default;
        if (want == s.current) return;
        if (sh.sys.sigaction(sig, want)) |_| s.current = want else |_| {}
    }

    pub fn applyOwnSignals(sh: *Shell) void {
        const n = sh.sys.n;
        for ([_]u8{ n.int, n.quit, n.term, n.tstp, n.ttin, n.ttou }) |s| sh.applySignal(s);
    }

    /// Set a trap: null for the default action.
    pub fn setTrap(sh: *Shell, sig: u8, action: ?[]const u8) Error!void {
        sh.dropStaleTraps();
        const copy = if (action) |t| try sh.gpa.dupe(u8, t) else null;
        if (sig == 0) {
            if (sh.exit_trap) |t| sh.gpa.free(t);
            // An empty action does nothing at exit either.
            sh.exit_trap = copy;
            return;
        }
        const s = sh.probe(sig);
        if (s.hard) {
            if (copy) |t| sh.gpa.free(t);
            return;
        }
        if (s.trap) |t| sh.gpa.free(t);
        s.trap = copy;
        s.ignored = false;
        sh.applySignal(sig);
    }

    fn dropStaleTraps(sh: *Shell) void {
        for (&sh.signals) |*s| if (s.stale) {
            sh.gpa.free(s.trap.?);
            s.trap = null;
            s.stale = false;
        };
        if (sh.exit_trap_stale) {
            sh.gpa.free(sh.exit_trap.?);
            sh.exit_trap = null;
            sh.exit_trap_stale = false;
        }
    }

    /// Run the traps of signals that have come, between commands.
    pub fn poll(sh: *Shell) Error!void {
        if (!@as(*volatile bool, &sysm.any_pending).*) return;
        try sh.runTraps();
    }

    fn runTraps(sh: *Shell) Error!void {
        @as(*volatile bool, &sysm.any_pending).* = false;
        for (1..sysm.max_signal) |i| {
            const p: *volatile bool = &sysm.pending[i];
            if (!p.*) continue;
            p.* = false;
            const sig: u8 = @intCast(i);
            const s = &sh.signals[sig];
            const text = (if (s.stale) null else s.trap) orelse {
                if (sig == sh.sys.n.int and sh.opts.interactive and !sh.subshell) return error.Interrupted;
                continue;
            };
            if (text.len == 0) continue;
            // The action may set another trap.
            const copy = try sh.gpa.dupe(u8, text);
            defer sh.gpa.free(copy);
            const status = sh.status;
            const outer = .{ sh.in_trap, sh.trap_status };
            sh.in_trap = true;
            sh.trap_status = status;
            defer sh.in_trap, sh.trap_status = outer;
            try sh.runText(copy, 1, false);
            sh.status = status;
        }
    }

    // ---- Processes ----

    pub const Kind = enum { foreground, background, substitution };

    /// Fork; 0 in the child, which is a subshell from here on. With job control the child
    /// joins `group`, or begins it.
    pub fn fork(sh: *Shell, group: ?*Pid, kind: Kind) Error!Pid {
        sh.flush();
        // A key typed at once must reach the child under its own signal actions, not the ones
        // it has from this shell.
        sh.sys.sigBlock(true);
        defer sh.sys.sigBlock(false);
        const pid = sh.sys.fork() catch |e| return sh.fatal("cannot fork: {s}", .{sysm.message(e)});
        if (sh.jobctl) if (group) |g| {
            const self = if (pid == 0) sh.sys.getpid() else pid;
            if (g.* == 0) g.* = self;
            sh.sys.setpgid(self, g.*) catch {};
            if (kind == .foreground and sh.tty >= 0) sh.sys.tcsetpgrp(sh.tty, g.*) catch {};
        };
        if (pid == 0) sh.becomeSubshell(kind == .background and !sh.jobctl);
        return pid;
    }

    fn becomeSubshell(sh: *Shell, detached: bool) void {
        sh.subshell = true;
        sh.in_trap = false;
        sh.jobctl = false;
        sh.jobs.inherited = true;
        for (&sh.signals) |*s| if (s.trap) |t| {
            if (t.len > 0) s.stale = true;
        };
        if (sh.exit_trap != null) sh.exit_trap_stale = true;
        if (detached) for ([_]u8{ sh.sys.n.int, sh.sys.n.quit }) |sig| {
            const s = sh.probe(sig);
            if (s.trap == null or s.stale) s.ignored = true;
        };
        for (1..sysm.max_signal) |i| {
            if (sh.signals[i].probed) sh.applySignal(@intCast(i));
            sysm.pending[i] = false;
        }
        sysm.any_pending = false;
        // What the parent would restore or read on is not the child's to hold open.
        for (sh.saved.items) |s| if (s.copy >= 0) sh.sys.close(s.copy);
        sh.saved.clearRetainingCapacity();
        while (sh.source) |s| {
            if (!s.shared) sh.sys.close(s.fd);
            sh.source = s.prev;
        }
        if (sh.tty >= 0) sh.sys.close(sh.tty);
        sh.tty = -1;
    }

    /// Wait for a child that is no job.
    fn waitPid(sh: *Shell, pid: Pid) u8 {
        while (true) {
            const w = sh.sys.wait(false, false) catch |e| switch (e) {
                error.Intr => continue,
                else => return 127,
            } orelse continue;
            if (w.pid == pid) return w.status.code();
            sh.jobs.note(w);
        }
    }

    /// Whether the process may become the command, for nothing is left to do after it.
    fn mayBecome(sh: *Shell, tail: bool) bool {
        if (!tail or sh.opts.interactive and !sh.subshell) return false;
        if (sh.exit_trap != null and !sh.exit_trap_stale) return false;
        for (sh.signals) |s| if (s.trap != null and !s.stale and s.trap.?.len > 0) return false;
        return sh.saved.items.len == 0 and !sh.jobctl;
    }

    pub fn pipe(sh: *Shell) Error![2]Fd {
        var f = sh.sys.pipe() catch |e| return sh.fatal("cannot make a pipe: {s}", .{sysm.message(e)});
        // Out of the way of 0 to 2, should one of them be closed.
        for (&f) |*x| if (x.* < 3) {
            const n = sh.sys.dupHigh(x.*, 10) catch |e| return sh.fatal("cannot make a pipe: {s}", .{sysm.message(e)});
            sh.sys.close(x.*);
            x.* = n;
        };
        return f;
    }

    fn moveFd(sh: *Shell, from: Fd, to: Fd) void {
        if (from == to) return;
        sh.sys.dup2(from, to) catch {};
        sh.sys.close(from);
    }

    // ---- Redirections ----

    /// Descriptors the shell uses itself, which scripts must not get at.
    fn internal(sh: *Shell, fd: Fd) ?*Fd {
        if (fd < 10) return null;
        if (sh.tty == fd) return &sh.tty;
        var s = sh.source;
        while (s) |x| : (s = x.prev) if (x.fd == fd and !x.shared) return &x.fd;
        for (sh.saved.items) |*x| if (x.copy == fd) return &x.copy;
        return null;
    }

    fn evict(sh: *Shell, fd: Fd) void {
        const p = sh.internal(fd) orelse return;
        const n = sh.sys.dupHigh(fd, fd + 1) catch return;
        sh.sys.close(fd);
        p.* = n;
    }

    fn targets(sh: *Shell, a: Allocator, redirs: []const ast.Redir) Error![]Target {
        const out = try a.alloc(Target, redirs.len);
        for (redirs, out) |r, *t| t.* = .{
            .fd = r.target_fd(),
            .op = r.op,
            .text = try expand.single(sh, a, if (r.doc) |d| d.body else r.target),
        };
        return out;
    }

    fn saveFd(sh: *Shell, fd: Fd, from: usize) Error!void {
        for (sh.saved.items[from..]) |s| if (s.fd == fd) return;
        try sh.saved.append(sh.gpa, .{ .fd = fd, .copy = -1 });
        sh.saved.items[sh.saved.items.len - 1].copy = sh.sys.dupHigh(fd, 10) catch -1;
    }

    pub fn restoreFds(sh: *Shell, from: usize) void {
        while (sh.saved.items.len > from) {
            const s = sh.saved.pop().?;
            if (s.copy >= 0) {
                sh.sys.dup2(s.copy, s.fd) catch {};
                sh.sys.close(s.copy);
            } else sh.sys.close(s.fd);
        }
    }

    /// Carry out redirections; false, with a message, if one fails.
    fn redirect(sh: *Shell, list: []const Target, keep: bool) Error!bool {
        const from = sh.saved.items.len;
        for (list) |t| {
            sh.evict(t.fd);
            if (keep) try sh.saveFd(t.fd, from);
            const fail = switch (t.op) {
                .dup_in, .dup_out => sh.duplicate(t),
                .heredoc => sh.document(t),
                else => sh.openTarget(t),
            };
            fail catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Shown => return false,
                error.Exist => {
                    sh.warn("cannot create {s}: File exists", .{t.text});
                    return false;
                },
                error.BadFd => {
                    sh.warn("{s}: Bad file descriptor", .{t.text});
                    return false;
                },
                else => {
                    sh.warn("cannot {s} {s}: {s}", .{ if (t.op == .in) "open" else "create", t.text, sysm.message(e) });
                    return false;
                },
            };
        }
        return true;
    }

    fn openTarget(sh: *Shell, t: Target) !void {
        const path = try sh.stk.allocator().dupeSentinel(u8, t.text, 0);
        const fd = switch (t.op) {
            .in => try sh.sys.open(path, .{}, 0),
            .rdwr => try sh.sys.open(path, .{ .write = true, .create = true }, 0o666),
            .append => try sh.sys.open(path, .{ .read = false, .write = true, .create = true, .append = true }, 0o666),
            .out => if (sh.opts.noclobber) try sh.openNew(path) else try sh.sys.open(path, .{ .read = false, .write = true, .create = true, .truncate = true }, 0o666),
            .clobber => try sh.sys.open(path, .{ .read = false, .write = true, .create = true, .truncate = true }, 0o666),
            else => unreachable,
        };
        if (fd == t.fd) return;
        defer sh.sys.close(fd);
        try sh.sys.dup2(fd, t.fd);
    }

    /// Under noclobber, `>` may open what is no regular file, or make a new one.
    fn openNew(sh: *Shell, path: [:0]const u8) !Fd {
        const how: sysm.Open = .{ .read = false, .write = true };
        if (sh.sys.stat(path, true)) |st| {
            if (st.kind == .file) return error.Exist;
            const fd = try sh.sys.open(path, how, 0);
            // It may have been replaced by a file in between.
            const now = sh.sys.fstat(fd) catch return fd;
            if (now.kind != .file) return fd;
            sh.sys.close(fd);
            return error.Exist;
        } else |_| {}
        var new = how;
        new.create = true;
        new.exclusive = true;
        return sh.sys.open(path, new, 0o666);
    }

    fn duplicate(sh: *Shell, t: Target) !void {
        if (std.mem.eql(u8, t.text, "-")) return sh.sys.close(t.fd);
        for (t.text) |c| if (!std.ascii.isDigit(c)) return error.BadFd;
        const from = std.fmt.parseInt(Fd, t.text, 10) catch return error.BadFd;
        if (sh.internal(from) != null) return error.BadFd;
        const mode = sh.sys.fdMode(from) catch return error.BadFd;
        if (!(if (t.op == .dup_in) mode.read else mode.write)) return error.BadFd;
        if (from == t.fd) return;
        try sh.sys.dup2(from, t.fd);
    }

    fn document(sh: *Shell, t: Target) !void {
        const fds = sh.pipe() catch return error.Shown;
        // A pipe takes this much without a reader.
        if (t.text.len <= 4096) {
            try sh.writeAll(fds[1], t.text);
        } else {
            const pid = sh.fork(null, .background) catch return error.Shown;
            if (pid == 0) {
                // It is not a command of the script's: nothing it could catch is meant for it.
                sh.sys.close(fds[0]);
                _ = sh.sys.sigaction(sh.sys.n.pipe, .default) catch {};
                sh.writeAll(fds[1], t.text) catch {};
                sh.sys.exit(0);
            }
        }
        sh.sys.close(fds[1]);
        if (fds[0] == t.fd) return;
        defer sh.sys.close(fds[0]);
        try sh.sys.dup2(fds[0], t.fd);
    }

    // ---- Running the tree ----

    /// Under `set -e`, a failure that was not asked about ends the shell.
    fn check(sh: *Shell) Error!void {
        try sh.poll();
        if (sh.status != 0 and sh.opts.errexit and sh.tested == 0) return error.Exit;
    }

    pub fn run(sh: *Shell, n: *const Node, tail: bool) Error!void {
        try sh.guard.check();
        if (sh.steps) |*left| {
            if (left.* == 0) return error.Exit;
            left.* -= 1;
        }
        if (sh.opts.noexec and !sh.opts.interactive) return;
        switch (n.*) {
            .simple => |*s| try sh.simple(s, tail),
            .list => |items| for (items, 0..) |*i, k| {
                if (i.background) try sh.background(i) else try sh.run(i.node, tail and k == items.len - 1);
            },
            .and_or => |x| {
                sh.tested += 1;
                {
                    defer sh.tested -= 1;
                    try sh.run(x.first, false);
                    for (x.rest[0 .. x.rest.len - 1]) |l| {
                        if (l.is_and == (sh.status == 0)) try sh.run(l.node, false);
                    }
                }
                const l = x.rest[x.rest.len - 1];
                if (l.is_and == (sh.status == 0)) try sh.run(l.node, tail);
            },
            .pipeline => |*x| {
                if (x.negate) sh.tested += 1;
                {
                    defer if (x.negate) {
                        sh.tested -= 1;
                    };
                    if (x.cmds.len == 1) try sh.run(x.cmds[0], false) else try sh.pipeline(x.cmds, x.span);
                }
                if (x.negate) sh.status = @intFromBool(sh.status == 0);
            },
            .subshell => |*x| {
                sh.lineno = x.line;
                if (sh.mayBecome(tail)) {
                    sh.becomeSubshell(false);
                    sh.exitWith(sh.subshellBody(x));
                }
                var group: Pid = 0;
                const pid = try sh.fork(&group, .foreground);
                if (pid == 0) sh.exitWith(sh.subshellBody(x));
                try jobs.foreground(sh, &.{pid}, group, sh.program.?.text);
                try sh.check();
            },
            .brace, .redirected => |*x| {
                if (x.redirs.len == 0) return sh.run(x.body, tail);
                sh.lineno = x.line;
                const m = sh.stk.mark();
                defer sh.stk.release(m);
                const list = try sh.targets(sh.stk.allocator(), x.redirs);
                const from = sh.saved.items.len;
                defer sh.restoreFds(from);
                if (!try sh.redirect(list, true)) {
                    sh.status = 2;
                    return sh.check();
                }
                try sh.run(x.body, false);
            },
            .@"if" => |x| {
                {
                    sh.tested += 1;
                    defer sh.tested -= 1;
                    try sh.run(x.cond, false);
                }
                if (sh.status == 0) return sh.run(x.then, tail);
                if (x.@"else") |e| return sh.run(e, tail);
                sh.status = 0;
            },
            .loop => |x| {
                sh.loops += 1;
                defer sh.loops -= 1;
                var status: u8 = 0;
                while (true) {
                    try sh.poll();
                    const again = sh.condition(x.cond, x.until) catch |e| {
                        if (try sh.leaves(e)) break else continue;
                    };
                    if (!again) break;
                    if (sh.run(x.body, false)) {} else |e| if (try sh.leaves(e)) {
                        status = sh.status;
                        break;
                    }
                    status = sh.status;
                }
                sh.status = status;
            },
            .@"for" => |x| try sh.forLoop(x.name, x.words, x.body, x.line),
            .case => |x| {
                sh.lineno = x.line;
                const body = try sh.caseMatch(x.word, x.items);
                var i = body orelse {
                    sh.status = 0;
                    return;
                };
                var ran = false;
                defer if (!ran) {
                    sh.status = 0;
                };
                while (true) : (i += 1) {
                    const item = x.items[i];
                    const last = !item.fallthrough or i + 1 == x.items.len;
                    if (item.body) |b| {
                        ran = true;
                        try sh.run(b, tail and last);
                    }
                    if (last) break;
                }
            },
            .function => |x| {
                try sh.define(x.name, x.body);
                sh.status = 0;
            },
        }
    }

    fn condition(sh: *Shell, n: *const Node, until: bool) Error!bool {
        sh.tested += 1;
        defer sh.tested -= 1;
        try sh.run(n, false);
        return (sh.status == 0) != until;
    }

    /// Whether `break` or `continue` ends this loop; false to go round again.
    fn leaves(sh: *Shell, e: Error) Error!bool {
        if (e != error.Break and e != error.Continue) return e;
        sh.skip -= 1;
        if (sh.skip > 0) return e;
        return e == error.Break;
    }

    fn subshellBody(sh: *Shell, x: *const Node.Compound) Error!void {
        if (x.redirs.len > 0) {
            const list = try sh.targets(sh.stk.allocator(), x.redirs);
            if (!try sh.redirect(list, false)) {
                sh.status = 2;
                return;
            }
        }
        try sh.run(x.body, true);
    }

    fn forLoop(sh: *Shell, name: []const u8, words: ?[]const ast.Word, body: *const Node, line: u32) Error!void {
        sh.lineno = line;
        const m = sh.stk.mark();
        defer sh.stk.release(m);
        const a = sh.stk.allocator();
        var list: std.ArrayList([]const u8) = .empty;
        if (words) |ws| {
            for (ws) |w| try expand.fields(sh, a, w, &list);
        } else for (sh.args) |s| try list.append(a, try a.dupe(u8, s));
        // The first command in the body still sees the status from before the loop.
        if (list.items.len == 0) sh.status = 0;
        sh.loops += 1;
        defer sh.loops -= 1;
        for (list.items) |v| {
            try sh.poll();
            try sh.assign(name, v);
            sh.run(body, false) catch |e| if (try sh.leaves(e)) break;
        }
    }

    fn caseMatch(sh: *Shell, word: ast.Word, items: []const ast.CaseItem) Error!?usize {
        const m = sh.stk.mark();
        defer sh.stk.release(m);
        const a = sh.stk.allocator();
        const text = try expand.single(sh, a, word);
        for (items, 0..) |item, i| for (item.patterns) |w| {
            const k = sh.stk.mark();
            defer sh.stk.release(k);
            const p = try pattern.Pattern.compile(a, try expand.patternOf(sh, a, w), sh.utf8);
            if (p.matches(text)) return i;
        };
        return null;
    }

    fn spanText(sh: *Shell, s: ast.Span) []const u8 {
        const t = sh.program.?.text;
        if (s.start >= s.end or s.end > t.len) return "";
        return std.mem.trim(u8, t[s.start..s.end], " \t\n;&");
    }

    fn background(sh: *Shell, i: *const ast.Item) Error!void {
        var group: Pid = 0;
        jobs.reap(sh);
        const pid = try sh.fork(&group, .background);
        if (pid == 0) {
            if (!sh.opts.monitor) {
                const fd = sh.sys.open("/dev/null", .{}, 0) catch -1;
                if (fd > 0) sh.moveFd(fd, 0);
            }
            sh.tested = 0;
            sh.exitWith(sh.run(i.node, true));
        }
        try jobs.start(sh, pid, group, sh.spanText(i.span));
        sh.status = 0;
    }

    fn pipeline(sh: *Shell, cmds: []const *const Node, span: ast.Span) Error!void {
        const m = sh.stk.mark();
        defer sh.stk.release(m);
        const pids = try sh.stk.allocator().alloc(Pid, cmds.len);
        var group: Pid = 0;
        var in: Fd = -1;
        for (cmds, 0..) |c, i| {
            const last = i == cmds.len - 1;
            var fds: [2]Fd = .{ -1, -1 };
            if (!last) fds = try sh.pipe();
            const pid = try sh.fork(&group, .foreground);
            if (pid == 0) {
                if (fds[0] >= 0) sh.sys.close(fds[0]);
                if (in >= 0) sh.moveFd(in, 0);
                if (fds[1] >= 0) sh.moveFd(fds[1], 1);
                sh.exitWith(sh.run(c, true));
            }
            pids[i] = pid;
            if (in >= 0) sh.sys.close(in);
            if (fds[1] >= 0) sh.sys.close(fds[1]);
            in = fds[0];
        }
        try jobs.foreground(sh, pids, group, sh.spanText(span));
        try sh.check();
    }

    // ---- Simple commands ----

    fn trace(sh: *Shell, assigns: []const ast.Assign, first: usize, args: []const []const u8, from: usize) Error!void {
        const m = sh.stk.mark();
        defer sh.stk.release(m);
        const a = sh.stk.allocator();
        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(a, sh.prompt("PS4", "+ "));
        var space = false;
        // `first` skips what is not known here to have been assigned.
        for (assigns[first..]) |s| {
            if (space) try line.append(a, ' ');
            space = true;
            try line.appendSlice(a, s.name);
            try line.append(a, '=');
            try builtins.quoteIfNeeded(a, &line, sh.get(s.name) orelse "", false);
        }
        for (args) |s| {
            if (space) try line.append(a, ' ');
            space = true;
            try builtins.quoteIfNeeded(a, &line, s, true);
        }
        try line.append(a, '\n');
        // A command's own redirection of 2 is not for its trace.
        const fd = for (sh.saved.items[from..]) |s| {
            if (s.fd == 2) break s.copy;
        } else 2;
        if (fd >= 0) sh.writeAll(fd, line.items) catch {};
    }

    fn simple(sh: *Shell, s: *const ast.Simple, tail: bool) Error!void {
        const m = sh.stk.mark();
        defer sh.stk.release(m);
        const a = sh.stk.allocator();
        sh.lineno = s.line;
        sh.sub_status = null;

        var args: std.ArrayList([]const u8) = .empty;
        for (s.args) |w| {
            if (w.decl) try args.append(a, try expand.single(sh, a, w.word)) else try expand.fields(sh, a, w.word, &args);
        }
        // Redirections of no command are a subshell's; it matters if they assign.
        if (args.items.len == 0 and s.assigns.len == 0 and !sh.subshell_redir) for (s.redirs) |r| {
            if (!ast.mayAssign(r.target) and !(if (r.doc) |d| ast.mayAssign(d.body) else false)) continue;
            const pid = try sh.fork(null, .substitution);
            if (pid == 0) {
                sh.subshell_redir = true;
                sh.exitWith(sh.simple(s, true));
            }
            sh.status = sh.waitPid(pid);
            return sh.check();
        };
        const redirs = try sh.targets(a, s.redirs);
        const from = sh.saved.items.len;

        if (args.items.len == 0) {
            {
                defer sh.restoreFds(from);
                if (!try sh.redirect(redirs, true)) {
                    sh.status = 2;
                    return sh.check();
                }
                for (s.assigns) |x| try sh.assign(x.name, try expand.single(sh, a, x.value));
                if (sh.opts.xtrace and s.assigns.len > 0) try sh.trace(s.assigns, 0, &.{}, from);
            }
            sh.status = sh.sub_status orelse 0;
            return sh.check();
        }

        const name = args.items[0];
        const b = if (std.mem.indexOfScalar(u8, name, '/') == null) builtins.find(name) else null;
        const special = b != null and b.?.special;
        const func = if (special) null else sh.funcs.get(name);

        const vars = sh.locals.items.len;
        // A special built-in's assignments last; those before `local` are the function's.
        const lasting = special and func == null;
        const ours = s.assigns.len > 0 and !lasting and !(sh.functions > 0 and b != null and func == null and std.mem.eql(u8, name, "local"));
        defer if (ours) sh.restoreVars(vars);

        if (func == null and b == null) {
            try sh.assignFor(a, s.assigns, .command);
            if (sh.opts.xtrace) try sh.trace(s.assigns, 0, args.items, from);
            return sh.external(args.items, redirs, tail);
        }

        const is_exec = (special and std.mem.eql(u8, name, "exec")) or
            (b != null and func == null and args.items.len > 1 and std.mem.eql(u8, name, "command") and std.mem.eql(u8, args.items[1], "exec"));
        if (!try sh.redirect(redirs, !is_exec)) {
            sh.restoreFds(from);
            sh.status = 2;
            if (special) return error.Fatal;
            return sh.check();
        }
        defer sh.restoreFds(from);
        try sh.assignFor(a, s.assigns, if (!lasting) .command else if (is_exec and args.items.len > 1) .exec else .special);
        if (sh.opts.xtrace) try sh.trace(s.assigns, 0, args.items, from);

        if (func) |f| {
            try sh.call(f, args.items[1..]);
            return sh.check();
        }
        sh.status = try sh.builtin(b.?, args.items, special);
        try sh.check();
    }

    fn assignFor(sh: *Shell, a: Allocator, list: []const ast.Assign, how: enum { command, special, exec }) Error!void {
        for (list) |x| {
            const v = try expand.single(sh, a, x.value);
            if (how == .command) try sh.saveVar(x.name);
            try sh.assign(x.name, v);
            if (how != .special) (try sh.slot(x.name)).exported = true;
        }
    }

    /// Run a built-in. A failed special one ends a script.
    pub fn builtin(sh: *Shell, b: *const builtins.Builtin, args: []const []const u8, special: bool) Error!u8 {
        sh.write_failed = false;
        const r = b.run(sh, args);
        sh.flush();
        const status = r catch |e| switch (e) {
            error.Usage => {
                if (sh.status == 0) sh.status = 2;
                if (special) return error.Fatal;
                return sh.status;
            },
            else => |o| return o,
        };
        return if (sh.write_failed and status == 0) 1 else status;
    }

    fn call(sh: *Shell, f: *Function, args: []const []const u8) Error!void {
        try sh.guard.check();
        f.refs += 1;
        const outer = .{ sh.args, sh.args_owned, sh.program, sh.loops, sh.frame, sh.lineno };
        sh.args = @constCast(args);
        sh.args_owned = false;
        sh.program = f.program;
        sh.loops = 0;
        sh.frame = sh.locals.items.len;
        sh.functions += 1;
        defer {
            sh.restoreVars(sh.frame);
            sh.functions -= 1;
            sh.freeArgs();
            sh.args, sh.args_owned, sh.program, sh.loops, sh.frame, sh.lineno = outer;
            sh.dropFunction(f);
        }
        sh.status = 0;
        sh.run(f.body, false) catch |e| if (e != error.Return) return e;
    }

    pub const Found = union(enum) { path: [:0]const u8, denied: []const u8, missing };

    /// Look a command up in $PATH, or take it as a pathname.
    pub fn search(sh: *Shell, a: Allocator, name: []const u8, path: ?[]const u8) Error!Found {
        if (name.len == 0) return .missing;
        if (std.mem.indexOfScalar(u8, name, '/') != null) return .{ .path = try a.dupeSentinel(u8, name, 0) };
        if (path == null) if (sh.hash.get(name)) |p| {
            const z = try a.dupeSentinel(u8, p, 0);
            if (sh.runnable(z)) return .{ .path = z };
        };
        var denied: ?[]const u8 = null;
        var it = std.mem.splitScalar(u8, path orelse sh.get("PATH") orelse "", ':');
        while (it.next()) |dir| {
            const full = if (dir.len == 0)
                try std.mem.concatWithSentinel(a, u8, &.{ "./", name }, 0)
            else
                try std.mem.concatWithSentinel(a, u8, &.{ dir, if (dir[dir.len - 1] == '/') "" else "/", name }, 0);
            const st = sh.sys.stat(full, true) catch continue;
            if (st.kind != .file) continue;
            if (!sh.sys.access(full, 1)) {
                denied = full;
                continue;
            }
            // What is found relative to here is not there after `cd`.
            if (path == null and full[0] == '/') try sh.remember(name, full);
            return .{ .path = full };
        }
        return if (denied) |d| .{ .denied = d } else .missing;
    }

    fn runnable(sh: *Shell, path: [:0]const u8) bool {
        const st = sh.sys.stat(path, true) catch return false;
        return st.kind == .file and sh.sys.access(path, 1);
    }

    pub fn remember(sh: *Shell, name: []const u8, path: []const u8) Error!void {
        const p = try sh.gpa.dupe(u8, path);
        if (sh.hash.getPtr(name)) |old| {
            sh.gpa.free(old.*);
            old.* = p;
        } else try sh.hash.put(sh.gpa, try sh.gpa.dupe(u8, name), p);
    }

    fn external(sh: *Shell, args: []const []const u8, redirs: []const Target, tail: bool) Error!void {
        const found = try sh.search(sh.stk.allocator(), args[0], null);
        if (sh.mayBecome(tail)) {
            sh.becomeSubshell(false);
            sh.exitWith(sh.become(args, found, redirs));
        }
        var group: Pid = 0;
        const pid = try sh.fork(&group, .foreground);
        if (pid == 0) sh.exitWith(sh.become(args, found, redirs));
        const text = if (sh.jobctl) try std.mem.join(sh.stk.allocator(), " ", args) else "";
        try jobs.foreground(sh, &.{pid}, group, text);
        try sh.check();
    }

    fn become(sh: *Shell, args: []const []const u8, found: Found, redirs: []const Target) Error!void {
        if (!try sh.redirect(redirs, false)) {
            sh.status = 2;
            return;
        }
        try sh.execute(args, found);
    }

    pub fn environment(sh: *Shell, a: Allocator) Error![:null]?[*:0]const u8 {
        var list: std.ArrayList(?[*:0]const u8) = .empty;
        var it = sh.vars.iterator();
        while (it.next()) |e| {
            const v = e.value_ptr;
            if (!v.exported) continue;
            const value = v.value orelse continue;
            try list.append(a, (try std.mem.concatWithSentinel(a, u8, &.{ e.key_ptr.*, "=", value }, 0)).ptr);
        }
        for (sh.foreign_env.items) |x| try list.append(a, (try a.dupeSentinel(u8, x, 0)).ptr);
        return list.toOwnedSliceSentinel(a, null);
    }

    /// Replace this process by the command. Comes back only with an error, its message out
    /// and `status` set.
    pub fn execute(sh: *Shell, args: []const []const u8, found: Found) Error!void {
        const a = sh.stk.allocator();
        switch (found) {
            .missing => {
                sh.warn("{s}: not found", .{args[0]});
                sh.status = 127;
            },
            .denied => {
                sh.warn("{s}: Permission denied", .{args[0]});
                sh.status = 126;
            },
            .path => |path| {
                const argv = try a.allocSentinel(?[*:0]const u8, args.len, null);
                for (args, argv) |s, *p| p.* = (try a.dupeSentinel(u8, s, 0)).ptr;
                const envp = try sh.environment(a);
                const e = sh.sys.exec(path, argv, envp);
                if (e == error.NoExec) {
                    if (sh.isText(path)) return @import("startup.zig").script(sh, path, args, envp);
                    sh.warn("{s}: cannot execute binary file", .{args[0]});
                    sh.status = 126;
                    return;
                }
                const gone = e == error.NoEnt or e == error.NotDir;
                sh.warn("{s}: {s}", .{ args[0], if (gone and std.mem.indexOfScalar(u8, args[0], '/') == null) "not found" else sysm.message(e) });
                sh.status = if (gone) 127 else 126;
            },
        }
    }

    /// A file the system will not run is a script if its first line holds no NUL.
    fn isText(sh: *Shell, path: [:0]const u8) bool {
        const fd = sh.sys.open(path, .{}, 0) catch return true;
        defer sh.sys.close(fd);
        var buf: [256]u8 = undefined;
        const n = sh.sys.read(fd, &buf) catch return true;
        const line = std.mem.sliceTo(buf[0..n], '\n');
        return std.mem.indexOfScalar(u8, line, 0) == null;
    }
};
