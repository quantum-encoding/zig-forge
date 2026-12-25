//! Runs recipes: one job for each target, a line at a time, with the job slots shared
//! between all makes of a build.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const vars = @import("vars.zig");
const files = @import("files.zig");
const expand = @import("expand.zig");
const shell = @import("shell.zig");
const sysm = @import("sys.zig");
const update = @import("update.zig");
const auto = @import("automatic.zig");
const archive = @import("archive.zig");
const Make = make.Make;
const Error = make.Error;
const File = files.File;
const Time = files.Time;
const List = text.List;

/// One line to run. An expansion may give several for one line of the recipe.
const Text = struct { source: usize, text: []const u8 };

const Child = struct {
    file: *File,
    lines: []const Text,
    next: usize = 0,
    pid: sysm.Pid = -1,
    env: ?vars.Environment = null,
    held: make.Held = .{},
    /// A token that goes back when the job ends.
    token: ?u8 = null,
    ignore: bool = false,
    recursive: bool = false,
    /// Its failure is no error, as it was when it started.
    optional: bool = false,
    good_stdin: bool = false,
    deleted: bool = false,
    /// The line being run, for messages.
    offset: usize = 0,
    /// Set when a line could not be started.
    code: ?u8 = null,
};

pub const Jobs = struct {
    list: std.ArrayList(*Child) = .empty,
    /// At most this many at once; 0: any number.
    slots: usize = 1,
    /// Tokens for all jobs but one come from here.
    read: sysm.Fd = -1,
    write: sysm.Fd = -1,
    fifo: ?[:0]const u8 = null,
    /// This make laid out the tokens.
    owner: bool = false,
    bad_stdin: sysm.Fd = -1,
    lock: sysm.Fd = -1,
    lock_file: ?[:0]const u8 = null,
    dying: bool = false,
    waiting_said: bool = false,
    /// Tokens held by jobs.
    tokens: usize = 0,
};

/// Splits a recipe into lines; a backslash joins the next one.
pub fn chop(m: *Make, c: *files.Commands) Error!void {
    if (c.lines != null) return;
    const a = m.arena();
    var list: std.ArrayList(files.Line) = .empty;
    const body = if (c.text.len > 0 and c.text[c.text.len - 1] == '\n') c.text[0 .. c.text.len - 1] else c.text;
    if (m.one_shell) {
        try list.append(a, flagsOf(m, body, 0));
    } else {
        var from: usize = 0;
        var i: usize = 0;
        var number: usize = 0;
        while (true) {
            const nl = std.mem.indexOfScalarPos(u8, body, i, '\n') orelse body.len;
            var b = nl;
            while (b > from and body[b - 1] == '\\') b -= 1;
            i = nl + 1;
            if (nl < body.len and (nl - b) % 2 == 1) continue;
            const line = body[from..nl];
            try list.append(a, flagsOf(m, line, number));
            // GNU make numbers a recipe's lines as if none were continued.
            number += 1;
            from = i;
            if (nl == body.len) break;
        }
    }
    for (list.items) |l| if (l.recursive) {
        c.any_recursive = true;
    };
    c.lines = list.items;
}
fn flagsOf(m: *Make, line: []const u8, offset: usize) files.Line {
    var l: files.Line = .{ .text = line, .offset = offset, .recursive = false, .silent = false, .ignore = false };
    _ = m;
    _ = prefixes(&l, line);
    if (std.mem.indexOf(u8, line, "$(MAKE)") != null or std.mem.indexOf(u8, line, "${MAKE}") != null) l.recursive = true;
    return l;
}
/// Reads `@`, `-` and `+` and returns what is behind them.
fn prefixes(l: *files.Line, line: []const u8) []const u8 {
    for (line, 0..) |b, i| switch (b) {
        '@' => l.silent = true,
        '-' => l.ignore = true,
        '+' => l.recursive = true,
        else => if (!text.isSpace(b)) return line[i..],
    };
    return "";
}

