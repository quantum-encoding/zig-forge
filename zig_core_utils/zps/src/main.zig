//! zps - report processes, with the options and formats of procps ps.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const procfs = core.procfs;
const Process = procfs.Process;
const out = core.out;

pub const std_options = core.std_options;

const help =
    \\Usage: zps [options]
    \\
    \\Selection:
    \\ -A, -e               all processes
    \\ -a                   all with tty, except session leaders
    \\  a                   all with tty, including other users
    \\ -d                   all except session leaders
    \\ -N, --deselect       negate selection
    \\  r                   only running processes
    \\  T                   all processes on this terminal
    \\  x                   processes without controlling ttys
    \\ -C <command>         command name
    \\ -G, --Group <GID>    real group id or name
    \\ -g, --group <group>  session or effective group name
    \\ -p, p, --pid <PID>   process id
    \\     --ppid <PID>     parent process id
    \\ -s, --sid <session>  session id
    \\ -t, t, --tty <tty>   terminal
    \\ -u, U, --user <UID>  effective user id or name
    \\ -U, --User <UID>     real user id or name
    \\
    \\Output formats:
    \\ -F                   extra full
    \\ -f                   full-format, including command lines
    \\  f, --forest         ascii art process tree
    \\ -H                   show process hierarchy
    \\ -j                   jobs format
    \\  j                   BSD job control format
    \\ -l                   long format
    \\  l                   BSD long format
    \\ -o, o, --format <format>  user-defined format
    \\  u                   user-oriented format
    \\ -y                   do not show flags, show rss vs. addr (used with -l)
    \\
    \\Misc options:
    \\  k, --sort           sort keys, as in --sort=-pcpu,pid
    \\  c                   show true command name
    \\  h, --no-headers     do not print header at all
    \\  w                   unlimited output width when given twice
    \\  n                   display numeric uid
    \\ -V, V, --version     display version information and exit
    \\     --help           display this help and exit
    \\
    \\Threads are not listed separately.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zps", help, run);
}

fn bad(comptime fmt: []const u8, args: anytype) noreturn {
    out.flush();
    core.errOut().print("error: " ++ fmt ++
        \\
        \\
        \\Usage:
        \\ {s} [options]
        \\
        \\ Try '{s} --help' for additional help text.
        \\
        \\For more details see ps(1).
        \\
    , args ++ .{ core.name, core.name });
    sys.exit(1);
}

// ── Columns ─────────────────────────────────────────────────────────────────

const F = enum {
    pid, ppid, pgid, sid, tpgid, tname, tt, time, bsdtime, etime, etimes, comm, args, user, ruser, uid, ruid, group,
    rgroup, gid, rgid, pcpu, pmem, vsz, rss, stat, s, start, lstart, stime, bsdstart, ni, pri, opri, prio, nlwp, wchan,
    c, psr, cls, rtprio, sz, f, addr, minflt, majflt, trs, drs, uname, ucmd,
};

const Column = struct { f: F, head: []const u8, width: usize, right: bool = true };

