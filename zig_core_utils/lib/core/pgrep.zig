//! Choosing processes by name and other traits: everything pgrep and pkill share.
//! Uses /proc/[pid]/{stat,status,cmdline,cgroup,ns/*} and /proc/uptime.
//!
//! pkill sends signals to whatever is chosen here, so anything doubtful in the
//! criteria is an error, never "no restriction".

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const procfs = @import("procfs.zig");
const host = @import("host.zig");
const Process = procfs.Process;
const out = core.out;

pub const Mode = enum { pgrep, pkill };

const usage_status = 2;
const fatal_status = 3;

const O = enum {
    signal,
    ancestors,
    handler,
    count,
    cgroup,
    delimiter,
    name,
    full_list,
    full,
    pgroup,
    group,
    icase,
    newest,
    oldest,
    older,
    parent,
    session,
    terminal,
    euid,
    uid,
    inverse,
    threads,
    exact,
    pidfile,
    lock,
    echo,
    ns,
    nslist,
    queue,
    states,
    help,
    version,
};
const P = core.opts.Parser(O);

const common = [_]P.Opt{
    .{ .id = .signal, .l = "signal", .arg = .required },
    .{ .id = .ancestors, .s = 'A', .l = "ignore-ancestors" },
    .{ .id = .handler, .s = 'H', .l = "require-handler" },
    .{ .id = .count, .s = 'c', .l = "count" },
    .{ .id = .cgroup, .l = "cgroup", .arg = .required },
    .{ .id = .full, .s = 'f', .l = "full" },
    .{ .id = .pgroup, .s = 'g', .l = "pgroup", .arg = .required },
    .{ .id = .group, .s = 'G', .l = "group", .arg = .required },
    .{ .id = .icase, .s = 'i', .l = "ignore-case" },
    .{ .id = .newest, .s = 'n', .l = "newest" },
    .{ .id = .oldest, .s = 'o', .l = "oldest" },
    .{ .id = .older, .s = 'O', .l = "older", .arg = .required },
    .{ .id = .parent, .s = 'P', .l = "parent", .arg = .required },
    .{ .id = .session, .s = 's', .l = "session", .arg = .required },
    .{ .id = .terminal, .s = 't', .l = "terminal", .arg = .required },
    .{ .id = .euid, .s = 'u', .l = "euid", .arg = .required },
    .{ .id = .uid, .s = 'U', .l = "uid", .arg = .required },
    .{ .id = .exact, .s = 'x', .l = "exact" },
    .{ .id = .pidfile, .s = 'F', .l = "pidfile", .arg = .required },
    .{ .id = .lock, .s = 'L', .l = "logpidfile" },
    .{ .id = .ns, .l = "ns", .arg = .required },
    .{ .id = .nslist, .l = "nslist", .arg = .required },
    .{ .id = .states, .s = 'r', .l = "runstates", .arg = .required },
    .{ .id = .help, .s = 'h', .l = "help" },
    .{ .id = .version, .s = 'V', .l = "version" },
};
const for_pgrep = common ++ [_]P.Opt{
    .{ .id = .delimiter, .s = 'd', .l = "delimiter", .arg = .required },
    .{ .id = .name, .s = 'l', .l = "list-name" },
    .{ .id = .full_list, .s = 'a', .l = "list-full" },
    .{ .id = .inverse, .s = 'v', .l = "inverse" },
    .{ .id = .threads, .s = 'w', .l = "lightweight" },
};
const for_pkill = common ++ [_]P.Opt{
    .{ .id = .echo, .s = 'e', .l = "echo" },
    .{ .id = .queue, .s = 'q', .l = "queue", .arg = .required },
    // Without a short form, which is too easily typed by accident.
    .{ .id = .inverse, .l = "inverse" },
};

/// What a process must be. Null means "any".
const Want = struct {
    regex: ?core.regex.Regex = null,
    full: bool = false,
    exact: bool = false,
    inverse: bool = false,
    pick: enum { all, newest, oldest } = .all,
    older: ?u64 = null,
    pid: ?i64 = null,
    ppids: ?[]const i64 = null,
    pgrps: ?[]const i64 = null,
    sessions: ?[]const i64 = null,
    rgids: ?[]const i64 = null,
    euids: ?[]const i64 = null,
    ruids: ?[]const i64 = null,
    terminals: ?[]const []const u8 = null,
    cgroups: ?[]const []const u8 = null,
    states: ?[]const u8 = null,
    /// Signal that the process must have a handler for.
    handler: ?u8 = null,
    ns_pid: ?i32 = null,
    ns: []const []const u8 = &namespaces,
    ignore: []const i32 = &.{},
};

