//! The built-in utilities that act on the shell itself. `utils.zig` has those that could be
//! programs.
const std = @import("std");
const ast = @import("ast.zig");
const sysm = @import("sys.zig");
const shell = @import("shell.zig");
const jobs = @import("jobs.zig");
const utils = @import("utils.zig");
const history = @import("history.zig");
const startup = @import("startup.zig");
const Shell = shell.Shell;
const Allocator = std.mem.Allocator;

/// Usage: the utility was called wrongly and has said so; a special one ends a script.
pub const Error = shell.Error || error{Usage};
pub const Args = []const []const u8;

pub const Builtin = struct {
    name: []const u8,
    special: bool = false,
    run: *const fn (*Shell, Args) Error!u8,
};

pub const table = [_]Builtin{
    .{ .name = ":", .special = true, .run = yes },
    .{ .name = ".", .special = true, .run = dot },
    .{ .name = "break", .special = true, .run = leave },
    .{ .name = "continue", .special = true, .run = leave },
    .{ .name = "eval", .special = true, .run = eval },
    .{ .name = "exec", .special = true, .run = exec },
    .{ .name = "exit", .special = true, .run = exit },
    .{ .name = "export", .special = true, .run = mark },
    .{ .name = "readonly", .special = true, .run = mark },
    .{ .name = "return", .special = true, .run = ret },
    .{ .name = "set", .special = true, .run = set },
    .{ .name = "shift", .special = true, .run = shift },
    .{ .name = "times", .special = true, .run = times },
    .{ .name = "trap", .special = true, .run = trap },
    .{ .name = "unset", .special = true, .run = unset },
    .{ .name = "alias", .run = alias },
    .{ .name = "bg", .run = bgfg },
    .{ .name = "cd", .run = cd },
    .{ .name = "command", .run = command },
    .{ .name = "echo", .run = utils.echo },
    .{ .name = "false", .run = no },
    .{ .name = "fc", .run = history.fc },
    .{ .name = "fg", .run = bgfg },
    .{ .name = "getopts", .run = getopts },
    .{ .name = "hash", .run = hash },
    .{ .name = "jobs", .run = jobsCmd },
    .{ .name = "kill", .run = utils.kill },
    .{ .name = "local", .run = local },
    .{ .name = "printf", .run = utils.printf },
    .{ .name = "pwd", .run = pwd },
    .{ .name = "read", .run = utils.read },
    .{ .name = "test", .run = utils.testCmd },
    .{ .name = "[", .run = utils.testCmd },
    .{ .name = "true", .run = yes },
    .{ .name = "type", .run = typeCmd },
    .{ .name = "ulimit", .run = ulimit },
    .{ .name = "umask", .run = umask },
    .{ .name = "unalias", .run = unalias },
    .{ .name = "wait", .run = wait },
};

const index = blk: {
    var kv: [table.len]struct { []const u8, usize } = undefined;
    for (table, 0..) |b, i| kv[i] = .{ b.name, i };
    break :blk std.StaticStringMap(usize).initComptime(kv);
};

pub fn find(name: []const u8) ?*const Builtin {
    return &table[index.get(name) orelse return null];
}

fn yes(_: *Shell, _: Args) Error!u8 {
    return 0;
}
fn no(_: *Shell, _: Args) Error!u8 {
    return 1;
}

pub fn usage(sh: *Shell, comptime fmt: []const u8, args: anytype) Error {
    sh.warn(fmt, args);
    sh.status = 2;
    return error.Usage;
}

/// Letters of the options given; `args` is left with the operands. For utilities whose
/// options take no arguments.
pub const Flags = struct {
    given: [128]bool = @splat(false),
    last: u8 = 0,

    pub fn has(f: Flags, c: u8) bool {
        return f.given[c];
    }

    pub fn parse(sh: *Shell, args: *Args, allowed: []const u8) Error!Flags {
        var f: Flags = .{};
        const name = args.*[0];
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const s = args.*[i];
            if (s.len < 2 or s[0] != '-') break;
            if (std.mem.eql(u8, s, "--")) {
                i += 1;
                break;
            }
            for (s[1..]) |c| {
                if (std.mem.indexOfScalar(u8, allowed, c) == null) return usage(sh, "{s}: bad option -{c}", .{ name, c });
                f.given[c] = true;
                f.last = c;
            }
        }
        args.* = args.*[i..];
        return f;
    }
};

// ---- Quoting for output that can be read back ----

pub fn quote(a: Allocator, out: *std.ArrayList(u8), s: []const u8) error{OutOfMemory}!void {
    try out.append(a, '\'');
    for (s) |c| {
        if (c == '\'') try out.appendSlice(a, "'\\''") else try out.append(a, c);
    }
    try out.append(a, '\'');
}

pub fn quoteIfNeeded(a: Allocator, out: *std.ArrayList(u8), s: []const u8, word: bool) error{OutOfMemory}!void {
    const plain = for (s) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '/', ',', ':', '+', '@', '%', '^' => {},
            '=' => if (word and s[0] == '=') break false,
            '[', ']', '!', '{', '}' => if (s.len > 1) break false,
            else => if (c < 0x80) break false,
        }
    } else s.len > 0 or !word;
    if (plain) return out.appendSlice(a, s);
    try quote(a, out, s);
}