/// Joins continued lines inside of references, and takes the recipe prefix off the
/// continued ones.
fn prepare(a: std.mem.Allocator, line: []const u8, prefix: u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, line, '\n') == null) return line;
    var out: List = .empty;
    var i: usize = 0;
    var ref_end: usize = 0;
    while (i < line.len) {
        const b = line[i];
        if (b == '$' and i + 1 < line.len and i >= ref_end) {
            const open = line[i + 1];
            if (open == '(' or open == '{') {
                ref_end = expand.closer(line, i + 2, open, if (open == '(') ')' else '}') orelse line.len;
            } else {
                try out.appendSlice(a, line[i .. i + 2]);
                i += 2;
                continue;
            }
        }
        if (b == '\\' and i + 1 < line.len) {
            if (line[i + 1] == '\n') {
                i += 2;
                if (i <= ref_end) {
                    while (out.items.len > 0 and text.isBlank(out.items[out.items.len - 1])) _ = out.pop();
                    while (i < line.len and text.isBlank(line[i])) i += 1;
                    try out.append(a, ' ');
                    continue;
                }
                try out.appendSlice(a, "\\\n");
                if (i < line.len and line[i] == prefix) i += 1;
                continue;
            }
            try out.appendSlice(a, line[i .. i + 2]);
            i += 2;
            continue;
        }
        try out.append(a, b);
        i += 1;
        if (b == '\n' and i < line.len and line[i] == prefix) i += 1;
    }
    return out.items;
}

/// Starts the recipe of a target that is out of date.
pub fn execute(m: *Make, f: *File) Error!void {
    const c = f.cmds.?;
    for (c.text) |b| {
        if (!text.isSpace(b) and b != '-' and b != '@' and b != '+') break;
    } else {
        // Nothing to run, but the target counts as made.
        f.state = .running;
        f.result = .success;
        // `(%): % ;` leaves it to the archive's own recipe to put the member in.
        f.pretended = m.opt.just_print or m.opt.question or m.opt.touch or archive.split(f.name) != null;
        return finished(m, f, true);
    }
    const scope = try files.linkScope(m, f);
    try auto.define(m, f, scope, f.stem);
    try reap(m, false);

    const child = try m.gpa.create(Child);
    child.* = .{ .file = f, .lines = &.{}, .optional = m.isOptional(f) };
    var kept = false;
    errdefer if (!kept) freeChild(m, child);
    var lines: std.ArrayList(Text) = .empty;
    {
        errdefer {
            for (lines.items) |l| m.gpa.free(l.text);
            lines.deinit(m.gpa);
        }
        const loc = m.loc;
        const old = m.scope;
        defer {
            m.loc = loc;
            m.scope = old;
        }
        m.scope = scope;
        var tmp = m.temporary();
        defer m.done(&tmp);
        for (c.lines.?, 0..) |l, i| {
            m.loc = .{ .file = c.loc.file, .line = c.loc.line + l.offset };
            const x = try expand.alloc(m, try prepare(tmp.allocator(), l.text, c.prefix));
            defer m.gpa.free(x);
            var from: usize = 0;
            var at: usize = 0;
            while (true) {
                const nl = if (m.one_shell) x.len else std.mem.indexOfScalarPos(u8, x, at, '\n') orelse x.len;
                var b = nl;
                while (b > from and x[b - 1] == '\\') b -= 1;
                at = nl + 1;
                if (nl < x.len and (nl - b) % 2 == 1) continue;
                const own = try m.gpa.dupe(u8, x[from..nl]);
                errdefer m.gpa.free(own);
                try lines.append(m.gpa, .{ .source = i, .text = own });
                from = at;
                if (nl == x.len) break;
            }
        }
        child.lines = try lines.toOwnedSlice(m.gpa);
    }
    f.state = .running;
    f.pretended = false;
    for (f.also_make) |x| files.actual(x).state = .running;
    try takeSlot(m, child);
    if (m.debugOn(.why)) try explain(m, f);
    kept = true;
    try m.jobs.list.append(m.gpa, child);
    if (!try run(m, child)) try ended(m, child);
    if (m.jobs.slots == 1 or m.not_parallel or f.not_parallel) while (f.state == .running) try reap(m, true);
}