const Spec = struct { []const u8, F, []const u8, usize, bool };
/// Name, field, heading, width, right-justified. Width 0 stands for pid width.
const specs = [_]Spec{
    .{ "pid", .pid, "PID", 0, true },          .{ "tgid", .pid, "TGID", 0, true },        .{ "ppid", .ppid, "PPID", 0, true },
    .{ "pgid", .pgid, "PGID", 0, true },       .{ "pgrp", .pgid, "PGRP", 0, true },       .{ "sid", .sid, "SID", 0, true },
    .{ "sess", .sid, "SESS", 0, true },        .{ "session", .sid, "SESS", 0, true },     .{ "tpgid", .tpgid, "TPGID", 0, true },
    .{ "tty", .tt, "TT", 8, false },           .{ "tt", .tt, "TT", 8, false },            .{ "tname", .tname, "TTY", 8, false },
    .{ "time", .time, "TIME", 8, true },       .{ "cputime", .time, "TIME", 8, true },    .{ "bsdtime", .bsdtime, "TIME", 6, true },
    .{ "etime", .etime, "ELAPSED", 11, true }, .{ "etimes", .etimes, "ELAPSED", 7, true }, .{ "comm", .comm, "COMMAND", 15, false },
    .{ "ucmd", .ucmd, "CMD", 15, false },      .{ "ucomm", .comm, "COMMAND", 15, false }, .{ "args", .args, "COMMAND", 27, false },
    .{ "command", .args, "COMMAND", 27, false }, .{ "cmd", .args, "CMD", 27, false },     .{ "fname", .comm, "COMMAND", 8, false },
    .{ "user", .user, "USER", 8, false },      .{ "euser", .user, "EUSER", 8, false },    .{ "uname", .user, "USER", 8, false },
    .{ "ruser", .ruser, "RUSER", 8, false },   .{ "uid", .uid, "UID", 5, true },          .{ "euid", .uid, "EUID", 5, true },
    .{ "ruid", .ruid, "RUID", 5, true },       .{ "group", .group, "GROUP", 8, false },   .{ "egroup", .group, "EGROUP", 8, false },
    .{ "rgroup", .rgroup, "RGROUP", 8, false }, .{ "gid", .gid, "GID", 5, true },         .{ "egid", .gid, "EGID", 5, true },
    .{ "rgid", .rgid, "RGID", 5, true },       .{ "pcpu", .pcpu, "%CPU", 4, true },       .{ "%cpu", .pcpu, "%CPU", 4, true },
    .{ "pmem", .pmem, "%MEM", 4, true },       .{ "%mem", .pmem, "%MEM", 4, true },       .{ "vsz", .vsz, "VSZ", 6, true },
    .{ "vsize", .vsz, "VSZ", 6, true },        .{ "rss", .rss, "RSS", 5, true },          .{ "rssize", .rss, "RSS", 5, true },
    .{ "rsz", .rss, "RSZ", 5, true },          .{ "stat", .stat, "STAT", 4, false },      .{ "s", .s, "S", 1, false },
    .{ "state", .s, "S", 1, false },           .{ "start", .start, "STARTED", 8, true },  .{ "lstart", .lstart, "STARTED", 24, true },
    .{ "stime", .stime, "STIME", 5, false },   .{ "start_time", .stime, "START", 5, false }, .{ "bsdstart", .bsdstart, "START", 6, false },
    .{ "ni", .ni, "NI", 3, true },             .{ "nice", .ni, "NI", 3, true },           .{ "pri", .pri, "PRI", 3, true },
    .{ "opri", .opri, "PRI", 3, true },        .{ "priority", .prio, "PRI", 3, true },    .{ "nlwp", .nlwp, "NLWP", 4, true },
    .{ "thcount", .nlwp, "THCNT", 5, true },   .{ "wchan", .wchan, "WCHAN", 6, false },   .{ "c", .c, "C", 2, true },
    .{ "psr", .psr, "PSR", 3, true },          .{ "cls", .cls, "CLS", 3, true },          .{ "class", .cls, "CLS", 3, true },
    .{ "rtprio", .rtprio, "RTPRIO", 6, true }, .{ "sz", .sz, "SZ", 5, true },             .{ "f", .f, "F", 1, false },
    .{ "flag", .f, "F", 1, false },            .{ "flags", .f, "F", 1, false },           .{ "addr", .addr, "ADDR", 4, false },
    .{ "min_flt", .minflt, "MINFL", 6, true }, .{ "minflt", .minflt, "MINFLT", 6, true }, .{ "maj_flt", .majflt, "MAJFL", 6, true },
    .{ "majflt", .majflt, "MAJFLT", 6, true }, .{ "trs", .trs, "TRS", 4, true },          .{ "drs", .drs, "DRS", 5, true },
};

var pid_width: usize = 5;
var columns: std.ArrayListUnmanaged(Column) = .empty;

fn find(name: []const u8) ?Column {
    for (specs) |s| if (std.mem.eql(u8, s[0], name))
        return .{ .f = s[1], .head = s[2], .width = if (s[3] == 0) pid_width else s[3], .right = s[4] };
    return null;
}

/// Add columns from "a,b=Head,c". A "=" gives the rest of the text as heading.
fn addColumns(list: []const u8) void {
    var rest = list;
    while (rest.len > 0) {
        const e = std.mem.indexOfAny(u8, rest, ", ") orelse rest.len;
        const eq = std.mem.indexOfScalar(u8, rest[0..e], '=');
        const name = rest[0 .. eq orelse e];
        if (name.len == 0) bad("improper format list", .{});
        var c = find(name) orelse bad("unknown user-defined format specifier \"{s}\"", .{name});
        if (eq) |k| {
            // A comma ends the heading only when another "=" follows it, or when the
            // heading is empty: "pid=X,user=Y" is two columns, "pid=A,B" is one.
            var stop = rest.len;
            if (std.mem.indexOfScalarPos(u8, rest, k, ',')) |c1| {
                if (c1 == k + 1 or std.mem.indexOfScalarPos(u8, rest, c1, '=') != null) stop = c1;
            }
            c.head = rest[k + 1 .. stop];
            c.width = @max(c.width, c.head.len);
            columns.append(core.arena, c) catch core.oom();
            rest = if (stop < rest.len) rest[stop + 1 ..] else "";
            continue;
        }
        columns.append(core.arena, c) catch core.oom();
        rest = if (e < rest.len) rest[e + 1 ..] else "";
        if (e < list.len and rest.len == 0 and list[list.len - 1] == ',') bad("improper format list", .{});
    }
}

/// Fixed formats, whose headings and widths differ slightly from the names above.
fn layout(l: []const struct { F, []const u8, usize, bool }) void {
    for (l) |x| columns.append(core.arena, .{ .f = x[0], .head = x[1], .width = if (x[2] == 0) pid_width else x[2], .right = x[3] }) catch core.oom();
}

// ── Options ─────────────────────────────────────────────────────────────────

const Kind = enum { default, bsd, full, extra, long, bsd_long, jobs, bsd_jobs, user, signal, virtual };

