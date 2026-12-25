//! One run of make, from its arguments to its exit status.
const std = @import("std");
const Allocator = std.mem.Allocator;
const sysm = @import("sys.zig");
const mem = @import("mem.zig");
const text = @import("text.zig");
const make = @import("make.zig");
const vars = @import("vars.zig");
const files = @import("files.zig");
const dirs = @import("dirs.zig");
const read = @import("read.zig");
const rules = @import("rules.zig");
const options = @import("options.zig");
const builtin = @import("builtin.zig");
const automatic = @import("automatic.zig");
const update = @import("update.zig");
const expand = @import("expand.zig");
const functions = @import("functions.zig");
const shell = @import("shell.zig");
const job = @import("job.zig");
const print = @import("print.zig");
const Make = make.Make;
const Error = make.Error;
const Time = files.Time;
const eql = text.eql;

pub fn main(sys: *const sysm.Sys, gpa: Allocator, guard: mem.Guard, init: anytype) !u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    const a = arena.allocator();
    var args: std.ArrayList([:0]const u8) = .empty;
    var it = init.args.iterate();
    while (it.next()) |x| try args.append(a, x);
    var env: std.ArrayList([*:0]const u8) = .empty;
    for (init.environ.block.slice) |e| if (e) |x| try env.append(a, x);
    const m = try a.create(Make);
    m.* = .{ .sys = sys, .gpa = gpa, .arena_state = .init(gpa), .guard = guard, .argv = args.items, .environ = env.items };
    return runMake(m);
}

pub fn runMake(m: *Make) u8 {
    m.scope = &m.global;
    m.sys.catchSignals();
    const code: u8 = whole(m) catch |e| switch (e) {
        error.Fatal => 2,
        error.Exit => m.exit_code,
        error.OutOfMemory => out: {
            m.put(true, "make: *** virtual memory exhausted.  Stop.\n");
            break :out 2;
        },
        error.TooDeep => deep: {
            m.warn(m.loc, "*** nested too deeply.  Stop.", .{});
            break :deep 2;
        },
        error.Signal => {
            const sig = sysm.pendingSignal();
            job.onSignal(m, sig);
            m.leave();
            clear(m);
            m.sys.raise(sig);
        },
    };
    m.held = null;
    job.dump(m, &m.early) catch {};
    if (m.jobs.list.items.len > 0) {
        job.finishAll(m, code != 0);
        const sig = sysm.pendingSignal();
        if (sig != 0) {
            job.onSignal(m, sig);
            clear(m);
            m.sys.raise(sig);
        }
    }
    if (m.rules_closed) update.removeIntermediates(m, false);
    if (m.opt.print_db and m.finishing) print.database(m) catch {};
    m.leave();
    clear(m);
    if (m.write_failed) {
        m.write_failed = false;
        m.warn(.{}, "write error: stdout", .{});
        return if (code == 0) 1 else code;
    }
    return code;
}

/// Removes the files that this run made for itself.
fn clear(m: *Make) void {
    job.clear(m);
    const p = m.stdin_file orelse return;
    const q = m.path(p) catch return;
    defer m.gpa.free(q);
    m.sys.unlink(q) catch {};
}

