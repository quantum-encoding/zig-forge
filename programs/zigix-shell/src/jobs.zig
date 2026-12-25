//! Jobs: what the shell started, how it ended or stopped, and who has the terminal.
const std = @import("std");
const sysm = @import("sys.zig");
const shell = @import("shell.zig");
const Shell = shell.Shell;
const Error = shell.Error;
const Pid = sysm.Pid;
const Allocator = std.mem.Allocator;

pub const Proc = struct { pid: Pid, status: ?sysm.Status = null };

pub const State = enum { running, stopped, done };

pub const Job = struct {
    id: u32,
    group: Pid,
    procs: []Proc,
    text: []const u8,
    /// Grows with each start and stop: the current job is the latest.
    turn: u64 = 0,
    /// The user knows of its present state.
    told: bool = false,
    /// Told finished: no longer listed, but `wait` still knows its status.
    past: bool = false,

    pub fn state(j: *const Job) State {
        var stopped = false;
        for (j.procs) |p| {
            const s = p.status orelse return .running;
            if (s == .stopped) stopped = true;
        }
        return if (stopped) .stopped else .done;
    }

    pub fn last(j: *const Job) sysm.Status {
        return j.procs[j.procs.len - 1].status orelse .{ .exited = 0 };
    }

    fn holds(j: *const Job, pid: Pid) bool {
        for (j.procs) |p| if (p.pid == pid) return true;
        return false;
    }
};

/// Finished jobs whose status is kept for `wait`.
const max_finished = 1024;

pub const Table = struct {
    list: std.ArrayList(*Job) = .empty,
    /// The job being waited for in the foreground, if it is not in the list.
    front: ?*Job = null,
    turns: u64 = 0,
    /// The list is the parent shell's: `jobs` shows it, nothing here can be waited for.
    inherited: bool = false,

    pub fn deinit(t: *Table, gpa: Allocator) void {
        for (t.list.items) |j| destroy(gpa, j);
        t.list.deinit(gpa);
    }

    fn destroy(gpa: Allocator, j: *Job) void {
        gpa.free(j.procs);
        gpa.free(j.text);
        gpa.destroy(j);
    }

    fn drop(t: *Table, gpa: Allocator, i: usize) void {
        destroy(gpa, t.list.orderedRemove(i));
    }

    /// Record what `wait` said of a child.
    pub fn note(t: *Table, w: sysm.Wait) void {
        if (t.front) |j| if (record(t, j, w)) return;
        if (t.inherited) return;
        // A process number may have been used before: the latest job has it.
        var i = t.list.items.len;
        while (i > 0) {
            i -= 1;
            if (record(t, t.list.items[i], w)) return;
        }
    }

    fn record(t: *Table, j: *Job, w: sysm.Wait) bool {
        for (j.procs) |*p| {
            if (p.pid != w.pid) continue;
            if (p.status) |s| if (s == .exited or s == .signaled) continue;
            const old_state = j.state();
            p.status = if (w.status == .continued) null else w.status;
            if (j.state() != old_state) {
                j.told = false;
                if (j.state() == .stopped) {
                    t.turns += 1;
                    j.turn = t.turns;
                }
            }
            return true;
        }
        return false;
    }

    fn add(t: *Table, gpa: Allocator, pids: []const Proc, group: Pid, text: []const u8) Error!*Job {
        if (t.inherited) {
            for (t.list.items) |j| destroy(gpa, j);
            t.list.clearRetainingCapacity();
            t.inherited = false;
        }
        var finished: usize = 0;
        for (t.list.items) |j| finished += @intFromBool(j.state() == .done);
        if (finished >= max_finished) for (t.list.items, 0..) |j, i| if (j.state() == .done) {
            t.drop(gpa, i);
            break;
        };
        var id: u32 = 0;
        for (t.list.items) |j| if (!j.past) {
            id = @max(id, j.id);
        };
        const j = try gpa.create(Job);
        errdefer gpa.destroy(j);
        t.turns += 1;
        const procs = try gpa.dupe(Proc, pids);
        errdefer gpa.free(procs);
        j.* = .{ .id = id + 1, .group = group, .procs = procs, .text = try oneLine(gpa, text), .turn = t.turns };
        errdefer gpa.free(j.text);
        try t.list.append(gpa, j);
        return j;
    }

    fn oneLine(gpa: Allocator, text: []const u8) Error![]const u8 {
        const s = try gpa.dupe(u8, text[0..@min(text.len, 200)]);
        for (s) |*c| if (c.* < ' ') {
            c.* = ' ';
        };
        return s;
    }

    /// The current job (rank 0) or the previous one (rank 1): stopped ones come first.
    fn ranked(t: *Table, rank: usize) ?*Job {
        var best: ?*Job = null;
        for (0..rank + 1) |_| {
            const above = best;
            best = null;
            for (t.list.items) |j| {
                if (j.past) continue;
                if (above) |a| if (!before(a, j)) continue;
                if (best == null or before(j, best.?)) best = j;
            }
            if (best == null) return null;
        }
        return best;
    }

    fn before(a: *const Job, b: *const Job) bool {
        const x = a.state() == .stopped;
        const y = b.state() == .stopped;
        if (x != y) return x;
        return a.turn > b.turn;
    }

    /// The job a `%` operand names.
    pub fn find(t: *Table, spec: []const u8) error{ Ambiguous, NoSuchJob }!*Job {
        const s = if (spec.len > 0 and spec[0] == '%') spec[1..] else spec;
        if (s.len == 0 or std.mem.eql(u8, s, "%") or std.mem.eql(u8, s, "+")) return t.ranked(0) orelse error.NoSuchJob;
        if (std.mem.eql(u8, s, "-")) return t.ranked(1) orelse t.ranked(0) orelse error.NoSuchJob;
        if (std.fmt.parseInt(u32, s, 10)) |n| {
            for (t.list.items) |j| if (j.id == n and !j.past) return j;
            return error.NoSuchJob;
        } else |_| {}
        var hit: ?*Job = null;
        for (t.list.items) |j| {
            if (j.past) continue;
            const yes = if (s[0] == '?') std.mem.indexOf(u8, j.text, s[1..]) != null else std.mem.startsWith(u8, j.text, s);
            if (!yes) continue;
            if (hit != null) return error.Ambiguous;
            hit = j;
        }
        return hit orelse error.NoSuchJob;
    }

    pub fn byPid(t: *Table, pid: Pid) ?*Job {
        if (t.inherited) return null;
        var i = t.list.items.len;
        while (i > 0) {
            i -= 1;
            if (t.list.items[i].holds(pid)) return t.list.items[i];
        }
        return null;
    }
};