const namespaces = [_][]const u8{ "ipc", "mnt", "net", "pid", "user", "uts" };

var usage_text: []const u8 = "";

fn usage() noreturn {
    core.errOut().write(usage_text);
    core.exit(usage_status);
}

fn usageHint(_: []const []const u8) void {
    usage();
}

/// The whole of pgrep or pkill.
pub fn main(comptime mode: Mode, comptime help: []const u8, given: []const []const u8) u8 {
    usage_text = help;
    core.write_error_status = 1;
    var args = given;
    var signal: u8 = core.proc.sig("TERM");
    if (mode == .pkill) if (takeSignal(&args)) |s| {
        signal = s;
    };
    var w: Want = .{};
    var criteria = false;
    var need_handler = false;
    var ancestors = false;
    var pidfile: ?[]const u8 = null;
    var locked = false;
    var count = false;
    var echo = false;
    var names = false;
    var lines = false;
    var threads = false;
    var icase = false;
    var delimiter: []const u8 = "\n";
    var value: ?i32 = null;

    var p: P = .init(args, if (mode == .pgrep) &for_pgrep else &for_pkill);
    p.hint = usageHint;
    p.usage_status = usage_status;
    while (p.next()) |o| {
        switch (o.id) {
            .pidfile, .group, .parent, .uid, .pgroup, .newest, .oldest, .older, .session, .terminal, .euid, .ns, .states, .cgroup, .handler => criteria = true,
            else => {},
        }
        switch (o.id) {
            .signal => signal = signalNumber(o.value.?) orelse {
                core.errOut().print("Unknown signal \"{s}\".", .{o.value.?});
                usage();
            },
            .ancestors => ancestors = true,
            .handler => need_handler = true,
            .count => count = true,
            .cgroup => w.cgroups = strings(o.value.?),
            .delimiter => delimiter = o.value.?,
            .name => names = true,
            .full_list => lines = true,
            .full => w.full = true,
            .pgroup => w.pgrps = numbers(o.value.?, .pgroup),
            .group => w.rgids = numbers(o.value.?, .group),
            .icase => icase = true,
            .newest, .oldest => {
                if (w.pick != .all or w.inverse) usage();
                w.pick = if (o.id == .newest) .newest else .oldest;
            },
            .older => w.older = std.fmt.parseInt(u64, o.value.?, 10) catch {
                core.warn("not a number: {s}", .{o.value.?});
                core.exit(usage_status);
            },
            .parent => w.ppids = numbers(o.value.?, .number),
            .session => w.sessions = numbers(o.value.?, .session),
            .terminal => w.terminals = strings(o.value.?),
            .euid => w.euids = numbers(o.value.?, .user),
            .uid => w.ruids = numbers(o.value.?, .user),
            .inverse => {
                if (w.pick != .all or w.inverse) usage();
                w.inverse = true;
            },
            .threads => threads = true,
            .exact => w.exact = true,
            .pidfile => pidfile = o.value,
            .lock => locked = true,
            .echo => echo = true,
            .ns => w.ns_pid = std.fmt.parseInt(i32, o.value.?, 10) catch {
                core.warn("not a number: {s}", .{o.value.?});
                core.exit(usage_status);
            },
            .nslist => {
                w.ns = strings(o.value.?);
                for (w.ns) |n| {
                    for (namespaces) |k| {
                        if (std.mem.eql(u8, k, n)) break;
                    } else usage();
                }
            },
            .queue => value = std.fmt.parseInt(i32, o.value.?, 10) catch usage(),
            .states => w.states = o.value,
            .help => core.help(),
            .version => core.version(),
        }
    }
    if (locked and pidfile == null) tryHelp(usage_status, "-L without -F makes no sense");
    if (pidfile) |f| w.pid = readPidfile(f, locked) orelse tryHelp(1, "pidfile not valid");
    const operands = p.operands.items;
    if (operands.len > 1) tryHelp(usage_status, "only one pattern can be provided");
    if (operands.len == 0 and !criteria) tryHelp(usage_status, "no matching criteria specified");
    if (need_handler) w.handler = signal;
    if (operands.len == 1) {
        // An empty pattern fits every process, and is what an unset variable gives.
        if (mode == .pkill and operands[0].len == 0) tryHelp(usage_status, "the pattern is empty");
        w.regex = core.regex.Regex.compile(core.arena, operands[0], .{ .syntax = .extended, .icase = icase, .utf8 = core.utf8 }) catch |e|
            core.die(usage_status, "regex error: {s}", .{core.regex.message(e)});
    }
    if (ancestors) w.ignore = ancestry();

    const found = select(&w, threads);
    if (found.len == 0 and !w.full and operands.len == 1 and isLongName(operands[0])) {
        core.warn("pattern that searches for process name longer than 15 characters will result in zero matches\n" ++
            "Try `{s} -f' option to match against the complete command line.", .{core.name});
    }
    if (mode == .pgrep) {
        if (count) {
            out.print("{d}\n", .{found.len});
        } else for (found, 0..) |x, i| {
            out.print("{d}", .{x.pid});
            if (lines or names) {
                out.byte(' ');
                out.write(if (lines) commandLine(&x) else printable(x.stat.comm));
            }
            out.write(if (i + 1 == found.len) "\n" else delimiter);
        }
        return if (found.len == 0) 1 else 0;
    }
    var done = false;
    for (found) |x| {
        const r = if (value) |v| host.sigqueue(x.pid, signal, v) else sys.kill(x.pid, signal);
        if (r) |_| {
            done = true;
            if (echo) out.print("{s} killed (pid {d})\n", .{ printable(x.stat.comm), x.pid });
        } else |e| switch (e) {
            // It has ended by itself since.
            error.ESRCH => {},
            else => core.fail(e, "killing pid {d} failed", .{x.pid}),
        }
    }
    if (count) out.print("{d}\n", .{found.len});
    return if (done) 0 else 1;
}