const Select = struct {
    all: bool = false,
    a: bool = false,
    d: bool = false,
    bsd_a: bool = false,
    bsd_x: bool = false,
    bsd_t: bool = false,
    running: bool = false,
    negate: bool = false,
    /// Any BSD-style option was used, which changes the default selection.
    bsd: bool = false,
    pids: std.ArrayListUnmanaged(i64) = .empty,
    ppids: std.ArrayListUnmanaged(i64) = .empty,
    sids: std.ArrayListUnmanaged(i64) = .empty,
    euids: std.ArrayListUnmanaged(i64) = .empty,
    ruids: std.ArrayListUnmanaged(i64) = .empty,
    rgids: std.ArrayListUnmanaged(i64) = .empty,
    egids: std.ArrayListUnmanaged(i64) = .empty,
    ttys: std.ArrayListUnmanaged(i64) = .empty,
    names: std.ArrayListUnmanaged([]const u8) = .empty,
    lists: bool = false,
};
var sel: Select = .{};
var kind: Kind = .default;
var no_header = false;
var no_flags = false;
var hierarchy = false;
var forest = false;
var true_name = false;
var numeric = false;
var wide: u8 = 0;
var sort_keys: std.ArrayListUnmanaged(struct { f: F, down: bool }) = .empty;

const Args = struct {
    list: []const []const u8,
    i: usize = 0,

    /// The value of an option: the rest of its word or the next word.
    fn value(a: *Args, rest: []const u8, comptime missing: []const u8) []const u8 {
        if (rest.len > 0) return rest;
        if (a.i < a.list.len) {
            a.i += 1;
            return a.list[a.i - 1];
        }
        bad(missing, .{});
    }
};

fn numbers(l: *std.ArrayListUnmanaged(i64), v: []const u8, comptime what: []const u8) void {
    sel.lists = true;
    var it = std.mem.tokenizeAny(u8, v, ", \t");
    var any = false;
    while (it.next()) |x| {
        any = true;
        const n = std.fmt.parseInt(u31, x, 10) catch bad(what ++ " ID list syntax error", .{});
        if (n == 0) bad(what ++ " ID out of range", .{});
        l.append(core.arena, n) catch core.oom();
    }
    if (!any) bad(what ++ " ID list syntax error", .{});
}

fn usersOrGroups(l: *std.ArrayListUnmanaged(i64), v: []const u8, comptime group: bool) void {
    sel.lists = true;
    var it = std.mem.tokenizeAny(u8, v, ", \t");
    while (it.next()) |x| {
        const n = (if (group) core.users.gidOf(x) else core.users.uidOf(x)) orelse
            bad((if (group) "group" else "user") ++ " name does not exist", .{});
        l.append(core.arena, n) catch core.oom();
    }
}

fn terminals(v: []const u8) void {
    sel.lists = true;
    var it = std.mem.tokenizeAny(u8, v, ", \t");
    while (it.next()) |x| {
        if (std.mem.eql(u8, x, "-") or std.mem.eql(u8, x, "?")) {
            sel.ttys.append(core.arena, 0) catch core.oom();
            continue;
        }
        const st = for ([_][]const u8{ "", "/dev/", "/dev/tty", "/dev/pts/" }) |pre| {
            const p = std.mem.concat(core.arena, u8, &.{ pre, x }) catch core.oom();
            if (p[0] != '/') continue;
            const s = sys.stat(p) catch continue;
            if (s.kind() == sys.S.IFCHR) break s;
        } else bad("TTY could not be found", .{});
        sel.ttys.append(core.arena, (st.rdev_major << 8) | (st.rdev_minor & 0xff) | ((st.rdev_minor & 0xfff00) << 12)) catch core.oom();
    }
}

fn sortBy(v: []const u8) void {
    var it = std.mem.tokenizeAny(u8, v, ", ");
    while (it.next()) |x0| {
        const down = x0[0] == '-';
        const x = if (down or x0[0] == '+') x0[1..] else x0;
        const c = find(x) orelse bad("unknown sort specifier", .{});
        sort_keys.append(core.arena, .{ .f = c.f, .down = down }) catch core.oom();
    }
}

fn long(a: *Args, w: []const u8) void {
    const eq = std.mem.indexOfScalar(u8, w, '=');
    const n = w[0 .. eq orelse w.len];
    const rest = if (eq) |k| w[k + 1 ..] else "";
    const is = struct {
        fn f(x: []const u8, l: []const []const u8) bool {
            for (l) |y| if (std.mem.eql(u8, x, y)) return true;
            return false;
        }
    }.f;
    if (is(n, &.{"help"})) core.help();
    if (is(n, &.{"version"})) core.version();
    if (is(n, &.{"deselect"})) {
        sel.negate = true;
    } else if (is(n, &.{ "no-headers", "no-heading", "noheader", "noheaders", "noheading", "noheadings" })) {
        no_header = true;
    } else if (is(n, &.{ "headers", "cumulative", "width", "cols", "columns", "rows", "lines" })) {
        if (std.mem.startsWith(u8, n, "col") or is(n, &.{"width"})) {
            screen = std.fmt.parseInt(usize, a.value(rest, "columns must be greater than 0"), 10) catch bad("columns must be greater than 0", .{});
        } else if (is(n, &.{ "rows", "lines" })) _ = a.value(rest, "number of rows must follow --rows");
    } else if (is(n, &.{"forest"})) {
        forest = true;
    } else if (is(n, &.{"sort"})) {
        sortBy(a.value(rest, "long sort specification must follow 'k'"));
    } else if (is(n, &.{"format"})) {
        addColumns(a.value(rest, "format specification must follow --format"));
    } else if (is(n, &.{"pid"})) {
        numbers(&sel.pids, a.value(rest, "list of process IDs must follow --pid"), "process");
    } else if (is(n, &.{"ppid"})) {
        numbers(&sel.ppids, a.value(rest, "list of process IDs must follow --ppid"), "process");
    } else if (is(n, &.{"sid"})) {
        numbers(&sel.sids, a.value(rest, "some sid thing(s) must follow --sid"), "session");
    } else if (is(n, &.{"tty"})) {
        terminals(a.value(rest, "list of terminals must follow --tty"));
    } else if (is(n, &.{"user"})) {
        usersOrGroups(&sel.euids, a.value(rest, "list of users must follow --user"), false);
    } else if (is(n, &.{"User"})) {
        usersOrGroups(&sel.ruids, a.value(rest, "list of real users must follow --User"), false);
    } else if (is(n, &.{"group"})) {
        usersOrGroups(&sel.egids, a.value(rest, "list of effective groups must follow --group"), true);
    } else if (is(n, &.{"Group"})) {
        usersOrGroups(&sel.rgids, a.value(rest, "list of real groups must follow --Group"), true);
    } else bad("unknown gnu long option", .{});
}