pub fn describe(sh: *Shell, sig: u8) []const u8 {
    const names = std.StaticStringMap([]const u8).initComptime(.{
        .{ "HUP", "Hangup" },                 .{ "INT", "Interrupt" },                .{ "QUIT", "Quit" },
        .{ "ILL", "Illegal instruction" },    .{ "TRAP", "Trace/breakpoint trap" },   .{ "ABRT", "Aborted" },
        .{ "BUS", "Bus error" },              .{ "FPE", "Floating point exception" }, .{ "KILL", "Killed" },
        .{ "USR1", "User defined signal 1" }, .{ "SEGV", "Segmentation fault" },      .{ "USR2", "User defined signal 2" },
        .{ "PIPE", "Broken pipe" },           .{ "ALRM", "Alarm clock" },             .{ "TERM", "Terminated" },
    });
    for (sh.sys.signals) |s| if (s.num == sig) return names.get(s.name) orelse s.name;
    return "Signal";
}

/// Collect what has ended, without waiting.
pub fn reap(sh: *Shell) void {
    while (true) {
        const w = sh.sys.wait(true, sh.jobctl) catch |e| {
            if (e == error.Intr) continue;
            return;
        } orelse return;
        sh.jobs.note(w);
    }
}

/// Wait until the job has ended or, with job control, stopped.
fn settle(sh: *Shell, j: *Job) void {
    while (j.state() == .running) {
        const w = sh.sys.wait(false, sh.jobctl) catch |e| {
            if (e == error.Intr) continue;
            // They are no children of this shell any more.
            for (j.procs) |*p| if (p.status == null) {
                p.status = .{ .exited = 127 };
            };
            return;
        } orelse continue;
        sh.jobs.note(w);
    }
}

