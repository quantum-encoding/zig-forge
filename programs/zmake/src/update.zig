//! Decides what is out of date, and has it remade.
//!
//! The goals are walked again after every job that ends, until nothing is left to do. A
//! walk passes over what this one has already looked at (`File.considered`), so its order
//! is that of the makefile however many jobs run.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const vars = @import("vars.zig");
const files = @import("files.zig");
const dirs = @import("dirs.zig");
const read = @import("read.zig");
const expand = @import("expand.zig");
const archive = @import("archive.zig");
const implicit = @import("implicit.zig");
const job = @import("job.zig");
const auto = @import("automatic.zig");
const sysm = @import("sys.zig");
const Make = make.Make;
const Error = make.Error;
const File = files.File;
const Dep = files.Dep;
const Result = files.Result;
const Time = files.Time;
const actual = files.actual;

fn worse(a: Result, b: Result) Result {
    return if (@intFromEnum(b) > @intFromEnum(a)) b else a;
}
fn bad(r: Result) bool {
    return r == .failed or r == .question;
}

/// Brings the goals up to date.
pub fn goals(m: *Make, all: []files.Goal) Error!Result {
    var status: Result = .none;
    var list: std.ArrayList(*files.Goal) = .empty;
    defer list.deinit(m.gpa);
    for (all) |*g| try list.append(m.gpa, g);
    if (!m.remaking_makefiles and !m.not_parallel) try shuffle(m, *files.Goal, list.items);
    const n = m.opt.just_print;
    const q = m.opt.question;
    const t = m.opt.touch;
    defer {
        m.opt.just_print = n;
        m.opt.question = q;
        m.opt.touch = t;
        m.goal = null;
    }
    var started: usize = 0;
    var idle: usize = 0;
    var first = true;
    while (list.items.len > 0) {
        m.considered += 1;
        idle = if (m.jobs.list.items.len == 0 and m.commands_started == started) idle + 1 else 0;
        if (idle > 1000) return m.fatal(.{}, "no progress is possible", .{});
        // Nothing was started since the last walk: wait for a job to end.
        try job.reap(m, !first and m.commands_started == started);
        first = false;
        started = m.commands_started;
        var i: usize = 0;
        while (i < list.items.len) {
            const g = list.items[i];
            m.goal = g;
            g.file = actual(g.file);
            var stop = false;
            var pending = false;
            var f: ?*File = g.file;
            while (f) |x0| {
                const x = actual(x0);
                x.optional = g.optional;
                if (m.remaking_makefiles) {
                    // Makefiles are remade also with -n, -q and -t, but not when they are
                    // goals themselves.
                    m.opt.just_print = n and x.cmd_target;
                    m.opt.question = q and x.cmd_target;
                    m.opt.touch = t and x.cmd_target;
                }
                const before = m.commands_started;
                const r = try updateFile(m, x, if (m.remaking_makefiles) 1 else 0);
                const y = actual(x);
                if (m.commands_started > before) g.changed = true;
                // One that may be missing keeps no other from being made.
                const go_on = m.opt.keep_going.value or (m.remaking_makefiles and g.optional);
                if ((bad(r) or y.updated) and status != .question and status != .failed) {
                    if (bad(y.result)) {
                        if (!m.remaking_makefiles or !g.optional) status = y.result;
                        if (!go_on and y.result != .question) stop = true;
                    } else {
                        const now = try timeOf(m, y);
                        if (y.updated and now != y.mtime_before) {
                            if (!m.remaking_makefiles or (!m.opt.just_print and !m.opt.question)) status = .success;
                        }
                    }
                } else if (bad(r) and !go_on and r != .question) stop = true;
                if (!y.updated) pending = true;
                // One rule that is out of date answers for the target.
                if (stop or r == .question or y.result == .question) break;
                f = y.next;
            }
            const y = actual(g.file);
            if (!stop and pending) {
                i += 1;
                continue;
            }
            if (!m.remaking_makefiles and !bad(y.result) and !g.changed and !m.isSilent() and !m.opt.question) {
                if (y.phony or y.cmds == null) m.say("Nothing to be done for '{s}'.", .{y.name}) else m.say("'{s}' is up to date.", .{y.name});
            }
            _ = list.orderedRemove(i);
            if (stop) {
                list.clearRetainingCapacity();
                break;
            }
        }
    }
    return status;
}