fn whole(m: *Make) Error!u8 {
    const o = &m.opt;
    var given: std.ArrayList([]const u8) = .empty;
    defer given.deinit(m.gpa);
    if (m.argv.len > 0) {
        m.argv0 = m.argv[0];
        const f = text.filePart(m.argv0);
        if (f.len > 0) m.program = f;
        for (m.argv[1..]) |x| try given.append(m.gpa, x);
    } else m.argv0 = "make";

    var buf: [4096]u8 = undefined;
    m.start_cwd = try m.arena().dupe(u8, m.sys.getcwd(&buf) catch "");
    m.cwd = m.start_cwd;

    try readEnvironment(m);
    if (m.global.set.get("GNUMAKEFLAGS")) |v| {
        // Meant for this make alone.
        const s = try m.arena().dupe(u8, v.value.items);
        try vars.setValue(m, v, "");
        try options.decodeText(m, s, .env);
    }
    if (m.env_makeflags) |s| try options.decodeText(m, s, .env);
    const inherited = o.jobs.value;
    o.jobs = .{ .value = null };
    try options.decode(m, given.items, .command);
    m.own_jobs = o.jobs.value != null;
    if (!m.own_jobs) o.jobs.value = inherited;
    m.ready = true;
    if (o.help) {
        options.printHelp(m, false);
        return 0;
    }
    if (o.version) {
        options.printVersion(m);
        return 0;
    }
    if (o.trace) {
        o.debug.print = true;
        o.debug.why = true;
    }
    for (o.chdirs.items) |d| {
        const p = try m.path(try tildeName(m, d));
        defer m.gpa.free(p);
        m.sys.chdir(p) catch |e| {
            m.cwd = m.start_cwd;
            return m.fatal(.{}, "{s}: {s}", .{ d, sysm.message(e) });
        };
        m.cwd = try m.arena().dupe(u8, m.sys.getcwd(&buf) catch m.cwd);
    }
    // Later makes get the program by a name that is good in every directory.
    if (std.mem.indexOfScalar(u8, m.argv0, '/') != null and m.argv0[0] != '/')
        m.argv0 = try std.mem.concat(m.arena(), u8, &.{ m.start_cwd, "/", m.argv0 });
    if (o.debug.basic and m.restarts == 0) options.printVersion(m);
    try defineBasics(m);
    if (o.sync == .line or o.sync == .target) {
        try job.hold(m, &m.early);
        if (m.early.out >= 0) m.held = &m.early;
    }
    try readAll(m);
    if (m.held == null) m.enter();
    try afterReading(m);
    m.held = null;
    try job.dump(m, &m.early);
    try remakeMakefiles(m);

    const list = try findGoals(m);
    m.finishing = true;
    const status = try update.goals(m, list);
    if (m.clock_skew) m.warn(.{}, "warning:  Clock skew detected.  Your build may be incomplete.", .{});
    return switch (status) {
        .none, .success => 0,
        .question => 1,
        .failed => 2,
    };
}

fn readEnvironment(m: *Make) Error!void {
    for (m.environ) |e| {
        const s = std.mem.span(e);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        const name = s[0..eq];
        const value = s[eq + 1 ..];
        if (name.len == 0) continue;
        if (eql(name, "MAKEFLAGS")) {
            m.env_makeflags = value;
            continue;
        }
        if (eql(name, "SHELL")) {
            // The user's shell is not for makefiles.
            m.env_shell = value;
            continue;
        }
        if (eql(name, "MAKELEVEL")) m.level = std.fmt.parseInt(u32, value, 10) catch 0;
        if (eql(name, "MAKE_RESTARTS")) {
            var v = value;
            if (v.len > 0 and v[0] == '-') {
                // The directory was announced before make started over.
                v = v[1..];
                m.entered = true;
            }
            m.restarts = std.fmt.parseInt(u32, v, 10) catch 0;
            if (m.restarts > 0) (try vars.defineGlobal(m, name, v, .env, true)).exported = .no;
            continue;
        }
        const v = try vars.defineGlobal(m, name, value, .env, true);
        v.exported = if (eql(name, "MAKE_TERMOUT") or eql(name, "MAKE_TERMERR")) .unset else .if_set;
    }
}