fn putQuoted(sh: *Shell, s: []const u8) Error!void {
    try quote(sh.gpa, &sh.out, s);
}

fn sorted(a: Allocator, map: anytype) error{OutOfMemory}![][]const u8 {
    const names = try a.alloc([]const u8, map.count());
    var it = map.keyIterator();
    var i: usize = 0;
    while (it.next()) |k| : (i += 1) names[i] = k.*;
    std.mem.sort([]const u8, names, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return names;
}

fn count(sh: *Shell, name: []const u8, s: []const u8) Error!u32 {
    for (s) |c| if (!std.ascii.isDigit(c)) return usage(sh, "{s}: bad number: {s}", .{ name, s });
    return std.fmt.parseInt(u32, s, 10) catch usage(sh, "{s}: bad number: {s}", .{ name, s });
}

/// Skip a `--` where a utility has no options.
fn operands(args: Args) Args {
    return if (args.len > 1 and std.mem.eql(u8, args[1], "--")) args[2..] else args[1..];
}

// ---- Flow ----

fn leave(sh: *Shell, args: Args) Error!u8 {
    const rest = operands(args);
    if (rest.len > 1) return usage(sh, "{s}: too many arguments", .{args[0]});
    const n = if (rest.len > 0) try count(sh, args[0], rest[0]) else 1;
    if (n == 0) return usage(sh, "{s}: bad number: 0", .{args[0]});
    if (sh.loops == 0) return 0;
    sh.skip = @min(n, sh.loops);
    sh.status = 0;
    return if (args[0][0] == 'b') error.Break else error.Continue;
}

fn ret(sh: *Shell, args: Args) Error!u8 {
    const rest = operands(args);
    if (rest.len > 1) return usage(sh, "return: too many arguments", .{});
    if (rest.len > 0) {
        sh.status = @truncate(try count(sh, "return", rest[0]));
    } else if (sh.in_trap) sh.status = sh.trap_status;
    return error.Return;
}

fn exit(sh: *Shell, args: Args) Error!u8 {
    const rest = operands(args);
    if (rest.len > 1) return usage(sh, "exit: too many arguments", .{});
    if (rest.len > 0) {
        sh.status = @truncate(try count(sh, "exit", rest[0]));
    } else if (sh.in_trap) sh.status = sh.trap_status;
    if (sh.opts.interactive and !sh.subshell and startup.warnStopped(sh)) return 1;
    return error.Exit;
}

fn eval(sh: *Shell, args: Args) Error!u8 {
    const m = sh.stk.mark();
    defer sh.stk.release(m);
    const text = try std.mem.join(sh.stk.allocator(), " ", operands(args));
    try sh.runText(text, sh.lineno, false);
    return sh.status;
}

fn dot(sh: *Shell, args: Args) Error!u8 {
    const rest = operands(args);
    if (rest.len == 0) return usage(sh, ".: filename argument required", .{});
    const m = sh.stk.mark();
    defer sh.stk.release(m);
    const a = sh.stk.allocator();
    const path: [:0]const u8 = blk: {
        if (std.mem.indexOfScalar(u8, rest[0], '/') != null) break :blk try a.dupeSentinel(u8, rest[0], 0);
        var it = std.mem.splitScalar(u8, sh.get("PATH") orelse "", ':');
        while (it.next()) |dir| {
            const full = try std.mem.concatWithSentinel(a, u8, &.{ if (dir.len == 0) "." else dir, "/", rest[0] }, 0);
            const st = sh.sys.stat(full, true) catch continue;
            if (st.kind != .dir and sh.sys.access(full, 4)) break :blk full;
        }
        return usage(sh, ".: {s}: not found", .{rest[0]});
    };
    sh.dots += 1;
    defer sh.dots -= 1;
    startup.readFile(sh, path, false) catch |e| switch (e) {
        error.Return => {},
        error.Unreadable => return usage(sh, ".: {s}: cannot open", .{rest[0]}),
        else => |o| return o,
    };
    return sh.status;
}

fn exec(sh: *Shell, args: Args) Error!u8 {
    const rest = operands(args);
    if (rest.len == 0) return 0;
    const found = try sh.search(sh.stk.allocator(), rest[0], null);
    // The program gets the signals as they were, not as the shell needs them.
    const outer = .{ sh.subshell, sh.jobctl };
    sh.subshell = true;
    sh.jobctl = false;
    sh.applyOwnSignals();
    try sh.execute(rest, found);
    sh.subshell, sh.jobctl = outer;
    sh.applyOwnSignals();
    if (sh.opts.interactive and !sh.subshell) return sh.status;
    return error.Exit;
}

// ---- Variables ----

fn mark(sh: *Shell, args: Args) Error!u8 {
    var rest = args;
    const f = try Flags.parse(sh, &rest, "p");
    const ro = args[0][0] == 'r';
    if (rest.len == 0 or f.has('p')) {
        const m = sh.stk.mark();
        defer sh.stk.release(m);
        for (try sorted(sh.stk.allocator(), &sh.vars)) |n| {
            const v = sh.vars.get(n).?;
            if (!(if (ro) v.readonly else v.exported)) continue;
            try sh.print("{s} {s}", .{ args[0], n });
            if (v.value) |x| {
                try sh.put("=");
                try putQuoted(sh, x);
            }
            try sh.put("\n");
        }
        return 0;
    }
    for (rest) |s| {
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse s.len;
        if (!ast.isName(s[0..eq])) return usage(sh, "{s}: {s}: bad variable name", .{ args[0], s });
        if (eq < s.len) try sh.assign(s[0..eq], s[eq + 1 ..]);
        const v = try sh.slot(s[0..eq]);
        if (ro) v.readonly = true else v.exported = true;
    }
    return 0;
}

fn local(sh: *Shell, args: Args) Error!u8 {
    if (sh.functions == 0) return usage(sh, "local: not in a function", .{});
    for (operands(args)) |s| {
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse s.len;
        const n = s[0..eq];
        if (!ast.isName(n)) return usage(sh, "local: {s}: bad variable name", .{s});
        const known = for (sh.locals.items[sh.frame..]) |x| {
            if (std.mem.eql(u8, x.name, n)) break true;
        } else false;
        if (!known) try sh.saveVar(n);
        if (eq < s.len) try sh.assign(n, s[eq + 1 ..]);
    }
    return 0;
}

fn unset(sh: *Shell, args: Args) Error!u8 {
    var rest = args;
    const f = try Flags.parse(sh, &rest, "fv");
    for (rest) |n| {
        if (f.last == 'f') {
            sh.unsetFunction(n);
            continue;
        }
        if (!ast.isName(n)) return usage(sh, "unset: {s}: bad variable name", .{n});
        try sh.unset(n);
    }
    return 0;
}

fn shift(sh: *Shell, args: Args) Error!u8 {
    const rest = operands(args);
    if (rest.len > 1) return usage(sh, "shift: too many arguments", .{});
    const n = if (rest.len > 0) try count(sh, "shift", rest[0]) else 1;
    if (n > sh.args.len) return usage(sh, "shift: can't shift that many", .{});
    if (n == 0) return 0;
    if (!sh.args_owned) {
        // A function's arguments: the caller keeps the whole list.
        sh.args = sh.args[n..];
        return 0;
    }
    for (sh.args[0..n]) |s| sh.gpa.free(s);
    std.mem.copyForwards([]const u8, sh.args[0 .. sh.args.len - n], sh.args[n..]);
    const left = sh.args.len - n;
    if (sh.gpa.resize(sh.args, left)) {
        sh.args = sh.args[0..left];
    } else {
        const new = try sh.gpa.alloc([]const u8, left);
        @memcpy(new, sh.args[0..left]);
        sh.gpa.free(sh.args);
        sh.args = new;
    }
    return 0;
}

/// Set an option by letter or name; false if there is none such.
pub fn setOption(sh: *Shell, letter: u8, name: []const u8, on: bool) bool {
    for (shell.options) |o| {
        if (if (letter != 0) o.letter != letter else !std.mem.eql(u8, o.name, name)) continue;
        // What a shell is, it stays.
        if (o.field == .interactive or o.field == .stdin) return false;
        shell.option(&sh.opts, o.field).* = on;
        if (o.field == .monitor) jobs.enable(sh, on);
        if (on and o.field == .vi) sh.opts.emacs = false;
        if (on and o.field == .emacs) sh.opts.vi = false;
        return true;
    }
    return false;
}

fn set(sh: *Shell, args: Args) Error!u8 {
    if (args.len == 1) {
        const m = sh.stk.mark();
        defer sh.stk.release(m);
        for (try sorted(sh.stk.allocator(), &sh.vars)) |n| {
            const v = sh.vars.get(n).?.value orelse continue;
            try sh.print("{s}=", .{n});
            try putQuoted(sh, v);
            try sh.put("\n");
        }
        return 0;
    }
    var i: usize = 1;
    var replace = false;
    while (i < args.len) : (i += 1) {
        const s = args[i];
        if (s.len == 0 or (s[0] != '-' and s[0] != '+')) break;
        if (std.mem.eql(u8, s, "--")) {
            i += 1;
            replace = true;
            break;
        }
        if (s.len == 1) {
            if (s[0] == '-') {
                sh.opts.verbose = false;
                sh.opts.xtrace = false;
                i += 1;
                replace = i < args.len;
            }
            break;
        }
        for (s[1..]) |c| {
            if (c == 'o') {
                if (i + 1 >= args.len) {
                    try showOptions(sh, s[0] == '+');
                    continue;
                }
                i += 1;
                if (!setOption(sh, 0, args[i], s[0] == '-')) return usage(sh, "set: {s}: no such option", .{args[i]});
            } else if (!setOption(sh, c, "", s[0] == '-')) return usage(sh, "set: {c}{c}: no such option", .{ s[0], c });
        }
    }
    if (i < args.len or replace) try sh.setArgs(args[@min(i, args.len)..]);
    return 0;
}

fn showOptions(sh: *Shell, commands: bool) Error!void {
    for (shell.options) |o| {
        const on = shell.option(&sh.opts, o.field).*;
        if (commands) {
            if (o.field == .interactive or o.field == .stdin) continue;
            try sh.print("set {c}o {s}\n", .{ @as(u8, if (on) '-' else '+'), o.name });
        } else try sh.print("{s:<16}{s}\n", .{ o.name, if (on) "on" else "off" });
    }
}

fn getopts(sh: *Shell, args: Args) Error!u8 {
    const rest = operands(args);
    if (rest.len < 2) return usage(sh, "getopts: usage: getopts optstring name [arg...]", .{});
    const spec = rest[0];
    const name = rest[1];
    if (!ast.isName(name)) return usage(sh, "getopts: {s}: bad variable name", .{name});
    const list: Args = if (rest.len > 2) rest[2..] else sh.args;
    const silent = spec.len > 0 and spec[0] == ':';
    var ind = std.fmt.parseInt(usize, sh.get("OPTIND") orelse "1", 10) catch 1;
    if (ind == 0) ind = 1;
    var at = sh.optpos;
    if (at > 0 and (ind > list.len or at >= list[ind - 1].len)) at = 0;
    if (at == 0) {
        const s = if (ind <= list.len) list[ind - 1] else "";
        if (s.len < 2 or s[0] != '-' or std.mem.eql(u8, s, "--")) {
            if (std.mem.eql(u8, s, "--")) ind += 1;
            try place(sh, ind, 0);
            try sh.unset("OPTARG");
            try sh.assign(name, "?");
            return 1;
        }
        at = 1;
    }
    const arg = list[ind - 1];
    const c = arg[at];
    at += 1;
    const found: ?usize = if (c == ':') null else std.mem.indexOfScalar(u8, spec, c);
    var result: u8 = c;
    var value: ?[]const u8 = null;
    if (found == null) {
        result = '?';
        if (silent) value = arg[at - 1 ..][0..1] else sh.warn("Illegal option -{c}", .{c});
    } else if (found.? + 1 < spec.len and spec[found.? + 1] == ':') {
        if (at < arg.len) {
            value = arg[at..];
        } else if (ind < list.len) {
            ind += 1;
            value = list[ind - 1];
        } else {
            result = if (silent) ':' else '?';
            if (silent) value = arg[at - 1 ..][0..1] else sh.warn("No arg for -{c} option", .{c});
        }
        at = list[ind - 1].len;
    }
    if (at >= list[ind - 1].len) {
        ind += 1;
        at = 0;
    }
    const m = sh.stk.mark();
    defer sh.stk.release(m);
    if (value) |v| try sh.assign("OPTARG", try sh.stk.allocator().dupe(u8, v)) else try sh.unset("OPTARG");
    try place(sh, ind, at);
    try sh.assign(name, &.{result});
    return 0;
}

fn place(sh: *Shell, ind: usize, at: usize) Error!void {
    var buf: [20]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{ind}) catch return error.OutOfMemory;
    if (!std.mem.eql(u8, sh.get("OPTIND") orelse "", s)) try sh.assign("OPTIND", s);
    sh.optpos = at;
}