fn explain(m: *Make, f: *File) Error!void {
    var why: List = .empty;
    defer why.deinit(m.gpa);
    if (f.phony) try why.appendSlice(m.gpa, "target is .PHONY") else if (f.mtime == Time.missing or f.mtime_before == Time.missing) try why.appendSlice(m.gpa, "target does not exist") else if (m.opt.always_make) try why.appendSlice(m.gpa, "-B option") else {
        var tmp: List = .empty;
        defer tmp.deinit(m.gpa);
        if (m.scope.set.get("?")) |_| {}
        const v = f.scope.?.set.get("?");
        if (v != null) try why.appendSlice(m.gpa, v.?.value.items);
        if (why.items.len == 0) try why.appendSlice(m.gpa, "unknown reasons");
    }
    const c = f.cmds.?;
    if (c.loc.line == 0) return m.print("{s}: update target '{s}' due to: {s}\n", .{ c.loc.file, f.name, why.items });
    try m.print("{s}:{d}: update target '{s}' due to: {s}\n", .{ c.loc.file, c.loc.line, f.name, why.items });
}

/// Starts lines until one runs. False: there are no more, or one failed to start.
fn run(m: *Make, child: *Child) Error!bool {
    const f = child.file;
    const c = f.cmds.?;
    while (child.next < child.lines.len) {
        const source = c.lines.?[child.lines[child.next].source];
        var l: files.Line = source;
        const expanded = child.lines[child.next].text;
        child.next += 1;
        const shown = prefixes(&l, expanded);
        child.ignore = l.ignore;
        child.recursive = l.recursive;
        child.offset = source.offset;
        if (m.opt.touch and !l.recursive) {
            f.pretended = true;
            continue;
        }
        var tmp = m.temporary();
        defer m.done(&tmp);
        const a = tmp.allocator();
        const scope = f.scope.?;
        const body = if (m.one_shell) try oneShell(m, a, scope, shown) else shown;
        if (shell.isBlank(body)) {
            if ((m.opt.just_print or m.opt.question) and !l.recursive) f.pretended = true;
            continue;
        }
        const cmd = try shell.command(m, a, scope, body, m.one_shell, l.ignore) orelse continue;
        if (m.opt.question and !l.recursive) {
            f.result = .question;
            f.pretended = true;
            child.next = child.lines.len;
            return false;
        }

        var sync = m.opt.sync != .none and (m.opt.sync == .recurse or !l.recursive);
        if (sync) try hold(m, &child.held);
        sync = sync and child.held.out >= 0;
        m.held = if (sync) &child.held else null;
        defer m.held = null;
        if (!sync) try dump(m, &child.held);
        if (m.opt.just_print or m.debugOn(.print) or !(l.silent or f.silent or m.isSilent())) {
            m.enter();
            const t = try std.mem.concat(a, u8, &.{ body, "\n" });
            m.put(false, t);
        }
        m.commands_started += 1;
        if (m.opt.just_print and !l.recursive) {
            f.pretended = true;
            continue;
        }
        // `:` alone does nothing: no program is started for it.
        if (cmd.argv.len == 3 and text.eql(std.mem.span(cmd.argv[0].?), shell.default_shell) and text.eql(std.mem.span(cmd.argv[2].?), ":")) continue;
        // Not before something runs: a value that nothing asks for may be in error.
        if (child.env == null) child.env = try vars.environment(m, scope, c.any_recursive);
        const env = &child.env.?;
        child.good_stdin = for (m.jobs.list.items) |x| {
            if (x != child and x.good_stdin) break false;
        } else true;
        var s: sysm.Spawn = .{
            .argv = cmd.argv,
            .envp = env.list,
            .paths = try shell.search(a, env.list, std.mem.span(cmd.argv[0].?)),
            .shell = cmd.shell,
            .stdin = if (child.good_stdin) 0 else badStdin(m),
        };
        if (sync) {
            s.stdout = child.held.out;
            s.stderr = if (child.held.same) child.held.out else child.held.err;
        }
        if (l.recursive and m.jobs.fifo == null) s.keep = .{ m.jobs.read, m.jobs.write };
        m.listings.forget();
        child.pid = m.sys.spawn(&s) catch |e| {
            m.warn(.{}, "{s}: {s}", .{ cmd.argv[0].?, sysm.message(e) });
            const failed = try lineEnded(m, child, .{ .exited = 127 });
            if (failed) return false;
            continue;
        };
        m.trace(.jobs, 0, "Putting child ({s}) PID {d} on the chain.", .{ f.name, child.pid });
        m.trace(.jobs, 0, "Live child ({s}) PID {d}", .{ f.name, child.pid });
        return true;
    }
    if (f.result == .none) f.result = .success;
    return false;
}