/// The error with which a makefile could not be read, before the reason that it could not
/// be made.
pub fn showGoalError(m: *Make) void {
    const g = m.goal orelse return;
    if (g.optional) return;
    const e = g.failure orelse return;
    if (!m.remaking_makefiles) return;
    g.failure = null;
    m.warn(g.loc, "{s}: {s}", .{ g.file.name, sysm.message(e) });
}

pub fn shuffle(m: *Make, comptime T: type, list: []T) Error!void {
    switch (m.opt.shuffle) {
        .none, .identity => {},
        .reverse => std.mem.reverse(T, list),
        .seed => |s| {
            // Two makes with the same seed take the same order.
            var x = s +% list.len;
            var i = list.len;
            while (i > 1) : (i -= 1) {
                x = x *% 6364136223846793005 +% 1442695040888963407;
                std.mem.swap(T, &list[i - 1], &list[(x >> 33) % i]);
            }
        },
    }
}

fn updateFile(m: *Make, f0: *File, depth: usize) Error!Result {
    try m.guard.check();
    const head = f0.first orelse f0;
    if (head.considered == m.considered) {
        // What failed without a message is looked at once more for one who needs it.
        if (!(head.updated and bad(head.result) and !m.isOptional(head) and head.unreported)) {
            m.trace(.verbose, depth, "Pruning file '{s}'.", .{head.name});
            return if (head.state == .finished) head.result else .success;
        }
    }
    var status: Result = .success;
    var f: ?*File = head;
    while (f) |x| : (f = x.next) {
        x.considered = m.considered;
        const r = try updateOne(m, x, depth);
        const y = actual(x);
        if (bad(r) and !m.opt.keep_going.value) return r;
        // The rules of a double-colon target run one after the other.
        if (y.state == .running or y.state == .waiting) return .success;
        status = worse(status, r);
    }
    return status;
}

/// The indexes of the prerequisites in the order in which they are looked at.
fn order(m: *Make, f: *File) Error![]u32 {
    const list = try m.gpa.alloc(u32, f.deps.items.len);
    errdefer m.gpa.free(list);
    var waits = false;
    for (list, f.deps.items, 0..) |*x, d, i| {
        x.* = @intCast(i);
        waits = waits or d.wait;
    }
    if (!waits and !m.not_parallel and !f.not_parallel) try shuffle(m, u32, list);
    return list;
}