fn defineBasics(m: *Make) Error!void {
    const o = &m.opt;
    try builtin.defineVariables(m);
    try automatic.defineParts(m);
    const sh = m.global.set.get("SHELL");
    if (sh == null) _ = try vars.defineGlobal(m, "SHELL", shell.default_shell, .default, true);
    _ = try vars.defineGlobal(m, "CURDIR", m.cwd, .file, false);
    _ = try vars.defineGlobal(m, "MAKE_COMMAND", m.argv0, .default, false);
    _ = try vars.defineGlobal(m, "MAKE", "$(MAKE_COMMAND)", .default, true);
    if (m.global.set.get("MAKEFILES")) |v| v.exported = .if_set else (try vars.defineGlobal(m, "MAKEFILES", "", .default, false)).exported = .if_set;
    _ = try vars.defineGlobal(m, ".DEFAULT_GOAL", "", .file, true);
    _ = try vars.defineGlobal(m, "MAKEFILE_LIST", "", .file, false);
    var level: [20]u8 = undefined;
    _ = try vars.defineGlobal(m, "MAKELEVEL", text.decimal(&level, m.level), .env, false);
    var tty: [256]u8 = undefined;
    for ([_][]const u8{ "MAKE_TERMOUT", "MAKE_TERMERR" }, 1..) |n, fd| {
        if (m.global.set.get(n) != null) continue;
        if (!m.sys.isatty(@intCast(fd))) continue;
        const name = m.sys.ttyName(@intCast(fd), &tty) orelse "true";
        (try vars.defineGlobal(m, n, name, .default, false)).exported = .yes;
    }
    var goals: text.List = .empty;
    defer goals.deinit(m.gpa);
    var j: text.Joiner = .{ .out = &goals, .gpa = m.gpa };
    for (o.goals.items) |g| {
        const f = try files.enterMentioned(m, try tildeName(m, g));
        f.cmd_target = true;
        try j.word(&.{g});
    }
    if (o.goals.items.len > 0) _ = try vars.defineGlobal(m, "MAKECMDGOALS", goals.items, .default, false);
    try builtin.defineSuffixes(m);
    try options.define(m, true);
}

fn tildeName(m: *Make, s: []const u8) Error![]const u8 {
    if (s.len == 0 or s[0] != '~') return s;
    var out: std.ArrayList([]const u8) = .empty;
    try dirs.glob(m, m.arena(), s, &out, false);
    return if (out.items.len > 0) out.items[0] else s;
}

const system_includes = [_][]const u8{ "/usr/local/include", "/usr/include" };

/// The directories for `include`. `-I-` forgets those before it and the usual ones.
pub fn setIncludes(m: *Make) Error!void {
    m.include_dirs.clearRetainingCapacity();
    var usual = true;
    for (m.opt.include_dirs.items) |d| {
        if (eql(d, "-")) {
            usual = false;
            continue;
        }
        const p = try tildeName(m, d);
        try addDirectory(m, p);
    }
    if (usual) for (system_includes) |d| try addDirectory(m, d);
    const v = try std.mem.join(m.gpa, " ", m.include_dirs.items);
    defer m.gpa.free(v);
    _ = try vars.defineGlobal(m, ".INCLUDE_DIRS", v, .default, false);
}
fn addDirectory(m: *Make, d: []const u8) Error!void {
    const p = try m.path(d);
    defer m.gpa.free(p);
    const st = m.sys.stat(p, true) catch return;
    if (st.kind != .dir) return;
    var n = d.len;
    while (n > 1 and d[n - 1] == '/') n -= 1;
    try m.include_dirs.append(m.gpa, try m.arena().dupe(u8, d[0..n]));
}

fn readAll(m: *Make) Error!void {
    const o = &m.opt;
    try setIncludes(m);
    for (o.evals.items) |e| try read.evalText(m, e, .{});
    {
        const s = try vars.valueOf(m, "MAKEFILES");
        defer m.gpa.free(s);
        var it: text.Words = .init(s);
        while (it.next()) |w| try read.readMakefile(m, w, .{ .included = true, .optional = true, .set_default = false });
    }
    if (o.makefiles.items.len > 0) {
        var stdin = false;
        for (o.makefiles.items) |f| {
            if (!eql(f, "-")) {
                try read.readMakefile(m, try tildeName(m, f), .{});
                continue;
            }
            if (stdin) return m.fatal(.{}, "Makefile from standard input specified twice", .{});
            stdin = true;
            try readStdin(m);
        }
        return;
    }
    const names = [_][]const u8{ "GNUmakefile", "makefile", "Makefile" };
    for (names) |n| if (try dirs.exists(m, n)) return read.readMakefile(m, n, .{});
    // None is there; a rule may make one.
    for (names) |n| {
        const f = try files.enter(m, n);
        try m.makefiles.append(m.gpa, .{ .file = f, .optional = true });
    }
    m.no_makefile = true;
}