fn dashed(a: *Args, w: []const u8) void {
    var i: usize = 0;
    while (i < w.len) {
        const rest = w[i + 1 ..];
        switch (w[i]) {
            'A', 'e' => sel.all = true,
            'a' => sel.a = true,
            'd' => sel.d = true,
            'N' => sel.negate = true,
            'f' => kind = .full,
            'F' => kind = .extra,
            'l' => kind = .long,
            'j' => kind = .jobs,
            'y' => no_flags = true,
            'H' => hierarchy = true,
            'w' => wide +|= 1,
            'c' => true_name = true,
            'V' => core.version(),
            'L', 'T', 'm' => bad("thread display is not supported", .{}),
            'C' => {
                sel.lists = true;
                var it = std.mem.tokenizeAny(u8, a.value(rest, "list of command names must follow -C"), ", \t");
                while (it.next()) |x| sel.names.append(core.arena, x) catch core.oom();
                return;
            },
            'p' => return numbers(&sel.pids, a.value(rest, "list of process IDs must follow -p"), "process"),
            'q' => return numbers(&sel.pids, a.value(rest, "list of process IDs must follow -q"), "process"),
            's' => return numbers(&sel.sids, a.value(rest, "list of session IDs must follow -s"), "session"),
            'u' => return usersOrGroups(&sel.euids, a.value(rest, "list of users must follow -u"), false),
            'U' => return usersOrGroups(&sel.ruids, a.value(rest, "list of real users must follow -U"), false),
            'G' => return usersOrGroups(&sel.rgids, a.value(rest, "list of real groups must follow -G"), true),
            'g' => {
                // Numbers are session leaders; names are effective groups.
                const v = a.value(rest, "list of session leaders OR effective group names must follow -g");
                if (std.ascii.isDigit(v[0])) return numbers(&sel.sids, v, "session");
                return usersOrGroups(&sel.egids, v, true);
            },
            't' => return terminals(a.value(rest, "list of terminals (pty, tty...) must follow -t")),
            'o' => return addColumns(a.value(rest, "format specification must follow -o")),
            else => bad("unsupported SysV option", .{}),
        }
        i += 1;
    }
}

fn plain(a: *Args, w: []const u8) void {
    if (std.ascii.isDigit(w[0])) {
        sel.bsd = true;
        return numbers(&sel.pids, w, "process");
    }
    sel.bsd = true;
    for (w, 0..) |c, i| {
        const rest = w[i + 1 ..];
        switch (c) {
            'a' => sel.bsd_a = true,
            'x' => sel.bsd_x = true,
            'r' => sel.running = true,
            'T' => sel.bsd_t = true,
            'u' => kind = .user,
            'l' => kind = .bsd_long,
            'j' => kind = .bsd_jobs,
            's' => kind = .signal,
            'v' => kind = .virtual,
            'f' => forest = true,
            'c' => true_name = true,
            'n' => numeric = true,
            'h' => no_header = true,
            'w' => wide +|= 1,
            'g', 'e', 'S' => {},
            'V' => core.version(),
            'p' => return numbers(&sel.pids, a.value(rest, "list of process IDs must follow p"), "process"),
            'U' => return usersOrGroups(&sel.euids, a.value(rest, "list of users must follow U"), false),
            't' => return terminals(a.value(rest, "list of terminals must follow t")),
            'o' => return addColumns(a.value(rest, "format specification must follow o")),
            'k' => return sortBy(a.value(rest, "long sort specification must follow 'k'")),
            'H', 'L', 'm' => bad("thread display is not supported", .{}),
            '-' => bad("embedded '-' among BSD options makes no sense", .{}),
            else => bad("unsupported option (BSD syntax)", .{}),
        }
    }
}

// ── Values ──────────────────────────────────────────────────────────────────

var up: u64 = 0;
var boot: i64 = 0;
var now: sys.Time = undefined;
var zone: core.time.Zone = undefined;
var memory: u64 = 1;
var page: u64 = 4096;
var names: core.users.Names = .{};
var screen: usize = 0;