/// In one shell, the prefixes of further lines are taken off for shells that do not know
/// them.
fn oneShell(m: *Make, a: std.mem.Allocator, scope: *vars.Scope, s: []const u8) Error![]const u8 {
    const old = m.scope;
    m.scope = scope;
    defer m.scope = old;
    const sh = try vars.valueOf(m, "SHELL");
    defer m.gpa.free(sh);
    var it: text.Words = .init(sh);
    const name = text.filePart(it.next() orelse shell.default_shell);
    const known = for ([_][]const u8{ "sh", "bash", "dash", "ksh", "rksh", "zsh", "ash" }) |k| {
        if (text.eql(k, name)) break true;
    } else false;
    if (!known) return s;
    var out: List = .empty;
    var lines = std.mem.splitScalar(u8, s, '\n');
    var first = true;
    while (lines.next()) |l| {
        if (!first) try out.append(a, '\n');
        var x = l;
        while (!first and x.len > 0 and (text.isBlank(x[0]) or x[0] == '@' or x[0] == '-' or x[0] == '+')) x = x[1..];
        first = false;
        try out.appendSlice(a, x);
    }
    return out.items;
}

fn badStdin(m: *Make) sysm.Fd {
    if (m.jobs.bad_stdin >= 0) return m.jobs.bad_stdin;
    // Only one job can have the terminal; the others read an end of file.
    const p = m.sys.pipe() catch return 0;
    m.sys.close(p[1]);
    m.jobs.bad_stdin = p[0];
    return p[0];
}

/// What a line's end means for its job. True: the job is over, and failed.
fn lineEnded(m: *Make, child: *Child, status: sysm.Status) Error!bool {
    const f = child.file;
    child.pid = -1;
    child.good_stdin = false;
    const ok = status == .exited and status.exited == 0;
    if (ok) {
        if (m.opt.sync == .line) try dump(m, &child.held);
        return false;
    }
    const ignored = child.ignore or m.opt.ignore_errors or m.ignore_all or f.ignore_errors;
    if (m.opt.question and status == .exited and status.exited == 1 and child.recursive) {
        f.result = .question;
        return true;
    }
    m.held = if (child.held.out >= 0) &child.held else null;
    defer m.held = null;
    try reportStatus(m, child, status, ignored);
    if (ignored) {
        if (m.opt.sync == .line) try dump(m, &child.held);
        return false;
    }
    f.result = .failed;
    if (status == .signaled or m.delete_on_error) try deleteTargets(m, child);
    return true;
}

fn reportStatus(m: *Make, child: *Child, status: sysm.Status, ignored: bool) Error!void {
    const f = child.file;
    if (ignored and m.isSilent()) return;
    if (child.optional and !ignored) {
        f.unreported = true;
        return;
    }
    update.showGoalError(m);
    var what: List = .empty;
    defer what.deinit(m.gpa);
    const c = f.cmds.?.loc;
    if (text.eql(c.file, make.Loc.builtin.file)) try what.print(m.gpa, "[{s}: {s}]", .{ c.file, f.name }) else try what.print(m.gpa, "[{s}:{d}: {s}]", .{ c.file, c.line + child.offset, f.name });
    switch (status) {
        .exited => |n| try what.print(m.gpa, " Error {d}", .{n}),
        .signaled => |s| {
            try what.print(m.gpa, " {s}", .{m.sys.signalName(s.sig)});
            if (s.core) try what.appendSlice(m.gpa, " (core dumped)");
        },
    }
    if (ignored) try what.appendSlice(m.gpa, " (ignored)");
    if (m.opt.shuffle_word) |w| try what.print(m.gpa, " shuffle={s}", .{w});
    m.warn(.{}, "{s}{s}", .{ if (ignored) "" else "*** ", what.items });
}

/// The job is over.
fn ended(m: *Make, child: *Child) Error!void {
    const f = child.file;
    try dump(m, &child.held);
    for (m.jobs.list.items, 0..) |x, i| if (x == child) {
        _ = m.jobs.list.orderedRemove(i);
        break;
    };
    giveSlot(m, child);
    defer freeChild(m, child);
    const failed = f.result == .failed and !child.optional;
    try finished(m, f, true);
    if (failed and !m.opt.keep_going.value and !m.jobs.dying) {
        m.exit_code = 2;
        return error.Exit;
    }
}
fn freeChild(m: *Make, child: *Child) void {
    for (child.lines) |l| m.gpa.free(l.text);
    if (child.lines.len > 0) m.gpa.free(child.lines);
    if (child.env) |*e| e.deinit();
    if (child.held.out >= 0) m.sys.close(child.held.out);
    if (child.held.err >= 0) m.sys.close(child.held.err);
    m.gpa.destroy(child);
}