// ---- Traps, jobs ----

/// The number of a signal by name or number; 0 is EXIT.
pub fn signalNumber(sh: *Shell, s: []const u8) ?u8 {
    if (s.len == 0) return null;
    if (std.ascii.isDigit(s[0])) {
        const n = std.fmt.parseInt(u8, s, 10) catch return null;
        return if (n < sysm.max_signal) n else null;
    }
    var n = s;
    if (n.len > 3 and std.ascii.startsWithIgnoreCase(n, "SIG")) n = n[3..];
    if (std.ascii.eqlIgnoreCase(n, "EXIT")) return 0;
    for (sh.sys.signals) |x| if (std.ascii.eqlIgnoreCase(x.name, n)) return x.num;
    return null;
}

fn trap(sh: *Shell, args: Args) Error!u8 {
    var rest = args;
    const f = try Flags.parse(sh, &rest, "p");
    if (f.has('p') or rest.len == 0) {
        if (rest.len == 0) {
            try showTrap(sh, 0, f.has('p'));
            for (sh.sys.signals) |s| try showTrap(sh, s.num, f.has('p'));
            return 0;
        }
        var status: u8 = 0;
        for (rest) |s| {
            const n = signalNumber(sh, s) orelse {
                sh.warn("trap: {s}: bad signal", .{s});
                status = 1;
                continue;
            };
            try showTrap(sh, n, true);
        }
        return status;
    }
    var action: ?[]const u8 = null;
    const numeric = for (rest[0]) |c| {
        if (!std.ascii.isDigit(c)) break false;
    } else rest[0].len > 0;
    if (!numeric and rest.len > 1) {
        if (!std.mem.eql(u8, rest[0], "-")) action = rest[0];
        rest = rest[1..];
    }
    var status: u8 = 0;
    for (rest) |s| {
        const n = signalNumber(sh, s) orelse {
            sh.warn("trap: {s}: bad signal", .{s});
            status = 1;
            continue;
        };
        try sh.setTrap(n, action);
    }
    return status;
}