fn seconds(p: *const Process) u64 {
    return (p.stat.utime + p.stat.stime) / procfs.hz;
}
fn elapsed(p: *const Process) u64 {
    return (up -| p.stat.start) / procfs.hz;
}
/// Tenths of a percent of one processor over the life of the process.
fn cpuShare(p: *const Process) u64 {
    const e = elapsed(p);
    return if (e == 0) 0 else (p.stat.utime + p.stat.stime) * 1000 / procfs.hz / e;
}
fn started(p: *const Process) core.time.Tm {
    return zone.tm(.{ .sec = boot + @as(i64, @intCast(p.stat.start / procfs.hz)) });
}

fn clip(b: []u8, name: ?[]const u8, id: u32) []const u8 {
    const n = name orelse return std.fmt.bufPrint(b, "{d}", .{id}) catch "?";
    if (n.len <= 8) return n;
    // A longer name is cut and marked, so it is not taken for another user.
    return std.fmt.bufPrint(b, "{s}+", .{n[0..7]}) catch n;
}

fn dayClock(b: []u8, s: u64, comptime always_hours: bool) []const u8 {
    const d = s / 86400;
    const h = s / 3600 % 24;
    const m = s / 60 % 60;
    if (d > 0) return std.fmt.bufPrint(b, "{d}-{d:0>2}:{d:0>2}:{d:0>2}", .{ d, h, m, s % 60 }) catch "?";
    if (h > 0 or always_hours) return std.fmt.bufPrint(b, "{d:0>2}:{d:0>2}:{d:0>2}", .{ h, m, s % 60 }) catch "?";
    return std.fmt.bufPrint(b, "{d:0>2}:{d:0>2}", .{ m, s % 60 }) catch "?";
}

fn stamp(b: []u8, f: []const u8, t: core.time.Tm) []const u8 {
    var q: core.quote.Buf = .{};
    core.time.strftime(&q, f, t);
    @memcpy(b[0..q.len], q.text());
    return b[0..q.len];
}

fn commandName(p: *const Process) []const u8 {
    if (p.stat.state != 'Z') return p.stat.comm;
    return std.mem.concat(core.arena, u8, &.{ p.stat.comm, " <defunct>" }) catch core.oom();
}

fn commandLine(p: *const Process) []const u8 {
    if (true_name) return commandName(p);
    if (p.cmdline()) |c| return c;
    const e: []const u8 = if (p.stat.state == 'Z') " <defunct>" else "";
    return std.mem.concat(core.arena, u8, &.{ "[", p.stat.comm, "]", e }) catch core.oom();
}

fn value(b: []u8, f: F, p: *const Process) []const u8 {
    const s = &p.stat;
    const n = struct {
        fn dec(x: []u8, v: anytype) []const u8 {
            return std.fmt.bufPrint(x, "{d}", .{v}) catch "?";
        }
        fn tenths(x: []u8, v: u64) []const u8 {
            if (v > 999) return std.fmt.bufPrint(x, "{d}", .{v / 10}) catch "?";
            return std.fmt.bufPrint(x, "{d}.{d}", .{ v / 10, v % 10 }) catch "?";
        }
    };
    return switch (f) {
        .pid => n.dec(b, p.pid),
        .ppid => n.dec(b, s.ppid),
        .pgid => n.dec(b, s.pgrp),
        .sid => n.dec(b, s.session),
        .tpgid => n.dec(b, s.tpgid),
        .tname, .tt => procfs.ttyName(b, s.tty),
        .time => dayClock(b, seconds(p), true),
        .bsdtime => std.fmt.bufPrint(b, "{d}:{d:0>2}", .{ seconds(p) / 60, seconds(p) % 60 }) catch "?",
        .etime => dayClock(b, elapsed(p), false),
        .etimes => n.dec(b, elapsed(p)),
        .comm => s.comm,
        .ucmd => commandName(p),
        .args => commandLine(p),
        .user => if (numeric) n.dec(b, p.euid) else clip(b, names.user(p.euid), p.euid),
        .ruser => clip(b, names.user(p.ruid), p.ruid),
        .uname => clip(b, names.user(p.euid), p.euid),
        .uid => n.dec(b, p.euid),
        .ruid => n.dec(b, p.ruid),
        .group => clip(b, names.groupName(p.egid), p.egid),
        .rgroup => clip(b, names.groupName(p.rgid), p.rgid),
        .gid => n.dec(b, p.egid),
        .rgid => n.dec(b, p.rgid),
        .pcpu => n.tenths(b, cpuShare(p)),
        .pmem => n.tenths(b, @min(999, p.rss * 1000 / memory)),
        .vsz => n.dec(b, s.vsize / 1024),
        .rss => n.dec(b, p.rss),
        .stat => blk: {
            var i: usize = 1;
            b[0] = s.state;
            for ([_]struct { u8, bool }{
                .{ '<', s.nice < 0 },        .{ 'N', s.nice > 0 },    .{ 'L', p.locked > 0 },
                .{ 's', s.session == p.pid }, .{ 'l', s.threads > 1 }, .{ '+', s.tpgid > 0 and s.pgrp == s.tpgid },
            }) |x| if (x[1]) {
                b[i] = x[0];
                i += 1;
            };
            break :blk b[0..i];
        },
        .s => blk: {
            b[0] = s.state;
            break :blk b[0..1];
        },
        .start => stamp(b, if (elapsed(p) > 86400) "  %b %d" else "%H:%M:%S", started(p)),
        .lstart => stamp(b, "%a %b %e %H:%M:%S %Y", started(p)),
        .stime => blk: {
            const t = started(p);
            const today = zone.tm(now);
            break :blk stamp(b, if (t.year != today.year) "%Y" else if (t.yday != today.yday) "%b%d" else "%H:%M", t);
        },
        .bsdstart => stamp(b, if (elapsed(p) > 86400) "%b %d" else " %H:%M", started(p)),
        .ni => if (s.policy == 1 or s.policy == 2) "-" else n.dec(b, s.nice),
        .pri => n.dec(b, 39 - s.prio),
        .opri => n.dec(b, 60 + s.prio),
        .prio => n.dec(b, s.prio),
        .nlwp => n.dec(b, s.threads),
        .wchan => blk: {
            const w = p.wchan();
            break :blk w[0..@min(w.len, 6)];
        },
        .c => n.dec(b, @min(99, cpuShare(p) / 10)),
        .psr => n.dec(b, s.cpu),
        .cls => switch (s.policy) {
            0 => "TS",
            1 => "FF",
            2 => "RR",
            3 => "B",
            4 => "ISO",
            5 => "IDL",
            6 => "DLN",
            else => "?",
        },
        .rtprio => if (s.policy == 1 or s.policy == 2) n.dec(b, s.rt_prio) else "-",
        .sz => n.dec(b, s.vsize / page),
        .f => n.dec(b, s.flags >> 6 & 7),
        .addr => "-",
        .minflt => n.dec(b, s.minflt),
        .majflt => n.dec(b, s.majflt),
        .trs => n.dec(b, (s.end_code -% s.start_code) / 1024),
        .drs => n.dec(b, (s.vsize -| (s.end_code -% s.start_code)) / 1024),
    };
}