fn tryHelp(status: u8, comptime what: []const u8) noreturn {
    core.die(status, what ++ "\nTry `{s} --help' for more information.", .{core.name});
}

// ── Signals ─────────────────────────────────────────────────────────────────

/// A signal by number or name; "NULL" is 0.
pub fn signalNumber(s: []const u8) ?u8 {
    if (std.ascii.eqlIgnoreCase(s, "NULL") or std.ascii.eqlIgnoreCase(s, "SIGNULL")) return 0;
    return core.proc.parseSignal(s);
}

/// Take the first "-SIGNAL" before "--" out of the arguments.
pub fn takeSignal(args: *[]const []const u8) ?u8 {
    for (args.*, 0..) |a, i| {
        if (std.mem.eql(u8, a, "--")) return null;
        if (a.len < 2 or a[0] != '-') continue;
        const s = signalNumber(a[1..]) orelse continue;
        args.* = std.mem.concat(core.arena, []const u8, &.{ args.*[0..i], args.*[i + 1 ..] }) catch core.oom();
        return s;
    }
    return null;
}

// ── Lists given to options ──────────────────────────────────────────────────

fn strings(s: []const u8) []const []const u8 {
    if (s.len == 0) usage();
    var r: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |x| r.append(core.arena, x) catch core.oom();
    return r.items;
}

const Kind = enum { number, user, group, pgroup, session };

fn numbers(s: []const u8, kind: Kind) []const i64 {
    const words = strings(s);
    const r = core.alloc(i64, words.len);
    for (words, r) |x, *n| n.* = number(x, kind) orelse {
        const what = switch (kind) {
            .number => "not a number",
            .user => "invalid user name",
            .group => "invalid group name",
            .pgroup => "invalid process group",
            .session => "invalid session id",
        };
        core.warn("{s}: {s}", .{ what, x });
        core.exit(usage_status);
    };
    return r;
}

fn number(s: []const u8, kind: Kind) ?i64 {
    const n = std.fmt.parseInt(i64, s, 10) catch return switch (kind) {
        .user => (core.users.byName(s) orelse return null).uid,
        .group => (core.users.groupByName(s) orelse return null).gid,
        else => null,
    };
    if (n != 0) return n;
    return switch (kind) {
        .pgroup => (procfs.read(sys.getpid()) orelse return null).stat.pgrp,
        .session => sys.getsid(0) catch null,
        else => 0,
    };
}