fn statusOf(sh: *Shell, j: *const Job) u8 {
    if (sh.opts.pipefail) {
        var i = j.procs.len;
        while (i > 0) {
            i -= 1;
            const c = (j.procs[i].status orelse sysm.Status{ .exited = 0 }).code();
            if (c != 0) return c;
        }
        return 0;
    }
    if (j.state() == .stopped) for (j.procs) |p| if (p.status) |s| if (s == .stopped) return s.code();
    return j.last().code();
}

/// Wait for a job just started, and take the terminal back.
pub fn foreground(sh: *Shell, pids: []const Pid, group: Pid, text: []const u8) Error!void {
    const procs = try sh.stk.allocator().alloc(Proc, pids.len);
    for (pids, procs) |p, *q| q.* = .{ .pid = p };
    var j: Job = .{ .id = 0, .group = group, .procs = procs, .text = text };
    const outer = sh.jobs.front;
    sh.jobs.front = &j;
    settle(sh, &j);
    sh.jobs.front = outer;
    var kept: ?*Job = null;
    if (j.state() == .stopped) {
        kept = try sh.jobs.add(sh.gpa, procs, group, text);
        for (kept.?.procs, procs) |*a, b| a.* = b;
    }
    try after(sh, kept orelse &j);
}

/// What follows a job's time in the foreground, whether it ended or stopped.
fn after(sh: *Shell, j: *Job) Error!void {
    sh.status = statusOf(sh, j);
    const stopped = j.state() == .stopped;
    const signal: ?u8 = if (!stopped) switch (j.last()) {
        .signaled => |s| s.sig,
        else => null,
    } else null;
    if (sh.jobctl and sh.tty >= 0) {
        sh.sys.tcsetpgrp(sh.tty, sh.pgrp) catch {};
        // One that was cut short may have left the terminal as it needed it.
        if (stopped or signal != null) sh.sys.restoreTty(sh.tty) else if (sh.opts.interactive) sh.sys.saveTty(sh.tty);
    }
    if (stopped) {
        if (sh.opts.interactive) {
            sh.writeAll(2, "\n") catch {};
            try show(sh, j, .plain, 2);
        }
        j.told = true;
        return;
    }
    const sig = signal orelse return;
    if (sig == sh.sys.n.int) {
        // The user meant the whole line. Without job control the shell had the signal too;
        // with it, a trap here is not for what another process group got.
        if (sh.opts.interactive) {
            sh.writeAll(2, "\n") catch {};
            if (sh.jobctl) return error.Interrupted;
        } else if (sh.jobctl and sh.signals[sig].trap == null) sh.sys.kill(sh.sys.getpid(), sig) catch {};
        return;
    }
    if (sig == sh.sys.n.pipe) return;
    const core = j.last().signaled.core;
    const m = sh.stk.mark();
    defer sh.stk.release(m);
    const line = std.fmt.allocPrint(sh.stk.allocator(), "{s}{s}\n", .{ describe(sh, sig), if (core) " (core dumped)" else "" }) catch return;
    sh.writeAll(2, line) catch {};
}

/// A job started with `&`.
pub fn start(sh: *Shell, pid: Pid, group: Pid, text: []const u8) Error!void {
    const j = try sh.jobs.add(sh.gpa, &.{.{ .pid = pid }}, group, text);
    sh.last_bg = pid;
    if (sh.opts.interactive and !sh.subshell) {
        var buf: [48]u8 = undefined;
        sh.writeAll(2, std.fmt.bufPrint(&buf, "[{d}] {d}\n", .{ j.id, pid }) catch return) catch {};
    }
}

pub const Style = enum { plain, long, pids };