/// The figure a numeric field sorts by; null for text.
fn sortNumber(f: F, p: *const Process) ?i128 {
    return switch (f) {
        .pid => p.pid,
        .ppid => p.stat.ppid,
        .pgid => p.stat.pgrp,
        .sid => p.stat.session,
        .tpgid => p.stat.tpgid,
        .time, .bsdtime => p.stat.utime + p.stat.stime,
        .etime, .etimes => -@as(i128, p.stat.start),
        .start, .lstart, .stime, .bsdstart => p.stat.start,
        .uid => p.euid,
        .ruid => p.ruid,
        .gid => p.egid,
        .rgid => p.rgid,
        .pcpu, .c => cpuShare(p),
        .pmem, .rss => p.rss,
        .vsz, .sz => p.stat.vsize,
        .ni => p.stat.nice,
        .pri => -p.stat.prio,
        .opri, .prio => p.stat.prio,
        .nlwp => p.stat.threads,
        .psr => p.stat.cpu,
        .tname, .tt => p.stat.tty,
        .minflt => p.stat.minflt,
        .majflt => p.stat.majflt,
        else => null,
    };
}

fn before(_: void, a: *const Process, b: *const Process) bool {
    for (sort_keys.items) |k| {
        var x: [300]u8 = undefined;
        var y: [300]u8 = undefined;
        const o = if (sortNumber(k.f, a)) |n| std.math.order(n, sortNumber(k.f, b).?) else std.mem.order(u8, value(&x, k.f, a), value(&y, k.f, b));
        if (o != .eq) return (o == .lt) != k.down;
    }
    return a.pid < b.pid;
}

// ── Selecting and printing ──────────────────────────────────────────────────

fn in(l: std.ArrayListUnmanaged(i64), v: i64) bool {
    return std.mem.indexOfScalar(i64, l.items, v) != null;
}

fn wanted(p: *const Process, me: *const Process) bool {
    const s = &p.stat;
    var yes = false;
    const leader = s.session == p.pid;
    if (sel.lists) {
        yes = in(sel.pids, p.pid) or in(sel.ppids, s.ppid) or in(sel.sids, s.session) or in(sel.euids, p.euid) or
            in(sel.ruids, p.ruid) or in(sel.rgids, p.rgid) or in(sel.egids, p.egid) or in(sel.ttys, s.tty);
        for (sel.names.items) |n| if (std.mem.eql(u8, n[0..@min(n.len, 15)], s.comm)) {
            yes = true;
        };
    }
    if (sel.all or (sel.a and s.tty != 0 and !leader) or (sel.d and !leader)) yes = true;
    if (sel.bsd_a or sel.bsd_x or sel.bsd_t) {
        const tty_ok = if (sel.bsd_t) s.tty == me.stat.tty else sel.bsd_x or s.tty != 0;
        if (tty_ok and (sel.bsd_a or p.euid == me.euid)) yes = true;
    } else if (!sel.lists and !sel.all and !sel.a and !sel.d) {
        yes = p.euid == me.euid and (if (sel.bsd) s.tty != 0 else s.tty == me.stat.tty);
    }
    if (sel.negate) yes = !yes;
    return yes and (!sel.running or s.state == 'R' or s.state == 'D');
}