/// The process id in a file, or null if the file does not simply hold one.
fn readPidfile(path: []const u8, locked: bool) ?i64 {
    const fd = sys.open(path, .{ .nonblock = true, .noctty = true }) catch return null;
    defer sys.close(fd);
    const st = sys.fstat(fd) catch return null;
    if (!st.isReg()) return null;
    if (locked and !host.isLocked(fd)) return null;
    var b: [12]u8 = undefined;
    const t = b[0 .. sys.readFull(fd, &b) catch return null];
    const s = std.mem.trimStart(u8, t, " \t\n");
    const n = std.mem.indexOfAny(u8, s, " \t\r\n") orelse s.len;
    const pid = std.fmt.parseInt(i32, s[0..n], 10) catch return null;
    // A number cut short by the end of the buffer would be another process.
    if (pid < 1 or (n == s.len and t.len == b.len)) return null;
    return pid;
}

// ── Choosing ────────────────────────────────────────────────────────────────

fn select(w: *Want, threads: bool) []Process {
    const all = procfs.all() catch |e| core.dieErr(fatal_status, e, "cannot read /proc", .{});
    const uptime = procfs.uptime() orelse 0;
    const me = sys.getpid();
    const ref: ?Spaces = if (w.ns_pid) |n| spaces(n, w.ns) orelse
        core.die(fatal_status, "Error reading reference namespace information", .{}) else null;
    var r: std.ArrayListUnmanaged(Process) = .empty;
    for (all) |x| {
        // With threads, those of a process follow it; its first has the same id.
        var ids: []const i32 = &.{x.pid};
        if (threads) ids = threadsOf(x.pid);
        for (ids) |id| {
            if (id == me or std.mem.indexOfScalar(i32, w.ignore, id) != null) continue;
            const t = if (id == x.pid) x else procfs.read(id) orelse continue;
            if (fits(w, &t, x.pid, uptime, ref) == w.inverse) continue;
            if (w.pick != .all and r.items.len > 0) {
                const old = r.items[0].stat.start;
                // Ids ascend here, and of two that started together the higher is newer.
                if (if (w.pick == .newest) t.stat.start < old else t.stat.start >= old) continue;
                r.items[0] = t;
                continue;
            }
            r.append(core.arena, t) catch core.oom();
        }
    }
    return r.items;
}

fn fits(w: *Want, x: *const Process, tgid: i32, uptime: u64, ref: ?Spaces) bool {
    if (!isIn(w.ppids, x.stat.ppid) or !isIn(w.pgrps, x.stat.pgrp) or !isIn(w.sessions, x.stat.session)) return false;
    if (!isIn(w.euids, x.euid) or !isIn(w.ruids, x.ruid) or !isIn(w.rgids, x.rgid)) return false;
    if (w.pid) |p| if (p != tgid) return false;
    if (w.older) |s| if ((uptime -| x.stat.start) / procfs.hz < s) return false;
    if (w.states) |s| if (std.mem.indexOfScalar(u8, s, x.stat.state) == null) return false;
    if (w.terminals) |list| {
        var b: [32]u8 = undefined;
        const tty = procfs.ttyName(&b, x.stat.tty);
        for (list) |t| {
            if (std.mem.eql(u8, t, tty)) break;
        } else return false;
    }
    if (w.cgroups) |list| if (!inCgroup(x.pid, list)) return false;
    if (w.handler) |s| if (!handles(x.pid, s)) return false;
    if (ref) |a| {
        const b = spaces(x.pid, w.ns) orelse return false;
        if (!std.mem.eql(u64, a[0..w.ns.len], b[0..w.ns.len])) return false;
    }
    if (w.regex) |*re| {
        const t = if (w.full) commandLine(x) else printable(x.stat.comm);
        return if (w.exact) re.matchesAll(t) else re.matches(t);
    }
    return true;
}

fn isIn(list: ?[]const i64, n: i64) bool {
    return std.mem.indexOfScalar(i64, list orelse return true, n) != null;
}

/// The arguments, or the name in brackets for a kernel thread.
fn commandLine(x: *const Process) []const u8 {
    if (x.cmdline()) |c| return printable(c);
    return std.fmt.allocPrint(core.arena, "[{s}]", .{printable(x.stat.comm)}) catch core.oom();
}