fn updateOne(m: *Make, f0: *File, depth0: usize) Error!Result {
    var f = f0;
    m.trace(.verbose, depth0, "Considering target file '{s}'.", .{f.name});
    if (f.updated) {
        if (bad(f.result)) {
            m.trace(.verbose, depth0, "Recently tried and failed to update file '{s}'.", .{f.name});
            if (f.unreported and !m.isOptional(f)) try complain(m, f);
            return f.result;
        }
        m.trace(.verbose, depth0, "File '{s}' was considered already.", .{f.name});
        return .success;
    }
    switch (f.state) {
        .idle, .waiting => {},
        .running => {
            m.trace(.verbose, depth0, "Still updating file '{s}'.", .{f.name});
            return .success;
        },
        .finished => return f.result,
    }
    f.unreported = m.isOptional(f);
    const depth = depth0 + 1;
    f.updating = true;
    var failed: Result = .success;
    var own_time = try timeOf(m, f);
    f = actual(f);
    // Each rule of a double-colon target is compared with what was there before the first.
    if (f.isDouble()) own_time = f.mtime_before;
    f.updating = true;
    var absent = own_time == Time.missing;
    if (absent) m.trace(.basic, depth, "File '{s}' does not exist.", .{f.name});
    for (f.also_make) |x| {
        if (try timeOf(m, x) == Time.missing and !absent) {
            m.trace(.basic, depth, "Grouped target peer '{s}' of file '{s}' does not exist.", .{ x.name, f.name });
            absent = true;
        }
    }
    var must = absent;
    try complete(m, f, depth);
    // Known before the recipe runs, for it tells whether this run made the file.
    if (f.peers_by_pattern) for (f.also_make) |x| {
        _ = try timeOf(m, x);
    };

    // Low-resolution times lose the part below a second.
    const this_time = if (f.low_resolution and own_time > Time.old and own_time < Time.new and @mod(own_time, std.time.ns_per_s) == 0) own_time + std.time.ns_per_s - 1 else own_time;

    const seq = try order(m, f);
    defer m.gpa.free(seq);
    var running = false;
    for (seq) |i| {
        const d = &f.deps.items[i];
        if (d.dropped) continue;
        if (d.wait and running) break;
        const x = d.target();
        const before = try timeOf(m, x);
        const y = d.target();
        if (isUpdating(y)) {
            m.warn(.{}, "Circular {s} <- {s} dependency dropped.", .{ f.name, y.name });
            d.dropped = true;
            continue;
        }
        y.parent = f;
        const optional = y.optional;
        if (m.remaking_makefiles) y.optional = f.optional;
        var maybe = must;
        failed = worse(failed, try check(m, y, depth, this_time, &maybe));
        if (m.remaking_makefiles) y.optional = optional;
        if (!d.order_only) must = maybe;
        const z = d.target();
        const busy = isBusy(z);
        running = running or busy;
        if (bad(failed) and !m.opt.keep_going.value) break;
        if (!busy) d.changed = (z.phony and z.cmds != null) or try timeOf(m, z) != before;
        if (running and (m.not_parallel or f.not_parallel)) break;
    }

    // Intermediates are made only when something else calls for the target.
    if (must or m.opt.always_make) for (seq) |i| {
        const d = &f.deps.items[i];
        if (d.dropped) continue;
        if (d.wait and running) break;
        if (bad(failed) and !m.opt.keep_going.value) break;
        const x = d.target();
        if (!x.intermediate) continue;
        const before = try timeOf(m, x);
        const y = d.target();
        y.parent = f;
        const optional = y.optional;
        if (m.remaking_makefiles) y.optional = f.optional;
        failed = worse(failed, try updateFile(m, y, depth));
        if (m.remaking_makefiles) y.optional = optional;
        const z = d.target();
        const busy = isBusy(z);
        running = running or busy;
        if (!busy) d.changed = (f.phony and f.cmds != null) or try timeOf(m, z) != before;
        if (running and (m.not_parallel or f.not_parallel)) break;
    };
    if (!(bad(failed) and !m.opt.keep_going.value)) for (f.also_make) |x| {
        failed = worse(failed, try checkPeer(m, f, actual(x), depth, &must, &running));
        if (bad(failed) and !m.opt.keep_going.value) break;
    };
    f.updating = false;

    if (running and !(bad(failed) and !m.opt.keep_going.value)) {
        f.state = .waiting;
        m.trace(.verbose, depth0, "The prerequisites of '{s}' are being made.", .{f.name});
        return .success;
    }
    if (bad(failed)) {
        f.result = failed;
        try job.finished(m, f, false);
        m.trace(.verbose, depth0, "Giving up on target file '{s}'.", .{f.name});
        if (depth0 == 0 and m.opt.keep_going.value and !m.opt.just_print and !m.opt.question)
            m.warn(.{}, "Target '{s}' not remade because of errors.", .{f.name});
        return failed;
    }
    if (f.state == .waiting) f.state = .idle;

    var changed = false;
    for (f.deps.items) |*d| {
        if (d.dropped) continue;
        const x = d.target();
        const t = try timeOf(m, x);
        if (!d.order_only) {
            if (t == Time.missing and !x.intermediate) must = true;
            changed = changed or d.changed;
        }
        // What `$?` lists.
        d.changed = d.changed or absent or t == Time.missing or t > this_time;
        if (!absent and m.debugOn(.basic) and !d.order_only) {
            if (t == Time.missing) m.trace(.basic, depth, "Prerequisite '{s}' of target '{s}' does not exist.", .{ x.name, f.name }) else if (t > this_time) m.trace(.basic, depth, "Prerequisite '{s}' is newer than target '{s}'.", .{ x.name, f.name });
        }
    }
    const alone = for (f.deps.items) |d| {
        if (!d.dropped) break false;
    } else true;
    if (f.isDouble() and alone) {
        m.trace(.basic, depth, "Target '{s}' is double-colon and has no prerequisites.", .{f.name});
        must = true;
    } else if (must) {
        if (!f.is_target and f.cmds == null) {} else if (!absent and f.is_target and !changed and f.cmds == null) {
            m.trace(.verbose, depth, "No recipe for '{s}' and no prerequisites actually changed.", .{f.name});
            must = false;
        }
    } else if (m.opt.always_make and f.cmds != null) {
        m.trace(.verbose, depth, "Making '{s}' due to always-make flag.", .{f.name});
        must = true;
    }
    if (!must) {
        m.trace(.verbose, depth0, "No need to remake target '{s}'.", .{f.name});
        f.result = .success;
        try job.finished(m, f, false);
        // It stays where the search found it.
        f.name = f.found;
        return .success;
    }
    m.trace(.basic, depth0, "Must remake target '{s}'.", .{f.name});
    if (!text.eql(f.name, f.found)) {
        // It is made where the makefile says, not where an old one was found.
        m.trace(.basic, depth0, "  Ignoring VPATH name '{s}'.", .{f.found});
        f.no_vpath = true;
    }
    try remake(m, f);
    if (f.state != .finished) {
        m.trace(.verbose, depth0, "Recipe of '{s}' is being run.", .{f.name});
        return .success;
    }
    switch (f.result) {
        .failed => m.trace(.basic, depth0, "Failed to remake target file '{s}'.", .{f.name}),
        .success => m.trace(.basic, depth0, "Successfully remade target file '{s}'.", .{f.name}),
        .question => m.trace(.basic, depth0, "Target file '{s}' needs to be remade under -q.", .{f.name}),
        .none => {},
    }
    f.updated = true;
    return f.result;
}