fn showTrap(sh: *Shell, sig: u8, all: bool) Error!void {
    const s = &sh.signals[sig];
    const t: []const u8 = (if (sig == 0) sh.exit_trap else s.trap orelse if (all and s.hard) @as([]const u8, "") else null) orelse {
        if (all) try sh.print("trap -- - {s}\n", .{if (sig == 0) "EXIT" else jobs.signalName(sh, sig)});
        return;
    };
    try sh.put("trap -- ");
    try putQuoted(sh, t);
    try sh.print(" {s}\n", .{if (sig == 0) "EXIT" else jobs.signalName(sh, sig)});
}

pub fn jobNamed(sh: *Shell, who: []const u8, spec: []const u8) ?*jobs.Job {
    return sh.jobs.find(spec) catch |e| {
        sh.warn("{s}: {s}: {s}", .{ who, spec, if (e == error.Ambiguous) "ambiguous" else "no such job" });
        return null;
    };
}

fn jobsCmd(sh: *Shell, args: Args) Error!u8 {
    var rest = args;
    const f = try Flags.parse(sh, &rest, "lp");
    const style: jobs.Style = switch (f.last) {
        'l' => .long,
        'p' => .pids,
        else => .plain,
    };
    if (rest.len == 0) {
        try jobs.list(sh, null, style);
        return 0;
    }
    var status: u8 = 0;
    for (rest) |s| if (jobNamed(sh, "jobs", s)) |j| try jobs.list(sh, j, style) else {
        status = 1;
    };
    return status;
}