/// Kept in a file, for make may start over and must read it again.
fn readStdin(m: *Make) Error!void {
    if (m.opt.temp_stdin) |p| {
        m.stdin_file = p;
        const f = try files.enter(m, p);
        f.updated = true;
        f.state = .finished;
        f.result = .success;
        return read.readMakefile(m, p, .{});
    }
    var body: text.List = .empty;
    defer body.deinit(m.gpa);
    try functions.readAll(m, &body, 0, "stdin");
    const p = try std.fmt.allocPrintSentinel(m.arena(), "{s}/GmIn{x:0>12}", .{ m.tmpDir(), m.sys.random() & 0xFFFF_FFFF_FFFF }, 0);
    const fd = m.sys.open(p, .{ .read = false, .write = true, .create = true, .exclusive = true }, 0o600) catch
        return m.fatal(.{}, "cannot store makefile from stdin to a temporary file", .{});
    m.stdin_file = p;
    m.writeAll(fd, body.items);
    m.sys.close(fd);
    const f = try files.enter(m, p);
    // Nothing remakes it.
    f.updated = true;
    f.state = .finished;
    f.result = .success;
    try read.readMakefile(m, p, .{});
}

fn afterReading(m: *Make) Error!void {
    const o = &m.opt;
    m.loc = .{};
    try rules.finish(m);
    if (o.no_vars) o.no_rules = true;
    m.jobs_ready = true;
    try job.setup(m);
    try options.define(m, true);
    try builtin.addRules(m);
    try dirs.finishVpaths(m);
    for (o.old_files.items) |n| {
        const f = try files.enter(m, try tildeName(m, n));
        f.mtime = Time.old;
        f.mtime_before = Time.old;
        f.updated = true;
        f.result = .success;
        f.state = .finished;
    }
}

/// Files that are to count as new.
fn markNew(m: *Make) Error!void {
    for (m.opt.new_files.items) |n| {
        const f = try files.enter(m, try tildeName(m, n));
        f.mtime = Time.new;
        f.mtime_before = Time.new;
    }
}

fn remakeMakefiles(m: *Make) Error!void {
    const o = &m.opt;
    var list: std.ArrayList(files.Goal) = .empty;
    defer list.deinit(m.gpa);
    for (m.makefiles.items) |g| {
        const f = files.actual(g.file);
        // These would be remade for ever.
        var skip = f.phony;
        var x: ?*files.File = f.first;
        while (x) |y| : (x = y.next) {
            if (y.deps.items.len == 0 and y.cmds != null) skip = true;
        }
        if (skip) {
            m.trace(.verbose, 0, "Makefile '{s}' might loop; not remaking it.", .{f.name});
            continue;
        }
        try list.append(m.gpa, g);
    }
    // The second time, what is always new was made already.
    const early = m.restarts == 0;
    if (early) try markNew(m);
    if (list.items.len > 0) {
        const always = o.always_make;
        defer o.always_make = always;
        if (m.restarts > 0) o.always_make = false;
        m.trace(.basic, 0, "Updating makefiles....", .{});
        m.remaking_makefiles = true;
        const status = update.goals(m, list.items);
        m.remaking_makefiles = false;
        const r = try status;
        var changed = false;
        var remade = false;
        var failed = false;
        for (list.items) |*g| {
            const f = files.actual(g.file);
            if (f.updated) {
                if (f.result == .success) {
                    changed = changed or try update.timeHere(m, f) != g.before;
                } else if (!g.optional) {
                    m.warn(g.loc, "Failed to remake makefile '{s}'.", .{f.name});
                    const t = try update.timeHere(m, f);
                    remade = remade or (t != Time.missing and t != g.before);
                    failed = true;
                }
            } else if (!g.optional) {
                m.warn(g.loc, "Included makefile '{s}' was not found.", .{f.name});
                failed = true;
            }
        }
        if ((r == .success and changed) or remade) return startOver(m);
        if (failed) {
            m.exit_code = 2;
            return error.Exit;
        }
        if (r == .failed or r == .question) {
            for (list.items) |g| if (!g.optional and files.actual(g.file).result == .failed) {
                m.exit_code = 2;
                return error.Exit;
            };
        }
    }
    // Those that are not remade must be there.
    var absent = false;
    for (m.makefiles.items) |*g| if (g.failure) |e| if (!g.optional and !files.actual(g.file).updated) {
        m.warn(g.loc, "{s}: {s}", .{ g.file.name, sysm.message(e) });
        absent = true;
    };
    if (absent) {
        m.exit_code = 2;
        return error.Exit;
    }
    if (!early) try markNew(m);
}