/// What another target of the same recipe is made of comes before the recipe too.
fn checkPeer(m: *Make, f: *File, p: *File, depth: usize, must: *bool, running: *bool) Error!Result {
    if (p.updated or p.state == .running) return .success;
    try expandDeps(m, p);
    const time = try timeOf(m, p);
    const was = p.updating;
    p.updating = true;
    defer p.updating = was;
    var status: Result = .success;
    for (p.deps.items) |*d| {
        if (d.dropped) continue;
        if (d.wait and running.*) break;
        if (isUpdating(d.target())) {
            m.warn(.{}, "Circular {s} <- {s} dependency dropped.", .{ f.name, d.target().name });
            d.dropped = true;
            continue;
        }
        d.target().parent = f;
        var maybe = must.*;
        status = worse(status, try check(m, d.target(), depth, time, &maybe));
        if (!d.order_only) must.* = maybe;
        if (d.target().intermediate and (must.* or m.opt.always_make)) status = worse(status, try updateFile(m, d.target(), depth));
        running.* = running.* or isBusy(d.target());
        if (bad(status) and !m.opt.keep_going.value) break;
        if (running.* and (m.not_parallel or f.not_parallel)) break;
    }
    return status;
}

fn isUpdating(f: *File) bool {
    var x: ?*File = f.first orelse f;
    while (x) |y| : (x = y.next) if (y.updating) return true;
    return false;
}
fn isBusy(f: *File) bool {
    var x: ?*File = f.first orelse f;
    while (x) |y| : (x = y.next) if (y.state == .running or y.state == .waiting) return true;
    return false;
}

/// Second expansion, the implicit rule, .DEFAULT and extra prerequisites.
fn complete(m: *Make, f: *File, depth: usize) Error!void {
    try expandDeps(m, f);
    if (!f.phony and f.cmds == null and !f.tried_implicit) {
        f.tried_implicit = true;
        _ = try implicit.find(m, f, depth);
    }
    if (f.cmds == null and !f.is_target) if (m.default_file) |d| if (d.cmds) |c| {
        m.trace(.implicit, depth, "Using default recipe for '{s}'.", .{f.name});
        f.cmds = c;
        f.by_default = true;
    };
    if (f.extra_added or !f.is_target) return;
    f.extra_added = true;
    if (f.scope == null and m.global.set.get(".EXTRA_PREREQS") == null) return;
    const s = try files.linkScope(m, f);
    var from: ?*vars.Scope = s;
    const v = while (from) |x| : (from = x.next) {
        if (x.set.get(".EXTRA_PREREQS")) |v| break v;
        if (x.next_is_parent) break m.global.set.get(".EXTRA_PREREQS") orelse return;
    } else return;
    var out: text.List = .empty;
    defer out.deinit(m.gpa);
    const old = m.scope;
    m.scope = s;
    defer m.scope = old;
    try expand.variable(m, &out, v);
    const names = try read.parseNames(m, m.arena(), out.items, true);
    for (names) |n| if (text.eql(files.plain(n.name), f.name)) return;
    for (names) |n| {
        const x = try files.enterMentioned(m, n.name);
        try f.deps.append(m.arena(), .{ .name = x.name, .file = x, .hidden = true });
    }
}

/// Expands `s` as a prerequisite list of `f`, whose other prerequisites are known.
pub fn expandSecond(m: *Make, f: *File, s: []const u8, stem: ?[]const u8) Error![]u8 {
    const scope = try files.linkScope(m, f);
    try auto.define(m, f, scope, stem orelse f.stem);
    const old = m.scope;
    m.scope = scope;
    defer m.scope = old;
    return expand.alloc(m, s);
}