fn row(cells: []const []const u8, indent: []const u8) void {
    var pos: usize = 0;
    var start: usize = 0;
    for (cells, columns.items, 0..) |t0, c, i| {
        const last = i + 1 == columns.items.len;
        const command = c.f == .args or c.f == .comm or c.f == .ucmd;
        const t = if (command and indent.len > 0) std.mem.concat(core.arena, u8, &.{ indent, t0 }) catch core.oom() else t0;
        const w = core.ls.columnsOf(t);
        // Each column aims for its own place, so one long value shifts only the
        // columns it runs into.
        const goal = if (c.right) (start + c.width) -| w else start;
        const pad = if (goal > pos) goal - pos else @intFromBool(i > 0);
        out.splat(' ', pad);
        pos += pad;
        var room = w;
        if (screen > 0) room = @min(room, screen -| pos);
        if (!last and !c.right and command) room = @min(room, c.width);
        if (command) shown(t, room) else out.write(t[0..@min(t.len, @max(room, @intFromBool(screen == 0) * t.len))]);
        pos += @min(w, room);
        start += c.width + 1;
    }
    out.byte('\n');
}

/// Command text with bytes a terminal might act on replaced.
fn shown(t: []const u8, room: usize) void {
    var i: usize = 0;
    var n: usize = 0;
    while (i < t.len and n < room) {
        const len = if (core.utf8) std.unicode.utf8ByteSequenceLength(t[i]) catch 1 else 1;
        if (len > 1 and i + len <= t.len and std.unicode.utf8ValidateSlice(t[i..][0..len])) {
            out.write(t[i..][0..len]);
        } else out.byte(if (t[i] >= 32 and t[i] < 127) t[i] else if (core.utf8) '?' else '.');
        i += @min(len, t.len - i);
        n += 1;
    }
}

fn line(p: *const Process, indent: []const u8) void {
    const cells = core.alloc([]const u8, columns.items.len);
    for (columns.items, cells) |c, *t| {
        var b: [64]u8 = undefined;
        t.* = core.dupe(value(&b, c.f, p));
    }
    row(cells, indent);
}

/// Print a process and those below it. `lines` draws the branches for --forest.
fn tree(list: []const *const Process, p: *const Process, depth: usize, trunk: []const u8, last: bool) void {
    var next: []const u8 = trunk;
    if (depth == 0) {
        line(p, "");
    } else if (forest) {
        line(p, std.mem.concat(core.arena, u8, &.{ trunk, " \\_ " }) catch core.oom());
        next = std.mem.concat(core.arena, u8, &.{ trunk, if (last) "    " else " |  " }) catch core.oom();
    } else {
        next = std.mem.concat(core.arena, u8, &.{ trunk, "  " }) catch core.oom();
        line(p, next);
    }
    var kid: ?*const Process = null;
    for (list) |c| if (c.stat.ppid == p.pid and c.pid != p.pid) {
        if (kid) |k| tree(list, k, depth + 1, next, false);
        kid = c;
    };
    if (kid) |k| tree(list, k, depth + 1, next, true);
}

fn run(args: []const []const u8) u8 {
    var b: [32]u8 = undefined;
    if (core.input.readInto(sys.cwd, "/proc/sys/kernel/pid_max", &b)) |t| {
        const n = std.fmt.parseInt(u64, std.mem.trim(u8, t, " \n"), 10) catch 32768;
        pid_width = @max(5, (std.fmt.bufPrint(&b, "{d}", .{n -| 1}) catch unreachable).len);
    } else |_| {}
    zone = .local();
    var a: Args = .{ .list = args };
    while (a.i < args.len) {
        const w = args[a.i];
        a.i += 1;
        if (w.len == 0) bad("garbage option", .{});
        if (std.mem.startsWith(u8, w, "--")) {
            long(&a, w[2..]);
        } else if (w[0] == '-') {
            if (w.len == 1) bad("must set personality to get -x option", .{});
            // "-aux" is taken for "aux", and "-1" for "1".
            if (std.mem.eql(u8, w, "-aux") and core.users.byName("x") == null or std.ascii.isDigit(w[1])) plain(&a, w[1..]) else dashed(&a, w[1..]);
        } else plain(&a, w);
    }
    if (columns.items.len == 0) {
        if (kind == .default and sel.bsd) kind = .bsd;
        format();
    }
    page = sys.pageSize();
    memory = procfs.meminfo("MemTotal") orelse 1;
    const list = procfs.all() catch |e| core.dieErr(1, e, "cannot read /proc", .{});
    up = procfs.uptime() orelse 0;
    now = sys.now(.real);
    boot = procfs.bootTime() orelse now.sec - @as(i64, @intCast(up / procfs.hz));
    const me = procfs.read(sys.getpid()) orelse core.die(1, "cannot read /proc/self", .{});
    if (screen == 0 and wide < 2) if (sys.winsize(1)) |w| {
        screen = if (wide == 1) @max(132, w.cols) else w.cols;
    };

    if (!no_header) {
        var any = false;
        const heads = core.alloc([]const u8, columns.items.len);
        for (columns.items, heads) |c, *h| {
            h.* = c.head;
            if (c.head.len > 0) any = true;
        }
        if (any) row(heads, "");
    }
    var chosen: std.ArrayListUnmanaged(*const Process) = .empty;
    for (list) |*p| if (wanted(p, &me)) chosen.append(core.arena, p) catch core.oom();
    if (sort_keys.items.len > 0) std.mem.sort(*const Process, chosen.items, {}, before);
    if (!hierarchy and !forest) {
        for (chosen.items) |p| line(p, "");
    } else for (chosen.items) |p| {
        // A process whose parent is not shown starts a tree of its own.
        const child = for (chosen.items) |q| {
            if (q.pid == p.stat.ppid) break true;
        } else false;
        if (!child) tree(chosen.items, p, 0, "", true);
    }
    return if (chosen.items.len > 0) 0 else 1;
}