/// Takes notice of the programs that ended. `block`: waits for one, if any runs.
pub fn reap(m: *Make, block: bool) Error!void {
    if (sysm.pendingSignal() != 0) return error.Signal;
    var wait = block;
    while (m.jobs.list.items.len > 0) {
        var any = m.reaped.items.len > 0;
        for (m.jobs.list.items) |c| any = any or c.pid > 0;
        if (!any) return;
        if (m.jobs.dying and !m.jobs.waiting_said and wait) {
            m.jobs.waiting_said = true;
            m.warn(.{}, "*** Waiting for unfinished jobs....", .{});
        }
        const w = if (m.reaped.pop()) |x| x else (m.sys.wait(wait) catch |e| {
            if (e == error.Intr) return error.Signal;
            return m.fatal(.{}, "wait: {s}", .{sysm.message(e)});
        }) orelse return;
        const child = for (m.jobs.list.items) |c| {
            if (c.pid == w.pid) break c;
        } else continue;
        m.trace(.jobs, 0, "Reaping child ({s}) PID {d}", .{ child.file.name, w.pid });
        // One is enough: then the goals are looked at again.
        wait = false;
        if (!try lineEnded(m, child, w.status)) {
            if (!(m.jobs.dying and m.signalled) and try run(m, child)) continue;
        }
        try ended(m, child);
    }
}

/// Before make ends: the jobs that still run are waited for.
pub fn finishAll(m: *Make, failed: bool) void {
    m.jobs.dying = true;
    if (!failed) m.jobs.waiting_said = true;
    while (m.jobs.list.items.len > 0) {
        const before = m.jobs.list.items.len;
        reap(m, true) catch |e| switch (e) {
            error.Exit, error.Fatal => {},
            else => return,
        };
        if (m.jobs.list.items.len == before) {
            for (m.jobs.list.items) |c| if (c.pid > 0) break;
            const alive = for (m.jobs.list.items) |c| {
                if (c.pid > 0) break true;
            } else false;
            if (!alive) return;
        }
    }
}

/// The target is dealt with, after its recipe (`ran`) or without one.
pub fn finished(m: *Make, f: *File, ran: bool) Error!void {
    f.state = .finished;
    f.updated = true;
    var touched = false;
    if (m.opt.touch and f.result == .success and ran and !f.phony and f.cmds != null) {
        // Lines that run even with -t do the work themselves.
        const all = for (f.cmds.?.lines orelse &.{}) |l| {
            if (!l.recursive) break false;
        } else (f.cmds.?.lines != null);
        if (!all) {
            touched = true;
            f.result = try touch(m, f);
        }
    }
    if (f.mtime_before == Time.unknown) f.mtime_before = f.mtime;
    if ((ran and !f.phony) or touched) {
        const pretend = if (touched) m.opt.just_print else f.pretended;
        f.mtime = if (pretend) Time.new else Time.unknown;
    }
    if (f.isDouble()) {
        // All rules of the target speak of one file.
        var newest = f.mtime;
        var x: ?*File = f.first;
        while (x) |y| : (x = y.next) {
            if (y.updated and y.mtime == Time.unknown) newest = Time.unknown;
        }
        if (newest == Time.unknown) newest = try update.timeHere(m, f);
        x = f.first;
        while (x) |y| : (x = y.next) y.mtime = newest;
    }
    // With -t each target of a pattern is touched for itself.
    if (ran and f.result != .none and !(touched and f.peers_by_pattern)) {
        for (f.also_make) |x0| {
            const x = files.actual(x0);
            x.state = .finished;
            x.updated = true;
            x.result = f.result;
            if (!f.phony) {
                x.mtime = if (f.mtime == Time.new) Time.new else Time.unknown;
                const t = try update.timeHere(m, x);
                if (f.peers_by_pattern and f.result == .success and t == Time.missing and f.mtime != Time.new and try update.timeHere(m, f) != Time.missing and f.mtime != f.mtime_before)
                    m.warn(f.cmds.?.loc, "warning: pattern recipe did not update peer target '{s}'.", .{x.name});
            }
        }
    } else if (f.result == .none) f.result = .success;
}