/// The second expansion of the prerequisites, when the target is looked at.
pub fn expandDeps(m: *Make, f: *File) Error!void {
    if (!f.second) return;
    f.second = false;
    const a = m.arena();
    const loc = m.loc;
    defer m.loc = loc;
    if (f.cmds) |c| m.loc = c.loc;
    var i: usize = 0;
    while (i < f.deps.items.len) {
        const d = f.deps.items[i];
        if (!d.second) {
            i += 1;
            continue;
        }
        const x = try expandSecond(m, f, d.name, d.stem);
        defer m.gpa.free(x);
        _ = f.deps.orderedRemove(i);
        var wait = false;
        for (try read.parseNames(m, a, x, true)) |n| {
            if (text.eql(n.name, ".WAIT")) {
                wait = true;
                continue;
            }
            const y = try files.enterMentioned(m, n.name);
            try f.deps.insert(a, i, .{ .name = y.name, .file = y, .order_only = n.order_only, .wait = wait, .explicit = true });
            i += 1;
            wait = false;
        }
    }
}

/// Has a prerequisite updated, and sets `must` when it calls for remaking a target of the
/// time `target_time`. An intermediate file is only looked through.
fn check(m: *Make, f0: *File, depth0: usize, target_time: i64, must: *bool) Error!Result {
    try m.guard.check();
    const depth = depth0 + 1;
    var f = f0;
    f.updating = true;
    defer {
        f0.updating = false;
        f.updating = false;
    }
    if (f.phony or !f.intermediate) {
        // `updateFile` looks at `updating` of prerequisites only, not of this one.
        const r = try updateFile(m, f, depth0);
        f = actual(f);
        const t = try timeOf(m, f);
        if (t == Time.missing or t > target_time) must.* = true;
        return r;
    }
    var status: Result = .success;
    try complete(m, f, depth);
    const t = try timeOf(m, f);
    f = actual(f);
    f.updating = true;
    if (t != Time.missing and t > target_time) {
        must.* = true;
        return status;
    }
    var running = false;
    for (f.deps.items) |*d| {
        if (d.dropped) continue;
        const x = d.target();
        if (isUpdating(x)) {
            m.warn(.{}, "Circular {s} <- {s} dependency dropped.", .{ f.name, x.name });
            d.dropped = true;
            continue;
        }
        x.parent = f;
        var maybe = must.*;
        status = worse(status, try check(m, x, depth, target_time, &maybe));
        if (!d.order_only) must.* = maybe;
        if (bad(status) and !m.opt.keep_going.value) break;
        if (isBusy(d.target())) running = true;
    }
    if (t == Time.missing and f.cmds == null and f.deps.items.len == 0) must.* = true;
    if (running) f.state = .waiting else if (f.state == .waiting) f.state = .idle;
    return status;
}

fn remake(m: *Make, f: *File) Error!void {
    if (f.cmds) |c| {
        try job.chop(m, c);
        if (!m.opt.touch or c.any_recursive) return job.execute(m, f);
        f.result = .success;
        return job.finished(m, f, true);
    }
    if (f.phony or f.is_target) {
        f.result = .success;
    } else {
        f.result = .failed;
        if (!m.isOptional(f)) {
            try complain(m, f);
        }
    }
    try job.finished(m, f, false);
}

fn complain(m: *Make, f: *File) Error!void {
    f.unreported = false;
    // The reason may lie in a prerequisite that failed quietly.
    for (f.deps.items) |*d| {
        if (d.dropped or d.second) continue;
        const x = d.target();
        if (x.updated and bad(x.result) and x.unreported) return complain(m, x);
    }
    showGoalError(m);
    if (m.opt.keep_going.value) {
        if (f.parent) |p| m.warn(.{}, "*** No rule to make target '{s}', needed by '{s}'.", .{ f.name, p.name }) else m.warn(.{}, "*** No rule to make target '{s}'.", .{f.name});
        return;
    }
    if (f.parent) |p| return m.fatal(.{}, "No rule to make target '{s}', needed by '{s}'", .{ f.name, p.name });
    return m.fatal(.{}, "No rule to make target '{s}'", .{f.name});
}

// ---- Times ----

pub fn timeOf(m: *Make, f0: *File) Error!i64 {
    const f = actual(f0);
    if (f.mtime != Time.unknown) return f.mtime;
    return fetch(m, f, true);
}