pub fn show(sh: *Shell, j: *Job, style: Style, fd: sysm.Fd) Error!void {
    const m = sh.stk.mark();
    defer sh.stk.release(m);
    const a = sh.stk.allocator();
    var line: std.ArrayList(u8) = .empty;
    if (style == .pids) {
        try line.print(a, "{d}\n", .{j.procs[0].pid});
    } else {
        const mark: u8 = if (sh.jobs.ranked(0) == j) '+' else if (sh.jobs.ranked(1) == j) '-' else ' ';
        try line.print(a, "[{d}] {c} ", .{ j.id, mark });
        if (style == .long) try line.print(a, "{d} ", .{j.procs[0].pid});
        const what: []const u8 = switch (j.state()) {
            .running => "Running",
            .stopped => for (j.procs) |p| {
                if (p.status) |s| if (s == .stopped) break try std.fmt.allocPrint(a, "Stopped (SIG{s})", .{signalName(sh, s.stopped)});
            } else "Stopped",
            .done => switch (j.last()) {
                .exited => |c| if (c == 0) "Done" else try std.fmt.allocPrint(a, "Done({d})", .{c}),
                .signaled => |s| try std.fmt.allocPrint(a, "{s}{s}", .{ describe(sh, s.sig), if (s.core) " (core dumped)" else "" }),
                else => "Done",
            },
        };
        try line.print(a, "{s:<24}{s}\n", .{ what, j.text });
    }
    if (fd == 1) try sh.put(line.items) else sh.writeAll(fd, line.items) catch {};
}

pub fn signalName(sh: *Shell, sig: u8) []const u8 {
    for (sh.sys.signals) |s| if (s.num == sig) return s.name;
    return "?";
}

/// Before a prompt: tell of jobs that have ended or stopped.
pub fn report(sh: *Shell) Error!void {
    reap(sh);
    for (sh.jobs.list.items) |j| {
        if (j.told or j.past or j.state() == .running) continue;
        try show(sh, j, .plain, 2);
        j.told = true;
        if (j.state() == .done) j.past = true;
    }
}

/// `jobs`, for one job or all.
pub fn list(sh: *Shell, only: ?*Job, style: Style) Error!void {
    if (!sh.jobs.inherited) reap(sh);
    for (sh.jobs.list.items) |j| {
        if (j.past or (only != null and only != j)) continue;
        try show(sh, j, style, 1);
        j.told = true;
        if (j.state() == .done and style != .pids and !sh.jobs.inherited) j.past = true;
    }
}

const Waited = enum { child, none, signal };

/// Wait for any child to change, or for a signal that has a trap.
fn waitAny(sh: *Shell) Waited {
    const chld = sh.sys.n.chld;
    const old = sh.sys.sigaction(chld, .catch_it) catch .default;
    sh.sys.sigBlock(true);
    defer {
        sh.sys.sigBlock(false);
        if (old != .catch_it) _ = sh.sys.sigaction(chld, old) catch {};
    }
    while (true) {
        if (sh.sys.wait(true, sh.jobctl)) |got| {
            if (got) |w| {
                sh.jobs.note(w);
                return .child;
            }
        } else |e| if (e != error.Intr) return .none;
        for (1..sysm.max_signal) |i| if (sysm.pending[i]) {
            const s = &sh.signals[i];
            if (s.trap != null and !s.stale and s.trap.?.len > 0) return .signal;
            if (i == sh.sys.n.int and sh.opts.interactive) return .signal;
        };
        sh.sys.sigSuspend();
    }
}

fn interrupted(sh: *Shell) Error!u8 {
    for (1..sysm.max_signal) |i| if (sysm.pending[i] and i != sh.sys.n.chld) {
        const code: u8 = @intCast(128 + i);
        try sh.poll();
        return code;
    };
    try sh.poll();
    return 128 + sh.sys.n.chld;
}

/// `wait` without operands.
pub fn waitAll(sh: *Shell) Error!u8 {
    if (sh.jobs.inherited) return 0;
    while (true) {
        const busy = for (sh.jobs.list.items) |j| {
            if (j.state() == .running) break true;
        } else false;
        if (!busy) break;
        switch (waitAny(sh)) {
            .child => {},
            .none => for (sh.jobs.list.items) |j| lost(j),
            .signal => return interrupted(sh),
        }
    }
    var i: usize = 0;
    while (i < sh.jobs.list.items.len) {
        const j = sh.jobs.list.items[i];
        if (j.state() == .done and (j.told or !sh.opts.interactive)) sh.jobs.drop(sh.gpa, i) else i += 1;
    }
    return 0;
}

fn lost(j: *Job) void {
    for (j.procs) |*p| if (p.status == null) {
        p.status = .{ .exited = 127 };
    };
}