fn touch(m: *Make, f: *File) Error!files.Result {
    m.commands_started += 1;
    if (!m.isSilent()) try m.print("touch {s}\n", .{f.name});
    if (m.opt.just_print) return .success;
    if (archive.split(f.name) != null) {
        m.warn(.{}, "touch: '{s}': members of archives cannot be touched", .{f.name});
        return .failed;
    }
    const p = try m.path(f.name);
    defer m.gpa.free(p);
    m.listings.forget();
    const fd = m.sys.open(p, .{ .read = false, .write = true, .create = true }, 0o666) catch |e| {
        m.warn(.{}, "touch: open: {s}: {s}", .{ f.name, sysm.message(e) });
        return .failed;
    };
    m.sys.close(fd);
    m.sys.touch(p) catch |e| {
        m.warn(.{}, "touch: {s}: {s}", .{ f.name, sysm.message(e) });
        return .failed;
    };
    return .success;
}

// ---- Targets that are half made ----

pub fn deleteTargets(m: *Make, child: *Child) Error!void {
    if (child.deleted) return;
    child.deleted = true;
    try deleteTarget(m, child.file, null);
    for (child.file.also_make) |x| try deleteTarget(m, files.actual(x), child.file.name);
}
fn deleteTarget(m: *Make, f: *File, on_behalf: ?[]const u8) Error!void {
    if (f.precious or f.phony) return;
    if (archive.split(f.name)) |x| {
        const t = try archive.memberTime(m, x.archive, x.member);
        if (t != f.mtime_before and t != Time.missing) m.warn(.{}, "*** Archive member '{s}' may be bogus; not deleted", .{f.name});
        return;
    }
    const p = try m.path(f.name);
    defer m.gpa.free(p);
    const st = m.sys.stat(p, true) catch return;
    if (st.kind != .file or st.mtime == f.mtime_before) return;
    if (on_behalf) |o| m.warn(.{}, "*** [{s}] Deleting file '{s}'", .{ o, f.name }) else m.warn(.{}, "*** Deleting file '{s}'", .{f.name});
    m.listings.forget();
    m.sys.unlink(p) catch |e| if (e != error.NoEnt) m.warn(.{}, "unlink: {s}: {s}", .{ f.name, sysm.message(e) });
}

/// A signal ends make: its jobs end too, and leave nothing half made.
pub fn onSignal(m: *Make, sig: u8) void {
    m.signalled = true;
    m.jobs.dying = true;
    m.jobs.waiting_said = true;
    if (sig == m.sys.sig_term) for (m.jobs.list.items) |c| if (c.pid > 0) m.sys.kill(c.pid, sig);
    for (m.jobs.list.items) |c| deleteTargets(m, c) catch {};
    sysm.fatal_signal = 0;
    finishAll(m, true);
    update.removeIntermediates(m, true);
}

// ---- Output that is held back ----

fn tempName(m: *Make, a: std.mem.Allocator, prefix: []const u8) Error![:0]const u8 {
    return std.fmt.allocPrintSentinel(a, "{s}/{s}{x:0>12}", .{ m.tmpDir(), prefix, m.sys.random() & 0xFFFF_FFFF_FFFF }, 0);
}
/// A file of its own that nobody else can name.
fn tempFile(m: *Make) sysm.Error!sysm.Fd {
    var tmp = m.temporary();
    defer m.done(&tmp);
    for (0..16) |_| {
        const p = tempName(m, tmp.allocator(), "GmOut") catch return error.NoMem;
        const fd = m.sys.open(p, .{ .write = true, .create = true, .exclusive = true, .append = true }, 0o600) catch |e| {
            if (e == error.Exist) continue;
            return e;
        };
        m.sys.unlink(p) catch {};
        return fd;
    }
    return error.Exist;
}

fn noSync(m: *Make, e: anyerror) void {
    m.opt.sync = .none;
    m.warn(.{}, "cannot open output-sync lock file, suppressing output-sync: {s}", .{sysm.message(e)});
}

pub fn hold(m: *Make, h: *make.Held) Error!void {
    if (h.out >= 0) return;
    const one = m.sys.fstat(1) catch null;
    const two = m.sys.fstat(2) catch null;
    h.same = one != null and two != null and one.?.dev == two.?.dev and one.?.ino == two.?.ino;
    h.out = tempFile(m) catch |e| return noSync(m, e);
    if (!h.same) h.err = tempFile(m) catch |e| {
        m.sys.close(h.out);
        h.out = -1;
        return noSync(m, e);
    };
}