/// Without a search: what is there after the recipe ran.
pub fn timeHere(m: *Make, f0: *File) Error!i64 {
    const f = actual(f0);
    if (f.mtime != Time.unknown) return f.mtime;
    return fetch(m, f, false);
}

fn fetch(m: *Make, f: *File, search: bool) Error!i64 {
    var t: i64 = Time.missing;
    if (archive.split(f.name)) |x| {
        // Archives have whole seconds.
        f.low_resolution = true;
        const lib = try files.enter(m, x.archive);
        if (try timeOf(m, lib) != Time.missing) {
            const at = actual(lib);
            t = try archive.memberTime(m, at.found, x.member);
            if (!text.eql(at.found, x.archive) and !f.no_vpath) {
                // The archive was found by a search, and so is its member.
                const name = try std.mem.concat(m.arena(), u8, &.{ at.found, "(", x.member, ")" });
                try files.rename(m, f, name);
            }
        }
        return setTime(m, actual(f), t);
    }
    t = try dirs.mtimeOf(m, f.name);
    if (t == Time.missing and search and !f.no_vpath) {
        var tmp = m.temporary();
        defer m.done(&tmp);
        const a = tmp.allocator();
        const hit = try dirs.search(m, a, f.name) orelse if (std.mem.startsWith(u8, f.name, "-l") and f.name.len > 2) try dirs.library(m, a, f.name) else null;
        if (hit) |name| {
            if (name.len > f.name.len and dirs.inGpath(m, name[0 .. name.len - f.name.len - 1])) {
                try files.rename(m, f, name);
                const g = actual(f);
                g.name = g.found;
                return timeOf(m, g);
            }
            try files.rename(m, f, name);
            const g = actual(f);
            if (g.mtime == Time.old or g.mtime == Time.new) return g.mtime;
            return setTime(m, g, try dirs.mtimeOf(m, name));
        }
    }
    return setTime(m, f, t);
}

fn setTime(m: *Make, f: *File, t: i64) Error!i64 {
    if (t > Time.old and t < Time.new and !f.updated and !m.clock_skew) {
        const now = m.sys.now();
        if (now > 0 and t > now +| 20_000_000) {
            m.clock_skew = true;
            var buf: [32]u8 = undefined;
            m.warn(.{}, "Warning: File '{s}' has modification time {s} s in the future", .{ f.name, twoDigits(&buf, @as(f64, @floatFromInt(t - now)) / 1e9) });
        }
    }
    var x: ?*File = f.first orelse f;
    while (x) |y| : (x = y.next) {
        if (y.mtime == Time.unknown) y.mtime = t;
        if (y.mtime_before == Time.unknown) y.mtime_before = t;
    }
    f.mtime = t;
    return t;
}

fn twoDigits(buf: *[32]u8, v: f64) []const u8 {
    if (v < 9.95) return std.fmt.bufPrint(buf, "{d:.1}", .{v}) catch "?";
    if (v < 99.5) return std.fmt.bufPrint(buf, "{d:.0}", .{v}) catch "?";
    var e: usize = 0;
    var x = v;
    while (x >= 9.5) : (e += 1) x /= 10;
    return std.fmt.bufPrint(buf, "{d:.0}e+{d:0>2}", .{ x, e }) catch "?";
}

/// Removes the intermediate files that this run made.
pub fn removeIntermediates(m: *Make, signal: bool) void {
    if (m.opt.question or m.opt.touch or m.all_secondary) return;
    if (signal and m.opt.just_print) return;
    var any = false;
    var i = m.files.count();
    while (i > 0) {
        i -= 1;
        const f = m.files.values()[i];
        if (!f.intermediate or f.renamed != null) continue;
        if (f.precious or f.secondary or f.cmd_target) continue;
        // Never made in this run.
        if (f.result == .none or f.state != .finished) continue;
        if (f.mtime_before != Time.missing) continue;
        const p = m.path(f.name) catch continue;
        defer m.gpa.free(p);
        if (!m.opt.just_print) {
            m.listings.forget();
            m.sys.unlink(p) catch |e| {
                if (e != error.NoEnt) m.warn(.{}, "unlink: {s}: {s}", .{ f.name, sysm.message(e) });
                continue;
            };
        }
        if (f.optional) continue;
        if (signal) {
            m.warn(.{}, "*** Deleting intermediate file '{s}'", .{f.name});
            continue;
        }
        if (m.isSilent()) continue;
        if (!any) m.enter();
        m.put(false, if (any) " " else "rm ");
        m.put(false, f.name);
        any = true;
    }
    if (any) m.put(false, "\n");
}