fn bgfg(sh: *Shell, args: Args) Error!u8 {
    const name = args[0];
    const front = name[0] == 'f';
    if (!sh.jobctl) {
        sh.warn("{s}: no job control", .{name});
        return 1;
    }
    var rest = operands(args);
    if (rest.len == 0) rest = &.{"%+"};
    if (front and rest.len > 1) return usage(sh, "fg: too many arguments", .{});
    jobs.reap(sh);
    var status: u8 = 0;
    for (rest) |s| {
        const j = jobNamed(sh, name, s) orelse {
            status = 1;
            continue;
        };
        if (j.state() == .done and !front) {
            sh.warn("bg: {s}: job has ended", .{s});
            status = 1;
            continue;
        }
        try jobs.go(sh, j, front);
        if (front) status = sh.status;
    }
    return status;
}

fn wait(sh: *Shell, args: Args) Error!u8 {
    const rest = operands(args);
    if (rest.len == 0) return jobs.waitAll(sh);
    var status: u8 = 0;
    for (rest) |s| {
        if (s.len > 0 and s[0] == '%') {
            const j = if (sh.jobs.inherited) null else jobNamed(sh, "wait", s);
            status = if (j) |x| try jobs.waitFor(sh, x, null) else 127;
        } else {
            const pid = std.fmt.parseInt(sysm.Pid, s, 10) catch return usage(sh, "wait: {s}: not a process or job", .{s});
            status = if (sh.jobs.byPid(pid)) |j| try jobs.waitFor(sh, j, pid) else 127;
        }
        if (status > 128 and sysm.any_pending) break;
    }
    return status;
}

fn times(sh: *Shell, _: Args) Error!u8 {
    const t = sh.sys.times();
    for ([_][2]u64{ .{ t.user, t.system }, .{ t.child_user, t.child_system } }) |p| {
        try sh.print("{d}m{d}.{d:0>2}s {d}m{d}.{d:0>2}s\n", .{ p[0] / 6000, p[0] / 100 % 60, p[0] % 100, p[1] / 6000, p[1] / 100 % 60, p[1] % 100 });
    }
    return 0;
}

// ---- Commands and aliases ----

fn command(sh: *Shell, args: Args) Error!u8 {
    var rest = args;
    const f = try Flags.parse(sh, &rest, "pvV");
    if (rest.len == 0) return 0;
    const path: ?[]const u8 = if (f.has('p')) "/usr/bin:/bin:/usr/sbin:/sbin" else null;
    if (f.has('v') or f.has('V')) {
        var status: u8 = 0;
        for (rest) |n| if (!try describe(sh, n, f.last == 'V', path)) {
            status = 127;
        };
        return status;
    }
    if (std.mem.indexOfScalar(u8, rest[0], '/') == null) if (find(rest[0])) |b|
        return sh.builtin(b, rest, false);
    const found = try sh.search(sh.stk.allocator(), rest[0], path);
    var group: sysm.Pid = 0;
    const pid = try sh.fork(&group, .foreground);
    if (pid == 0) sh.exitWith(sh.execute(rest, found));
    try jobs.foreground(sh, &.{pid}, group, rest[0]);
    return sh.status;
}