pub fn dump(m: *Make, h: *make.Held) Error!void {
    if (h.out < 0) return;
    const no = (m.sys.fstat(h.out) catch return).size == 0;
    const ne = h.err < 0 or (m.sys.fstat(h.err) catch return).size == 0;
    if (no and ne) return;
    const was = m.held;
    m.held = null;
    defer m.held = was;
    if (m.jobs.lock >= 0) m.sys.lock(m.jobs.lock, true);
    defer if (m.jobs.lock >= 0) m.sys.lock(m.jobs.lock, false);
    // What other makes print may come in between, so every piece names its directory.
    const named = m.opt.sync != .recurse and m.opt.announceDirectory(m);
    if (named) m.enter();
    if (!no) copy(m, h.out, 1);
    if (!ne) copy(m, h.err, 2);
    if (named) m.leave();
}
fn copy(m: *Make, from: sysm.Fd, to: sysm.Fd) void {
    m.sys.rewind(from) catch return;
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = m.sys.read(from, &buf) catch |e| if (e == error.Intr) continue else break;
        if (n == 0) break;
        m.writeAll(to, buf[0..n]);
    }
    m.sys.rewind(from) catch {};
    m.sys.truncate(from) catch {};
}

// ---- Job slots ----

fn takeSlot(m: *Make, child: *Child) Error!void {
    const j = &m.jobs;
    while (true) {
        if (j.slots > 0 and j.list.items.len >= j.slots) {
            try reap(m, true);
            continue;
        }
        // One job of every make needs no token.
        if (j.read < 0 or j.list.items.len == j.tokens) break;
        var b: [1]u8 = undefined;
        const n = m.sys.read(j.read, &b) catch |e| switch (e) {
            error.Again => {
                // Either a token comes or a job of this make ends.
                if (!m.sys.pause(j.read, -1) or m.reaped.items.len > 0) try reap(m, false);
                if (sysm.pendingSignal() != 0) return error.Signal;
                continue;
            },
            error.Intr => {
                if (sysm.pendingSignal() != 0) return error.Signal;
                continue;
            },
            else => return m.fatal(.{}, "read jobs pipe: {s}", .{sysm.message(e)}),
        };
        if (n == 0) return m.fatal(.{}, "read jobs pipe: End of file", .{});
        child.token = b[0];
        j.tokens += 1;
        m.trace(.jobs, 0, "Obtained token for child ({s}).", .{child.file.name});
        break;
    }
    // Under -l, further jobs wait until the load falls or none is left.
    while (m.opt.load) |max| {
        if (j.list.items.len == 0) break;
        const now = m.sys.loadAverage() orelse break;
        if (now < max) break;
        _ = m.sys.pause(-1, 1000);
        try reap(m, false);
    }
}
fn giveSlot(m: *Make, child: *Child) void {
    const j = &m.jobs;
    if (child.token == null and j.tokens > 0) {
        // The job without a token ended; another gives its token back in its place.
        for (j.list.items) |c| if (c.token != null) {
            child.token = c.token;
            c.token = null;
            break;
        };
    }
    const t = child.token orelse return;
    child.token = null;
    j.tokens -= 1;
    m.writeAll(j.write, &.{t});
}

/// Joins the job slots of the make above, or lays out some for the makes below.
pub fn setup(m: *Make) Error!void {
    const j = &m.jobs;
    const o = &m.opt;
    if (o.jobserver_style) |s| if (!text.eql(s, "fifo") and !text.eql(s, "pipe"))
        return m.fatal(.{}, "unknown jobserver auth style '{s}'", .{s});
    if (o.jobserver_auth) |auth| {
        if (m.own_jobs) {
            if (m.restarts == 0) m.warn(.{}, "warning: -j{d} forced in submake: resetting jobserver mode.", .{o.jobs.value orelse 1});
        } else if (try join(m, auth)) {
            j.slots = 0;
            return setupSync(m);
        } else {
            m.warn(.{}, "warning: jobserver unavailable: using -j1.  Add '+' to parent make rule.", .{});
            o.jobs.value = 1;
        }
        o.jobserver_auth = null;
    }
    j.slots = o.jobs.value orelse 1;
    if (j.slots > 1) {
        try layOut(m, j.slots - 1);
        j.owner = true;
    }
    try setupSync(m);
}