fn format() void {
    switch (kind) {
        .default => layout(&.{ .{ .pid, "PID", 0, true }, .{ .tname, "TTY", 8, false }, .{ .time, "TIME", 8, true }, .{ .ucmd, "CMD", 15, false } }),
        .bsd => layout(&.{ .{ .pid, "PID", 0, true }, .{ .tname, "TTY", 8, false }, .{ .stat, "STAT", 4, false }, .{ .bsdtime, "TIME", 6, true }, .{ .args, "COMMAND", 27, false } }),
        .full => layout(&.{ .{ .uname, "UID", 8, false }, .{ .pid, "PID", 0, true }, .{ .ppid, "PPID", 0, true }, .{ .c, "C", 2, true }, .{ .stime, "STIME", 5, false }, .{ .tname, "TTY", 8, false }, .{ .time, "TIME", 8, true }, .{ .args, "CMD", 27, false } }),
        .extra => layout(&.{ .{ .uname, "UID", 8, false }, .{ .pid, "PID", 0, true }, .{ .ppid, "PPID", 0, true }, .{ .c, "C", 2, true }, .{ .sz, "SZ", 5, true }, .{ .rss, "RSS", 5, true }, .{ .psr, "PSR", 3, true }, .{ .stime, "STIME", 5, false }, .{ .tname, "TTY", 8, false }, .{ .time, "TIME", 8, true }, .{ .args, "CMD", 27, false } }),
        .long => {
            if (!no_flags) layout(&.{.{ .f, "F", 1, false }});
            layout(&.{ .{ .s, "S", 1, false }, .{ .uid, "UID", 5, true }, .{ .pid, "PID", 0, true }, .{ .ppid, "PPID", 0, true }, .{ .c, "C", 2, true }, .{ .opri, "PRI", 3, true }, .{ .ni, "NI", 3, true } });
            if (no_flags) layout(&.{.{ .rss, "RSS", 5, true }}) else layout(&.{.{ .addr, "ADDR", 1, false }});
            layout(&.{ .{ .sz, "SZ", 5, true }, .{ .wchan, "WCHAN", 6, false }, .{ .tname, "TTY", 8, false }, .{ .time, "TIME", 8, true }, .{ .ucmd, "CMD", 15, false } });
        },
        .bsd_long => layout(&.{ .{ .f, "F", 1, false }, .{ .uid, "UID", 5, true }, .{ .pid, "PID", 0, true }, .{ .ppid, "PPID", 0, true }, .{ .prio, "PRI", 3, true }, .{ .ni, "NI", 3, true }, .{ .vsz, "VSZ", 6, true }, .{ .rss, "RSS", 5, true }, .{ .wchan, "WCHAN", 6, false }, .{ .stat, "STAT", 4, false }, .{ .tname, "TTY", 8, false }, .{ .bsdtime, "TIME", 6, true }, .{ .args, "COMMAND", 27, false } }),
        .jobs => layout(&.{ .{ .pid, "PID", 0, true }, .{ .pgid, "PGID", 0, true }, .{ .sid, "SID", 0, true }, .{ .tname, "TTY", 8, false }, .{ .time, "TIME", 8, true }, .{ .ucmd, "CMD", 15, false } }),
        .bsd_jobs => layout(&.{ .{ .ppid, "PPID", 0, true }, .{ .pid, "PID", 0, true }, .{ .pgid, "PGID", 0, true }, .{ .sid, "SID", 0, true }, .{ .tname, "TTY", 8, false }, .{ .tpgid, "TPGID", 0, true }, .{ .stat, "STAT", 4, false }, .{ .uid, "UID", 5, true }, .{ .bsdtime, "TIME", 6, true }, .{ .args, "COMMAND", 27, false } }),
        .user => layout(&.{ .{ .user, "USER", 8, false }, .{ .pid, "PID", 0, true }, .{ .pcpu, "%CPU", 4, true }, .{ .pmem, "%MEM", 4, true }, .{ .vsz, "VSZ", 6, true }, .{ .rss, "RSS", 5, true }, .{ .tname, "TTY", 8, false }, .{ .stat, "STAT", 4, false }, .{ .bsdstart, "START", 6, false }, .{ .bsdtime, "TIME", 5, true }, .{ .args, "COMMAND", 27, false } }),
        .signal => bad("signal format is not supported", .{}),
        .virtual => layout(&.{ .{ .pid, "PID", 0, true }, .{ .tname, "TTY", 8, false }, .{ .stat, "STAT", 4, false }, .{ .bsdtime, "TIME", 6, true }, .{ .majflt, "MAJFL", 6, true }, .{ .trs, "TRS", 5, true }, .{ .drs, "DRS", 5, true }, .{ .rss, "RSS", 5, true }, .{ .pmem, "%MEM", 4, true }, .{ .args, "COMMAND", 27, false } }),
    }
}