const keywords = std.StaticStringMap(void).initComptime(.{
    .{"if"}, .{"then"}, .{"else"}, .{"elif"}, .{"fi"}, .{"do"}, .{"done"}, .{"case"}, .{"esac"}, .{"while"}, .{"until"}, .{"for"}, .{"in"}, .{"{"}, .{"}"}, .{"!"},
});

/// `command -v` and `-V`, and `type`.
fn describe(sh: *Shell, n: []const u8, long: bool, path: ?[]const u8) Error!bool {
    if (keywords.has(n)) {
        try sh.print("{s}{s}\n", .{ n, if (long) " is a shell keyword" else "" });
        return true;
    }
    if (sh.aliases.get(n)) |t| {
        if (long) try sh.print("{s} is an alias for {s}\n", .{ n, t }) else {
            try sh.print("alias {s}=", .{n});
            try putQuoted(sh, t);
            try sh.put("\n");
        }
        return true;
    }
    const b = find(n);
    if (b != null and b.?.special) {
        try sh.print("{s}{s}\n", .{ n, if (long) " is a special shell builtin" else "" });
        return true;
    }
    if (sh.funcs.contains(n)) {
        try sh.print("{s}{s}\n", .{ n, if (long) " is a shell function" else "" });
        return true;
    }
    if (b != null) {
        try sh.print("{s}{s}\n", .{ n, if (long) " is a shell builtin" else "" });
        return true;
    }
    const m = sh.stk.mark();
    defer sh.stk.release(m);
    const a = sh.stk.allocator();
    switch (try sh.search(a, n, path)) {
        .path => |p| {
            const st: ?sysm.Stat = sh.sys.stat(p, true) catch null;
            if (st != null and st.?.kind != .dir and sh.sys.access(p, 1)) {
                var shown: []const u8 = p;
                if (p[0] != '/') {
                    var buf: [4096]u8 = undefined;
                    const here = sh.get("PWD") orelse sh.sys.getcwd(&buf) catch "";
                    const tail = if (std.mem.startsWith(u8, p, "./")) p[2..] else p;
                    shown = try std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.trimEnd(u8, here, "/"), tail });
                }
                if (long) try sh.print("{s} is {s}\n", .{ n, shown }) else try sh.print("{s}\n", .{shown});
                return true;
            }
        },
        else => {},
    }
    if (long) sh.warn("{s}: not found", .{n});
    return false;
}

fn typeCmd(sh: *Shell, args: Args) Error!u8 {
    var status: u8 = 0;
    for (operands(args)) |n| if (!try describe(sh, n, true, null)) {
        status = 127;
    };
    return status;
}

fn hash(sh: *Shell, args: Args) Error!u8 {
    var rest = args;
    const f = try Flags.parse(sh, &rest, "r");
    if (f.has('r')) {
        sh.clearHash();
        return 0;
    }
    const m = sh.stk.mark();
    defer sh.stk.release(m);
    const a = sh.stk.allocator();
    if (rest.len == 0) {
        for (try sorted(a, &sh.hash)) |n| try sh.print("{s}\n", .{sh.hash.get(n).?});
        return 0;
    }
    var status: u8 = 0;
    for (rest) |n| {
        if (sh.funcs.contains(n) or find(n) != null) continue;
        if (try sh.search(a, n, sh.get("PATH") orelse "") == .path) {
            _ = try sh.search(a, n, null);
            continue;
        }
        sh.warn("hash: {s}: not found", .{n});
        status = 1;
    }
    return status;
}

fn alias(sh: *Shell, args: Args) Error!u8 {
    const rest = operands(args);
    if (rest.len == 0) {
        const m = sh.stk.mark();
        defer sh.stk.release(m);
        for (try sorted(sh.stk.allocator(), &sh.aliases)) |n| try showAlias(sh, n);
        return 0;
    }
    var status: u8 = 0;
    for (rest) |s| {
        const eq = if (s.len > 0) std.mem.indexOfScalarPos(u8, s, 1, '=') else null;
        if (eq) |n| {
            const text = try sh.gpa.dupe(u8, s[n + 1 ..]);
            sh.alias_gen += 1;
            if (sh.aliases.getPtr(s[0..n])) |old| {
                sh.gpa.free(old.*);
                old.* = text;
            } else try sh.aliases.put(sh.gpa, try sh.gpa.dupe(u8, s[0..n]), text);
        } else if (sh.aliases.contains(s)) {
            try showAlias(sh, s);
        } else {
            sh.warn("alias: {s}: not found", .{s});
            status = 1;
        }
    }
    return status;
}

fn showAlias(sh: *Shell, n: []const u8) Error!void {
    try sh.print("{s}=", .{n});
    try putQuoted(sh, sh.aliases.get(n).?);
    try sh.put("\n");
}

fn unalias(sh: *Shell, args: Args) Error!u8 {
    var rest = args;
    const f = try Flags.parse(sh, &rest, "a");
    if (f.has('a')) {
        sh.clearAliases();
        return 0;
    }
    if (rest.len == 0) return usage(sh, "unalias: usage: unalias -a | name...", .{});
    var status: u8 = 0;
    for (rest) |n| {
        const e = sh.aliases.fetchRemove(n) orelse {
            sh.warn("unalias: {s}: not found", .{n});
            status = 1;
            continue;
        };
        sh.gpa.free(e.key);
        sh.gpa.free(e.value);
        sh.alias_gen += 1;
    }
    return status;
}