/// The makefiles changed: this program is replaced by a new run of itself.
fn startOver(m: *Make) Error {
    const a = m.arena();
    update.removeIntermediates(m, false);
    const p = m.path(m.start_cwd) catch return error.OutOfMemory;
    defer m.gpa.free(p);
    if (m.opt.chdirs.items.len > 0) m.sys.chdir(p) catch |e| return m.fatal(.{}, "chdir: {s}: {s}", .{ m.start_cwd, sysm.message(e) });
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    for (m.argv) |x| try argv.append(a, x.ptr);
    if (m.stdin_file) |s| if (m.opt.temp_stdin == null)
        try argv.insert(a, 1, (try std.fmt.allocPrintSentinel(a, "--temp-stdin={s}", .{s}, 0)).ptr);
    if (m.debugOn(.basic)) {
        try m.print("Re-executing[{d}]:", .{m.restarts + 1});
        for (argv.items) |x| try m.print(" {s}", .{x.?});
        try m.print("\n", .{});
    }
    var env: std.ArrayList(?[*:0]const u8) = .empty;
    for (m.environ) |e| {
        if (std.mem.startsWith(u8, std.mem.span(e), "MAKE_RESTARTS=")) continue;
        try env.append(a, e);
    }
    try env.append(a, (try std.fmt.allocPrintSentinel(a, "MAKE_RESTARTS={s}{d}", .{ if (m.entered) "-" else "", m.restarts + 1 }, 0)).ptr);
    const list = try env.toOwnedSliceSentinel(a, null);
    const name = try a.dupeSentinel(u8, if (m.argv.len > 0) m.argv[0] else "make", 0);
    const paths = try shell.search(a, list, name);
    m.entered = false;
    job.clear(m);
    const e = m.sys.exec(&.{ .argv = try argv.toOwnedSliceSentinel(a, null), .envp = list, .paths = paths, .shell = shell.default_shell });
    m.warn(.{}, "{s}: {s}", .{ name, sysm.message(e) });
    m.exit_code = 127;
    return error.Exit;
}

fn findGoals(m: *Make) Error![]files.Goal {
    var list: std.ArrayList(files.Goal) = .empty;
    const a = m.arena();
    for (m.opt.goals.items) |g| {
        const f = try files.enterMentioned(m, try tildeName(m, g));
        f.cmd_target = true;
        try list.append(a, .{ .file = f });
    }
    if (list.items.len > 0) return list.items;
    const s = try vars.valueOf(m, ".DEFAULT_GOAL");
    defer m.gpa.free(s);
    if (s.len > 0) if (files.lookup(m, s)) |f| {
        try list.append(a, .{ .file = files.actual(f) });
        return list.items;
    };
    const names = try read.parseNames(m, a, s, true);
    if (names.len > 1) return m.fatal(.{}, ".DEFAULT_GOAL contains more than one target", .{});
    if (names.len == 1) {
        const f = try files.enter(m, names[0].name);
        f.explicit = true;
        try list.append(a, .{ .file = f });
        return list.items;
    }
    if (m.no_makefile and m.makefiles.items.len <= 3) return m.fatal(.{}, "No targets specified and no makefile found", .{});
    return m.fatal(.{}, "No targets", .{});
}