/// Text without characters that would disturb a terminal or a list of lines, which
/// procps replaces by these.
fn printable(s: []const u8) []const u8 {
    const valid = core.utf8 and std.unicode.utf8ValidateSlice(s);
    const r = core.alloc(u8, s.len);
    for (s, r) |c, *d| d.* = if (c == '\n')
        ' '
    else if (c > 127 and !valid)
        '?'
    else if (c < 32 or c == 127)
        @as(u8, if (core.utf8) '?' else '.')
    else
        c;
    return r;
}

fn threadsOf(pid: i32) []const i32 {
    var b: [32]u8 = undefined;
    const path = std.fmt.bufPrint(&b, "/proc/{d}/task", .{pid}) catch unreachable;
    var d = sys.Dir.open(sys.cwd, path, .follow) catch return &.{};
    defer d.deinit();
    var r: std.ArrayListUnmanaged(i32) = .empty;
    while (d.nextChild() catch null) |e| {
        r.append(core.arena, std.fmt.parseInt(i32, e.name, 10) catch continue) catch core.oom();
    }
    std.mem.sort(i32, r.items, {}, std.sort.asc(i32));
    return r.items;
}

/// This process's parent, its parent and so on.
fn ancestry() []const i32 {
    var r: std.ArrayListUnmanaged(i32) = .empty;
    var pid = sys.getppid();
    while (pid > 0) {
        r.append(core.arena, pid) catch core.oom();
        pid = (procfs.read(pid) orelse break).stat.ppid;
    }
    return r.items;
}

fn small(pid: i32, comptime name: []const u8, buf: []u8) ?[]const u8 {
    var b: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&b, "/proc/{d}/" ++ name, .{pid}) catch return null;
    return core.input.readInto(sys.cwd, path, buf) catch null;
}

fn inCgroup(pid: i32, list: []const []const u8) bool {
    var b: [8192]u8 = undefined;
    var it = std.mem.splitScalar(u8, small(pid, "cgroup", &b) orelse return false, '\n');
    while (it.next()) |l| {
        // Only the lines of version 2 start so.
        if (!std.mem.startsWith(u8, l, "0::")) continue;
        for (list) |x| if (std.mem.eql(u8, x, l[3..])) return true;
    }
    return false;
}

fn handles(pid: i32, signal: u8) bool {
    if (signal == 0) return false;
    var b: [8192]u8 = undefined;
    const t = small(pid, "status", &b) orelse return false;
    const key = "\nSigCgt:";
    const i = std.mem.indexOf(u8, t, key) orelse return false;
    const end = std.mem.indexOfScalarPos(u8, t, i + 1, '\n') orelse t.len;
    const mask = std.fmt.parseInt(u64, std.mem.trim(u8, t[i + key.len .. end], " \t"), 16) catch return false;
    return mask >> @intCast(signal - 1) & 1 != 0;
}

const Spaces = [namespaces.len]u64;

fn spaces(pid: i32, names: []const []const u8) ?Spaces {
    var r: Spaces = @splat(0);
    if (names.len > r.len) return null;
    for (names, r[0..names.len]) |n, *x| {
        var b: [64]u8 = undefined;
        const st = sys.stat(std.fmt.bufPrint(&b, "/proc/{d}/ns/{s}", .{ pid, n }) catch return null) catch return null;
        x.* = st.ino;
    }
    return r;
}

/// A plain word longer than the name that the kernel keeps can match nothing.
fn isLongName(s: []const u8) bool {
    return s.len > 15 and std.mem.indexOfAny(u8, s, "|[") == null;
}

test "taking the signal out of the arguments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    core.arena = arena.allocator();
    var a: []const []const u8 = &.{ "-x", "-HUP", "name", "-9" };
    try std.testing.expectEqual(1, takeSignal(&a).?);
    try std.testing.expectEqual(3, a.len);
    try std.testing.expectEqualStrings("-9", a[2]);
    a = &.{ "--", "-9" };
    try std.testing.expectEqual(null, takeSignal(&a));
    a = &.{ "-BOGUS", "-", "-x" };
    try std.testing.expectEqual(null, takeSignal(&a));
    // signal(7): numbers and names, with or without SIG, in any case.
    try std.testing.expectEqual(9, signalNumber("sigkill").?);
    try std.testing.expectEqual(0, signalNumber("0").?);
    try std.testing.expectEqual(null, signalNumber("99"));
    try std.testing.expectEqual(null, signalNumber(""));
}

test "names safe to print" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    core.arena = arena.allocator();
    try std.testing.expectEqualStrings("a b.?", printable("a\nb\x1b\xe9"));
}