// ---- The working directory ----

fn pwd(sh: *Shell, args: Args) Error!u8 {
    var rest = args;
    const f = try Flags.parse(sh, &rest, "LP");
    var buf: [4096]u8 = undefined;
    if (f.last != 'P') if (sh.get("PWD")) |p| if (startup.namesHere(sh, p)) {
        try sh.print("{s}\n", .{p});
        return 0;
    };
    const p = sh.sys.getcwd(&buf) catch |e| {
        sh.warn("pwd: {s}", .{sysm.message(e)});
        return 1;
    };
    try sh.print("{s}\n", .{p});
    return 0;
}

/// Resolve `.` and `..` by the text of the path alone. null if part of it is no directory.
fn canonical(sh: *Shell, a: Allocator, path: []const u8) error{OutOfMemory}!?[:0]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // Two slashes at the front may mean something else than one; three may not.
    if (std.mem.startsWith(u8, path, "//") and !std.mem.startsWith(u8, path, "///")) try out.append(a, '/');
    const root = out.items.len;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |c| {
        if (std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) {
            if (out.items.len > root) {
                const z = try a.dupeSentinel(u8, out.items, 0);
                const st = sh.sys.stat(z, true) catch return null;
                if (st.kind != .dir) return null;
            }
            out.shrinkRetainingCapacity(@max(root, std.mem.lastIndexOfScalar(u8, out.items, '/') orelse 0));
            continue;
        }
        try out.append(a, '/');
        try out.appendSlice(a, c);
    }
    if (out.items.len == root) try out.append(a, '/');
    return try a.dupeSentinel(u8, out.items, 0);
}

fn cd(sh: *Shell, args: Args) Error!u8 {
    var rest = args;
    const f = try Flags.parse(sh, &rest, "LPe");
    if (rest.len > 1) return usage(sh, "cd: too many arguments", .{});
    const m = sh.stk.mark();
    defer sh.stk.release(m);
    const a = sh.stk.allocator();
    var tell = false;
    var dir: []const u8 = undefined;
    if (rest.len == 0) {
        dir = sh.get("HOME") orelse return usage(sh, "cd: HOME not set", .{});
        if (dir.len == 0) return usage(sh, "cd: HOME is empty", .{});
    } else if (std.mem.eql(u8, rest[0], "-")) {
        dir = sh.get("OLDPWD") orelse return usage(sh, "cd: OLDPWD not set", .{});
        tell = true;
    } else dir = rest[0];
    if (dir.len == 0) return usage(sh, "cd: empty directory name", .{});
    dir = try a.dupe(u8, dir);

    const dotted = std.mem.eql(u8, dir, ".") or std.mem.eql(u8, dir, "..") or std.mem.startsWith(u8, dir, "./") or std.mem.startsWith(u8, dir, "../");
    if (dir[0] != '/' and !dotted) if (sh.get("CDPATH")) |cdpath| {
        var it = std.mem.splitScalar(u8, try a.dupe(u8, cdpath), ':');
        while (it.next()) |p| {
            const try_dir = try std.mem.concatWithSentinel(a, u8, &.{ if (p.len == 0) "." else p, if (std.mem.endsWith(u8, p, "/")) "" else "/", dir }, 0);
            const st = sh.sys.stat(try_dir, true) catch continue;
            if (st.kind != .dir) continue;
            if (p.len > 0) {
                dir = try_dir;
                tell = true;
            }
            break;
        }
    };

    var buf: [4096]u8 = undefined;
    const old = sh.get("PWD") orelse sh.sys.getcwd(&buf) catch "";
    const old_copy = try a.dupe(u8, old);
    var new: []const u8 = "";
    var failure: ?anyerror = null;
    if (f.last != 'P') {
        const full = if (dir[0] == '/') dir else try std.fmt.allocPrint(a, "{s}/{s}", .{ old, dir });
        if (try canonical(sh, a, full)) |p| {
            sh.sys.chdir(p) catch |e| {
                failure = e;
                // The way here may be longer than a path can be.
                if (e == error.NameTooLong and dir[0] != '/') failure = if (sh.sys.chdir(try a.dupeSentinel(u8, dir, 0))) null else |x| x;
            };
            new = p;
        } else failure = error.NoEnt;
    } else {
        sh.sys.chdir(try a.dupeSentinel(u8, dir, 0)) catch |e| {
            failure = e;
        };
        if (failure == null) new = try a.dupe(u8, sh.sys.getcwd(&buf) catch dir);
    }
    if (failure) |e| {
        sh.warn("cd: {s}: {s}", .{ dir, sysm.message(e) });
        return 2;
    }
    try sh.assignExported("OLDPWD", old_copy);
    try sh.assignExported("PWD", new);
    if (tell) try sh.print("{s}\n", .{new});
    return 0;
}