fn join(m: *Make, auth: []const u8) Error!bool {
    const j = &m.jobs;
    if (std.mem.startsWith(u8, auth, "fifo:")) {
        const p = try m.arena().dupeSentinel(u8, auth[5..], 0);
        j.read = m.sys.open(p, .{ .nonblock = true }, 0) catch |e| {
            m.warn(.{}, "cannot open jobserver {s}: {s}", .{ p, sysm.message(e) });
            return false;
        };
        j.write = m.sys.open(p, .{ .read = false, .write = true }, 0) catch {
            m.sys.close(j.read);
            j.read = -1;
            return false;
        };
        j.fifo = p;
        return true;
    }
    const comma = std.mem.indexOfScalar(u8, auth, ',') orelse
        return m.fatal(.{}, "invalid --jobserver-auth string '{s}'", .{auth});
    const r = std.fmt.parseInt(sysm.Fd, auth[0..comma], 10) catch -1;
    const w = std.fmt.parseInt(sysm.Fd, auth[comma + 1 ..], 10) catch -1;
    if (r < 0 or w < 0) return false;
    for ([_]sysm.Fd{ r, w }) |fd| {
        const st = m.sys.fstat(fd) catch return false;
        if (st.kind != .fifo) return false;
    }
    m.sys.setNonblock(r);
    j.read = r;
    j.write = w;
    return true;
}

fn layOut(m: *Make, tokens: usize) Error!void {
    const j = &m.jobs;
    const a = m.arena();
    const pipe = if (m.opt.jobserver_style) |s| text.eql(s, "pipe") else false;
    const fifo = if (pipe) null else fifo: {
        const p = try std.fmt.allocPrintSentinel(a, "{s}/GMfifo{d}", .{ m.tmpDir(), m.sys.getpid() }, 0);
        m.sys.mkfifo(p) catch {
            m.sys.unlink(p) catch {};
            m.sys.mkfifo(p) catch break :fifo null;
        };
        j.read = m.sys.open(p, .{ .nonblock = true }, 0) catch break :fifo null;
        j.write = m.sys.open(p, .{ .read = false, .write = true }, 0) catch {
            m.sys.close(j.read);
            break :fifo null;
        };
        break :fifo p;
    };
    if (fifo) |p| {
        j.fifo = p;
        m.opt.jobserver_auth = try std.fmt.allocPrint(a, "fifo:{s}", .{p});
    } else {
        const p = m.sys.pipe() catch |e| return m.fatal(.{}, "creating jobs pipe: {s}", .{sysm.message(e)});
        m.sys.setNonblock(p[0]);
        j.read = p[0];
        j.write = p[1];
        m.opt.jobserver_auth = try std.fmt.allocPrint(a, "{d},{d}", .{ p[0], p[1] });
    }
    // More than a pipe holds would block for ever.
    for (0..@min(tokens, 4096)) |_| m.writeAll(j.write, "+");
}

fn setupSync(m: *Make) Error!void {
    if (m.opt.sync == .none) return;
    const j = &m.jobs;
    if (m.opt.sync_mutex) |s| if (std.mem.startsWith(u8, s, "fnm:")) {
        const p = try m.arena().dupeSentinel(u8, s[4..], 0);
        j.lock = m.sys.open(p, .{ .write = true }, 0) catch -1;
        if (j.lock >= 0) return;
    };
    if (j.slots == 1) {
        // Nobody to take turns with, but the output needs its files.
        m.sys.close(tempFile(m) catch |e| return noSync(m, e));
        return;
    }
    const p = try tempName(m, m.arena(), "Gm");
    j.lock = m.sys.open(p, .{ .write = true, .create = true, .exclusive = true }, 0o600) catch |e| return noSync(m, e);
    j.lock_file = p;
    m.opt.sync_mutex = try std.fmt.allocPrint(m.arena(), "fnm:{s}", .{p});
}

/// Takes away what `setup` made.
pub fn clear(m: *Make) void {
    const j = &m.jobs;
    if (j.owner) if (j.fifo) |p| m.sys.unlink(p) catch {};
    if (j.lock_file) |p| m.sys.unlink(p) catch {};
    j.lock_file = null;
    j.owner = false;
}