/// `wait` for one job, or for one process of it.
pub fn waitFor(sh: *Shell, j: *Job, pid: ?Pid) Error!u8 {
    const p: *Proc = for (j.procs) |*x| {
        if (x.pid == pid) break x;
    } else &j.procs[j.procs.len - 1];
    while (p.status == null or p.status.? == .stopped) switch (waitAny(sh)) {
        .child => {},
        .none => lost(j),
        .signal => return interrupted(sh),
    };
    const code = p.status.?.code();
    if (j.state() == .done) {
        j.told = true;
        j.past = true;
    }
    return code;
}

/// Let a stopped job go on, in the foreground or not.
pub fn go(sh: *Shell, j: *Job, front: bool) Error!void {
    if (front) {
        try sh.print("{s}\n", .{j.text});
        sh.flush();
        if (sh.tty >= 0) sh.sys.tcsetpgrp(sh.tty, j.group) catch {};
    } else try sh.print("[{d}] {s}\n", .{ j.id, j.text });
    for (j.procs) |*p| if (p.status) |s| if (s == .stopped) {
        p.status = null;
    };
    sh.jobs.turns += 1;
    j.turn = sh.jobs.turns;
    j.told = false;
    sh.sys.kill(-j.group, sh.sys.n.cont) catch {};
    if (!front) {
        sh.last_bg = j.procs[j.procs.len - 1].pid;
        return;
    }
    settle(sh, j);
    try after(sh, j);
    if (j.state() == .done) for (sh.jobs.list.items, 0..) |x, i| if (x == j) {
        sh.jobs.drop(sh.gpa, i);
        break;
    };
}

/// Turn job control on or off: `set -m`.
pub fn enable(sh: *Shell, on: bool) void {
    if (on == sh.jobctl) return;
    if (!on) {
        leave(sh);
        sh.jobctl = false;
        if (sh.tty >= 0) sh.sys.close(sh.tty);
        sh.tty = -1;
        sh.applyOwnSignals();
        return;
    }
    sh.tty = -1;
    if (sh.sys.open("/dev/tty", .{ .write = true, .cloexec = true, .noctty = true }, 0)) |fd| {
        sh.tty = sh.sys.dupHigh(fd, 10) catch -1;
        sh.sys.close(fd);
    } else |_| for ([_]sysm.Fd{ 2, 0, 1 }) |fd| {
        if (!sh.sys.isatty(fd)) continue;
        sh.tty = sh.sys.dupHigh(fd, 10) catch -1;
        break;
    }
    // Started in the background: wait to be brought to the front. SIGTTIN does nothing to a
    // group that no one can bring there, so the tries are counted.
    if (sh.tty >= 0) for (0..16) |_| {
        const owner = sh.sys.tcgetpgrp(sh.tty) catch {
            sh.sys.close(sh.tty);
            sh.tty = -1;
            break;
        };
        if (owner == sh.sys.getpgrp()) break;
        // The owner may be gone, having left the terminal to nobody.
        if (owner <= 1) break;
        sh.sys.kill(-owner, 0) catch |e| if (e == error.Srch) break;
        sh.sys.kill(0, sh.sys.n.ttin) catch break;
    };
    sh.jobctl = true;
    sh.applyOwnSignals();
    if (sh.tty < 0) return;
    sh.initial_pgrp = sh.sys.getpgrp();
    sh.sys.setpgid(0, 0) catch {};
    sh.pgrp = sh.sys.getpgrp();
    sh.sys.tcsetpgrp(sh.tty, sh.pgrp) catch {};
    sh.sys.saveTty(sh.tty);
}

/// Give the terminal back to who had it before this shell.
pub fn leave(sh: *Shell) void {
    if (!sh.jobctl or sh.tty < 0 or sh.initial_pgrp == sh.pgrp) return;
    sh.sys.tcsetpgrp(sh.tty, sh.initial_pgrp) catch {};
    sh.sys.setpgid(0, sh.initial_pgrp) catch {};
    sh.pgrp = sh.initial_pgrp;
}

pub fn anyStopped(sh: *Shell) bool {
    for (sh.jobs.list.items) |j| if (!j.past and j.state() == .stopped) return true;
    return false;
}