// ---- Limits and modes ----

fn umask(sh: *Shell, args: Args) Error!u8 {
    var rest = args;
    // A mode may begin with a minus sign, as -w does.
    var symbolic = false;
    if (rest.len > 1 and std.mem.eql(u8, rest[1], "-S")) {
        symbolic = true;
        rest = rest[1..];
    }
    rest = operands(rest);
    const now = sh.sys.umask(0o022);
    _ = sh.sys.umask(now);
    if (rest.len == 0) {
        if (!symbolic) {
            try sh.print("{o:0>4}\n", .{now});
            return 0;
        }
        const m = ~now;
        for ([_]u5{ 6, 3, 0 }, "ugo") |s, c| {
            try sh.print("{s}{c}={s}{s}{s}", .{
                if (c == 'u') "" else ",",        c,
                if (m >> s & 4 != 0) "r" else "", if (m >> s & 2 != 0) "w" else "",
                if (m >> s & 1 != 0) "x" else "",
            });
        }
        try sh.put("\n");
        return 0;
    }
    const s = rest[0];
    const new = if (s.len > 0 and std.ascii.isDigit(s[0]))
        std.fmt.parseInt(u32, s, 8) catch return usage(sh, "umask: {s}: bad mode", .{s})
    else
        ~(symbolicMode(~now & 0o777, s) orelse return usage(sh, "umask: {s}: bad mode", .{s})) & 0o777;
    if (new > 0o777) return usage(sh, "umask: {s}: bad mode", .{s});
    _ = sh.sys.umask(new);
    return 0;
}

/// chmod's symbolic modes, applied to the permissions a mask lets through.
fn symbolicMode(from: u32, s: []const u8) ?u32 {
    var mode = from;
    const start_mode = from;
    var clauses = std.mem.splitScalar(u8, s, ',');
    while (clauses.next()) |c| {
        var i: usize = 0;
        var who: u32 = 0;
        while (i < c.len) : (i += 1) who |= switch (c[i]) {
            'u' => 0o700,
            'g' => 0o070,
            'o' => 0o007,
            'a' => 0o777,
            else => break,
        };
        if (who == 0) who = 0o777;
        if (i >= c.len) return null;
        while (i < c.len) {
            const op = c[i];
            if (op != '+' and op != '-' and op != '=') return null;
            i += 1;
            var bits: u32 = 0;
            while (i < c.len) : (i += 1) bits |= switch (c[i]) {
                'r' => 0o444,
                'w' => 0o222,
                'x' => 0o111,
                'X' => if (start_mode & 0o111 != 0) @as(u32, 0o111) else 0,
                's', 't' => 0,
                'u' => (mode >> 6 & 7) * 0o111,
                'g' => (mode >> 3 & 7) * 0o111,
                'o' => (mode & 7) * 0o111,
                else => break,
            };
            bits &= who;
            switch (op) {
                '+' => mode |= bits,
                '-' => mode &= ~bits,
                else => mode = (mode & ~who) | bits,
            }
        }
    }
    return mode;
}

fn ulimit(sh: *Shell, args: Args) Error!u8 {
    var rest = args;
    const f = try Flags.parse(sh, &rest, "HSatfdscmlpnv");
    const hard = f.has('H');
    const soft = f.has('S') or !hard;
    if (f.has('a')) {
        for (sysm.resources) |r| {
            const l = sh.sys.getLimit(r.letter) catch continue;
            try sh.print("{s:<24}", .{r.name});
            try showLimit(sh, if (soft) l.soft else l.hard, r.unit);
        }
        return 0;
    }
    var which: u8 = 'f';
    for (sysm.resources) |r| if (f.has(r.letter)) {
        which = r.letter;
    };
    const unit = for (sysm.resources) |r| {
        if (r.letter == which) break r.unit;
    } else unreachable;
    var l = sh.sys.getLimit(which) catch |e| {
        sh.warn("ulimit: {s}", .{sysm.message(e)});
        return 1;
    };
    if (rest.len == 0) {
        try showLimit(sh, if (soft) l.soft else l.hard, unit);
        return 0;
    }
    if (rest.len > 1) return usage(sh, "ulimit: too many arguments", .{});
    const v: ?u64 = if (std.mem.eql(u8, rest[0], "unlimited")) null else blk: {
        const n = std.fmt.parseInt(u64, rest[0], 10) catch return usage(sh, "ulimit: bad number", .{});
        break :blk std.math.mul(u64, n, unit) catch return usage(sh, "ulimit: bad number", .{});
    };
    if (soft and !(hard and !f.has('S'))) l.soft = v;
    if (hard or !f.has('S')) l.hard = v;
    sh.sys.setLimit(which, l) catch |e| {
        sh.warn("ulimit: error setting limit: {s}", .{sysm.message(e)});
        return 1;
    };
    return 0;
}

fn showLimit(sh: *Shell, v: ?u64, unit: u32) Error!void {
    if (v) |n| try sh.print("{d}\n", .{n / unit}) else try sh.put("unlimited\n");
}
