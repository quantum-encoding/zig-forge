//! zsudo on Linux: the order of the checks. Any doubt ends in `refuse`.

const std = @import("std");
const os = @import("os.zig");
const files = @import("files.zig");
const rules = @import("rules.zig");
const accounts = @import("accounts.zig");
const hash = @import("hash.zig");
const limit = @import("limit.zig");
const attempts = @import("attempts.zig");
const secret = @import("secret.zig");
const terminal = @import("terminal.zig");
const session = @import("session.zig");
const log = @import("log.zig");
const decide = @import("decide.zig");
const text = @import("text.zig");
const SIG = os.SIG;

var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

fn say(parts: []const []const u8) void {
    var b: [1024]u8 = undefined;
    var n: usize = 0;
    for (parts) |p| {
        const k = @min(p.len, b.len - n);
        @memcpy(b[n..][0..k], p[0..k]);
        n += k;
    }
    _ = os.write(2, b[0..n]) catch {};
}

/// Every way out but one goes through here; the other is an exec, after the same wiping.
fn clean() void {
    terminal.restore(true);
    secret.wipe();
}

pub fn leave(status: u8) noreturn {
    clean();
    os.exit(status);
}

fn fail(why: []const u8) noreturn {
    say(&.{ "zsudo: ", why, "\n" });
    leave(1);
}

/// End as the signal would have ended us.
fn die(sig: u32) noreturn {
    clean();
    os.takeSignal(std.os.linux.getpid(), sig);
    os.exit(@truncate(128 + sig));
}

// ── Before anything else ────────────────────────────────────────────────────

/// Take nothing from the caller but its arguments, its folder and its terminal.
fn settle() os.Failed!void {
    // Descriptors 0 to 2 are open, so that no file this program opens becomes one of them.
    while (true) {
        const fd = try os.openAt(os.cwd, "/dev/null", os.O.RDWR | os.O.NOCTTY, 0);
        if (fd < 3) {
            _ = try os.call(.fcntl, .{ fd, 2, 0 });
            continue;
        }
        break;
    }
    _ = try os.call(.close_range, .{ 3, std.math.maxInt(u32), 0 });
    try os.blockSignals();
    try os.defaultSignals();
    const off = [4]u64{ 0, 0, 0, 0 };
    for (0..3) |t| _ = try os.call(.setitimer, .{ t, &off, 0 });
    _ = try os.call(.umask, .{0o022});
}

const Limit = extern struct { soft: u64, hard: u64 };
const CORE = 4;
const NOFILE = 7;

/// The highest limit on open files that the kernel lets anybody have.
fn mostFiles() ?u64 {
    const fd = os.openAt(os.cwd, "/proc/sys/fs/nr_open", os.O.RDONLY, 0) catch return null;
    defer os.close(fd);
    var b: [32]u8 = undefined;
    const n = os.read(fd, &b) catch return null;
    return std.fmt.parseInt(u64, std.mem.trim(u8, b[0..n], " \n"), 10) catch null;
}

/// Limits as the system's first process has them, but no core dumps: a caller's could make a
/// command stop half-way.
fn setLimits() os.Failed!void {
    for (0..16) |i| {
        var l: Limit = undefined;
        _ = try os.call(.prlimit64, .{ 1, i, 0, &l });
        if (i == CORE) l.soft = 0;
        if (i == NOFILE) {
            // The first process keeps a limit that the administrator has made impossible since.
            l.hard = @min(l.hard, mostFiles() orelse l.hard);
            l.soft = @min(l.hard, 1024);
        }
        _ = try os.call(.prlimit64, .{ 0, i, &l, 0 });
    }
}

/// How the system treats this process and the command, as in one that nobody has touched: a
/// caller could make a command slow, or the first to be killed when memory is short.
fn setPlace() os.Failed!void {
    _ = try os.call(.setpriority, .{ 0, 0, 0 });
    const plain: i32 = 0;
    _ = try os.call(.sched_setscheduler, .{ 0, 0, &plain });
    const every: [1024]u8 = @splat(0xff);
    _ = try os.call(.sched_setaffinity, .{ 0, every.len, &every });
    _ = try os.call(.ioprio_set, .{ 1, 0, 0 });
    _ = try os.call(.personality, .{0});
    // PR_SET_TIMERSLACK, to the default; PR_SET_THP_DISABLE, off; MPOL_DEFAULT. The last two
    // are not in every kernel.
    _ = try os.call(.prctl, .{ 29, 0, 0, 0, 0 });
    if (os.call(.prctl, .{ 41, 0, 0, 0, 0 })) |_| {} else |e| if (os.last != .INVAL) return e;
    if (os.call(.set_mempolicy, .{ 0, 0, 0 })) |_| {} else |e| if (os.last != .NOSYS) return e;
    // PR_SET_TSC, readable; PR_MCE_KILL, the default; PR_SET_MEMORY_MERGE, off. A program that
    // may not read the clock's counter dies at its start. Not every processor and kernel has these.
    for ([_][2]usize{ .{ 26, 1 }, .{ 33, 0 }, .{ 67, 0 } }) |a|
        if (os.call(.prctl, .{ a[0], a[1], 0, 0, 0 })) |_| {} else |e| if (os.last != .INVAL) return e;
    // No wish for a slower or faster processor. Not every kernel has these.
    const Sched = extern struct { size: u32 = 56, policy: u32 = 0, flags: u64 = 0x20 | 0x40, nice: i32 = 0, priority: u32 = 0, runtime: u64 = 0, deadline: u64 = 0, period: u64 = 0, util_min: u32 = std.math.maxInt(u32), util_max: u32 = std.math.maxInt(u32) };
    if (os.call(.sched_setattr, .{ 0, &Sched{}, 0 })) |_| {} else |e| switch (os.last) {
        .OPNOTSUPP, .INVAL, .@"2BIG", .NOSYS => {},
        else => return e,
    }
    const fd = try os.openAt(os.cwd, "/proc/self/oom_score_adj", os.O.WRONLY, 0);
    defer os.close(fd);
    _ = try os.write(fd, "0");
}

const PR_SET_DUMPABLE = 4;
const PR_GET_DUMPABLE = 3;
const PR_GET_SECUREBITS = 27;

/// Root's ids, all of them: then the caller can neither signal nor trace this process.
fn becomeRoot() os.Failed!void {
    if (try os.call(.prctl, .{ PR_GET_SECUREBITS, 0, 0, 0, 0 }) != 0) return error.Failed;
    _ = try os.call(.setgroups, .{ 0, 0 });
    _ = try os.call(.setresgid, .{ 0, 0, 0 });
    _ = try os.call(.setresuid, .{ 0, 0, 0 });
    const u = try os.uids();
    const g = try os.gids();
    if (u.real | u.effective | u.saved | g.real | g.effective | g.saved != 0) return error.Failed;
    _ = try os.call(.prctl, .{ PR_SET_DUMPABLE, 0, 0, 0, 0 });
    if (try os.call(.prctl, .{ PR_GET_DUMPABLE, 0, 0, 0, 0 }) != 0) return error.Failed;
}

// ── The log's words ─────────────────────────────────────────────────────────

const Context = struct {
    gpa: std.mem.Allocator,
    who: []const u8,
    request: decide.Request,
    tty: ?os.fd_t,
    folder: []const u8,
    /// The attempt this is about has been counted.
    counted: bool = false,

    fn entry(c: Context, max: usize, what: []const u8, path: ?[]const u8) log.Text {
        var t: log.Text = .{ .gpa = c.gpa, .max = max };
        log.escape(&t, c.who);
        t.add(" ");
        log.escape(&t, what);
        t.add("; as=");
        log.quote(&t, c.request.target);
        t.add(" tty=");
        if (c.tty) |fd| {
            if (os.ttyDevice(fd)) |d| {
                const major = d >> 8 & 0xfff;
                const minor = (d & 0xff) | (d >> 12 & 0xfff00);
                if (major >= 136 and major < 144) {
                    t.add("pts/");
                    t.number(@as(u64, major - 136) << 20 | minor);
                } else {
                    t.number(major);
                    t.add(":");
                    t.number(minor);
                }
            } else |_| t.add("unknown");
        } else t.add("none");
        t.add(" dir=");
        // A folder's name can be made long at no cost; the end says most.
        const most = 512;
        if (c.folder.len > most) t.add("(cut short)...");
        log.quote(&t, c.folder[c.folder.len -| most..]);
        t.add(" command=");
        for (c.request.command, 0..) |a, i| {
            if (i > 0) t.add(" ");
            log.quote(&t, if (i == 0) path orelse a else a);
        }
        return t;
    }

    /// The account whose record tells how much was left out. All ids without one share one.
    fn key(c: Context) u32 {
        return if (decide.caller_name != null) c.request.uid else std.math.maxInt(u32);
    }
};

var context: ?Context = null;

/// Refusals are cut to this; what is run is never cut.
const short = 1500;

fn enter(gpa: std.mem.Allocator, kind: log.Kind, body: []const u8, earlier: u32) os.Failed!void {
    var t: log.Text = .{ .gpa = gpa };
    t.add(body);
    if (earlier > 0) {
        t.add("; not logged before this: ");
        t.number(earlier);
        t.add(" of this account's attempts and refusals");
    }
    os.last = .NOMEM;
    if (t.full) return error.Failed;
    try log.record(gpa, kind, t.list.items);
    if (!log.copy(if (kind == .ran) .notice else .warning, t.list.items) and kind == .ran)
        log.record(gpa, .note, "the system's log did not take a copy of the entry before this one of the same number") catch {};
}

const Refusal = struct { c: Context, why: []const u8 };

fn writeRefusal(r: Refusal, say_: limit.Say, earlier: u32) os.Failed!void {
    var b: [600]u8 = undefined;
    var t = switch (say_) {
        .nothing => return,
        .whole => r.c.entry(short, std.fmt.bufPrint(&b, "was refused ({s})", .{r.why}) catch "was refused", null),
        .number => |n| t: {
            var t: log.Text = .{ .gpa = r.c.gpa };
            log.escape(&t, r.c.who);
            t.add(std.fmt.bufPrint(&b, " has been refused {d} times within an hour", .{n}) catch unreachable); // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
            break :t t;
        },
    };
    if (t.full) {
        t.full = false;
        t.max += 20;
        t.add(" (cut short)");
    }
    return enter(r.c.gpa, .refused, t.list.items, if (say_ == .whole) earlier else 0);
}

const Run = struct { c: Context, body: []const u8 };

fn writeRun(r: Run, _: limit.Say, earlier: u32) os.Failed!void {
    return enter(r.c.gpa, .ran, r.body, earlier);
}

/// What the entries that can follow a command's own take together at most: each is short, and there
/// are no more than four.
const after = 700;

/// About a command that has been logged as run.
fn note(what: []const u8) void {
    const c = context orelse return;
    var t: log.Text = .{ .gpa = c.gpa };
    log.escape(&t, c.who);
    t.add(": ");
    t.add(what);
    t.add(", see the entry of this number");
    if (!t.full) enter(c.gpa, .note, t.list.items, 0) catch {};
}

/// Every command that has a terminal gets such an entry. One without it is still running, or its
/// zsudo was killed.
fn ended(what: []const u8, value: u32) void {
    const c = context orelse return;
    var t: log.Text = .{ .gpa = c.gpa };
    log.escape(&t, c.who);
    t.add("'s command of this number has ended; ");
    t.add(what);
    t.add("=");
    t.number(value);
    if (!t.full) log.record(c.gpa, .note, t.list.items) catch {};
}

/// The refusal goes to the log at once: the caller may end this process at any point.
fn logRefusal(why: []const u8) void {
    terminal.restore(true);
    logRefusalAs(why, false);
}

/// `grave`: also when many before it are only counted.
fn logRefusalAs(why: []const u8, grave: bool) void {
    secret.wipe();
    var c = context orelse return;
    context = null;
    if (decide.caller_name) |n| c.who = n;
    attempts.tell(c.key(), if (grave) .{ .grave = short + after } else .refused, c.counted, Refusal{ .c = c, .why = why }, writeRefusal) catch {};
}

fn refuse(why: []const u8) noreturn {
    logRefusal(why);
    fail(why);
}

// ── The password ────────────────────────────────────────────────────────────

fn tooSoon(ns: u64) noreturn {
    var b: [100]u8 = undefined;
    refuse(std.fmt.bufPrint(&b, "too many attempts: wait {d} seconds", .{(ns + std.time.ns_per_s - 1) / std.time.ns_per_s}) catch unreachable); // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
}

fn strangerText(gpa: std.mem.Allocator, uid: u32) []const u8 {
    return std.mem.concat(gpa, u8, &.{ decide.nameOf(gpa, uid), " has a program on this terminal, which could read your password; open a new terminal and use zsudo there" }) catch
        "another user has a program on this terminal, which could read your password; open a new terminal and use zsudo there";
}

fn authenticate(uid: u32, name: []const u8, tty: os.fd_t, signals: os.fd_t, turn: *terminal.Turn, warns: bool) void {
    const first = attempts.step(uid, .look) catch refuse("the count of attempts cannot be read");
    if (first > 0) tooSoon(first);
    const gpa = arena_state.allocator();
    const told = "zsudo: ANOTHER PROGRAM BROKE OFF A PASSWORD PROMPT OF YOURS. If you typed any of your password then, change it. This is shown until ";
    switch (attempts.broken(uid) catch refuse("the count of attempts cannot be read")) {
        .none => {},
        .some => say(&.{ told, "you have given the right password in a new terminal.\n" }),
        .more => say(&.{ told, "the system is restarted, since it was in many terminals.\n" }),
    }
    switch (terminal.strangerOn(tty, uid) catch refuse("the programs on this terminal cannot be looked at")) {
        .nobody => {},
        .stranger => |other| {
            if (!warns) refuse(strangerText(gpa, other));
            say(&.{ "zsudo: warning: ", decide.nameOf(gpa, other), " has a program on this terminal, which could read your password\n" });
        },
        // To refuse would let any user keep all others from using this.
        .not_all_seen => say(&.{"zsudo: warning: other users have too many programs or open files to see in time whether one is on this terminal; if anybody else has used it, use a new one\n"}),
    }
    var p: [128]u8 = undefined;
    const prompt = std.fmt.bufPrint(&p, "zsudo: password for {s}: ", .{if (rules.isName(name)) name else "your account"}) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
    switch (terminal.ask(tty, signals, turn, .{ .caller = uid, .strangers_ok = warns }, prompt) catch refuse("no password can be asked for on this terminal")) {
        .given => {},
        .nothing => refuse("no password was given"),
        .too_long => refuse("the password is too long"),
        .late => refuse("no password was given in time"),
        .stranger => |other| refuse(strangerText(gpa, other)),
        .exposed => {
            attempts.breakOff(uid) catch {};
            const why = "another program got hold of this terminal while you typed; if you typed any of your password, it may have been read: change it, and not on this terminal";
            logRefusalAs(why, true);
            say(&.{ "zsudo: ", why, "\n" });
            terminal.swallow(tty);
            leave(1);
        },
        .shared => refuse("another program reads from this terminal, so no password is asked for; run zsudo by itself"),
        .signal => |s| die(s),
    }
    const wait = attempts.step(uid, .count) catch refuse("the count of attempts cannot be written");
    if (wait > 0) tooSoon(wait);
    context.?.counted = true;
    const right = hash.verify(std.heap.page_allocator, secret.hash(), secret.password()) catch |e|
        refuse(if (e == error.OutOfMemory) "there is not enough memory to check the password" else "the password cannot be checked");
    secret.wipe();
    secret.scrubStack();
    if (!right) {
        logRefusal("wrong password");
        os.sleep(limit.delay);
        fail("wrong password");
    }
    _ = attempts.step(uid, .clear) catch refuse("the count of attempts cannot be written");
    turn.give();
}

// ── The command's surroundings ──────────────────────────────────────────────

/// What the command may know of the caller's environment: how to show text, and nothing that
/// can name a file.
const kept = [_][]const u8{ "TERM", "COLORTERM", "LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES", "LC_COLLATE", "LC_TIME", "LC_NUMERIC", "LC_MONETARY" };

fn harmless(value: []const u8) bool {
    if (value.len == 0 or value.len > 64) return false;
    for (value) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '@', '+' => {},
        else => return false,
    };
    return true;
}

fn environment(gpa: std.mem.Allocator, d: decide.Decision, uid: u32, old: []const ?[*:0]const u8) error{OutOfMemory}![:null]const ?[*:0]const u8 {
    var list: std.ArrayListUnmanaged(?[*:0]const u8) = .empty;
    const u = d.target;
    var id: [10]u8 = undefined;
    for ([_][2][]const u8{
        .{ "PATH", decide.path_variable },
        .{ "HOME", if (u.home.len > 0) u.home else "/" },
        .{ "SHELL", if (u.shell.len > 0) u.shell else "/bin/sh" },
        .{ "USER", u.name },
        .{ "LOGNAME", u.name },
        .{ "ZSUDO_USER", d.caller.name },
        .{ "ZSUDO_UID", std.fmt.bufPrint(&id, "{d}", .{uid}) catch unreachable }, // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
    }) |v| try list.append(gpa, try std.mem.concatWithSentinel(gpa, u8, &.{ v[0], "=", v[1] }, 0));
    for (kept) |k| for (old) |e| {
        const s = std.mem.span(e orelse break);
        if (s.len <= k.len or s[k.len] != '=' or !std.mem.startsWith(u8, s, k)) continue;
        if (harmless(s[k.len + 1 ..])) try list.append(gpa, try gpa.dupeSentinel(u8, s, 0));
        // Only the first of a name counts, as for getenv.
        break;
    };
    return list.toOwnedSliceSentinel(gpa, null);
}

// ── ──────────────────────────────────────────────────────────────────────────

const Options = struct { target: []const u8 = "root", command: []const []const u8 = &.{}, check: ?[]const u8 = null };

fn parse(args: []const []const u8) Options {
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len == 0 or a[0] != '-') break;
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        }
        const is = struct {
            fn f(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.f;
        if (is(a, "--help") or is(a, "-h")) {
            _ = os.write(1, text.help) catch leave(1);
            leave(0);
        }
        if (is(a, "--version")) {
            _ = os.write(1, text.version) catch leave(1);
            leave(0);
        }
        if (is(a, "-u") or is(a, "--check")) {
            i += 1;
            if (i == args.len) fail("the option needs a value; see zsudo --help");
            if (a[1] == 'u') o.target = args[i] else o.check = args[i];
            continue;
        }
        fail("unknown option; see zsudo --help");
    }
    o.command = args[i..];
    return o;
}

/// Read a config as the caller, without any privilege.
fn check(gpa: std.mem.Allocator, path: []const u8, uid: u32, gid: u32) noreturn {
    _ = os.call(.setresgid, .{ gid, gid, gid }) catch fail("cannot put aside its privileges");
    _ = os.call(.setresuid, .{ uid, uid, uid }) catch fail("cannot put aside its privileges");
    const u = os.uids() catch fail("cannot put aside its privileges");
    if (u.real != uid or u.effective != uid or u.saved != uid) fail("cannot put aside its privileges");
    const z = gpa.dupeSentinel(u8, path, 0) catch fail("out of memory");
    const buf = gpa.alloc(u8, rules.max_file + 1) catch fail("out of memory");
    const fd = os.openAt(os.cwd, z, os.O.RDONLY | os.O.NOCTTY, 0) catch fail("cannot open the file to check");
    const t = files.readAll(fd, buf) catch fail("cannot read the file to check, or it is too long");
    if (t.len > rules.max_file) fail("the file to check is too long");
    const passwd = files.readRoots("/etc/passwd", gpa.alloc(u8, 8 << 20) catch fail("out of memory")) catch "";
    const group = files.readRoots("/etc/group", gpa.alloc(u8, 8 << 20) catch fail("out of memory")) catch "";
    var p: rules.Parser = .{ .text = t };
    var n: usize = 0;
    var powerful = false;
    var b: [20]u8 = undefined;
    while (p.next()) |r| {
        n += 1;
        const line = std.fmt.bufPrint(&b, "{d}", .{r.line}) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
        switch (r.who) {
            .user => |x| if (accounts.byName(passwd, x)) |_| {} else |_| say(&.{ "zsudo: line ", line, ": there is not exactly one user called '", x, "'\n" }),
            .group => |x| if (!accounts.groupExists(group, x)) say(&.{ "zsudo: line ", line, ": there is no group called '", x, "'\n" }),
        }
        if (accounts.byName(passwd, r.target)) |_| {} else |_| say(&.{ "zsudo: line ", line, ": there is not exactly one user called '", r.target, "'\n" });
        if (r.what == .command and rules.isPowerful(r.what.command.path)) {
            powerful = true;
            say(&.{ "zsudo: line ", line, ": ", r.what.command.path, " can start other programs or write files; unless the arguments prevent that, this is as good as 'run any'\n" });
        }
        if (r.what == .command) if (files.program(r.what.command.path)) |_| {} else |_| say(&.{ "zsudo: line ", line, ": ", r.what.command.path, " is not a program that only root can change\n" });
    }
    if (p.problem) |x| {
        say(&.{ "zsudo: line ", std.fmt.bufPrint(&b, "{d}", .{x.line}) catch unreachable, ": ", x.text, "\n" }); // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
        leave(1);
    }
    if (p.shared_terminal_warns) say(&.{"zsudo: passwords are asked for also where another user could read them (shared-terminal warn)\n"});
    if (powerful) say(&.{"zsudo: other programs can do the same; only the best known are pointed out\n"});
    if (uid == 0) if (log.sizeOfAll()) |size| if (size >= log.worth_saying)
        say(&.{ "zsudo: the logs in ", log.folder, " take ", std.fmt.bufPrint(&b, "{d}", .{size >> 20}) catch unreachable, " MB; zsudo deletes none of them\n" }); // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
    say(&.{ "zsudo: the file is in order; rules: ", std.fmt.bufPrint(&b, "{d}", .{n}) catch unreachable, "\n" }); // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
    leave(0);
}

/// What was allowed, for asking once more.
var allowed: struct { r: decide.Request, print: [32]u8 } = undefined;

fn stillAllowed() bool {
    defer secret.wipe();
    const d = decide.decide(arena_state.allocator(), allowed.r) catch return false;
    return std.mem.eql(u8, &d.print, &allowed.print);
}

pub fn main(init: std.process.Init.Minimal) noreturn {
    settle() catch {
        say(&.{"zsudo: cannot make a clean start; Linux 5.9 or later is needed\n"});
        os.exit(1);
    };
    const gpa = arena_state.allocator();
    const v = init.args.vector;
    const args = gpa.alloc([]const u8, v.len) catch fail("out of memory");
    for (v, args) |a, *s| s.* = std.mem.span(a);
    const o = parse(if (args.len > 0) args[1..] else args);

    const ids = os.uids() catch fail("cannot tell who is calling");
    const gid = (os.gids() catch fail("cannot tell who is calling")).real;
    if (o.check) |path| {
        if (o.command.len > 0) fail("--check takes one file and no command");
        check(gpa, path, ids.real, gid);
    }
    if (o.command.len == 0) fail("no command was given; see zsudo --help");
    if (ids.effective != 0) fail("it must be owned by root and set-user-ID, on a file system and in a process that allow that");
    becomeRoot() catch fail("cannot take on root's ids safely");
    setLimits() catch fail("cannot set the process limits");
    setPlace() catch fail("cannot set the process's priority and place");
    secret.lock();

    const r: decide.Request = .{ .uid = ids.real, .target = o.target, .command = o.command };
    const tty: ?os.fd_t = os.openAt(os.cwd, "/dev/tty", os.O.RDWR | os.O.NOCTTY | os.O.NONBLOCK, 0) catch null;
    const signals = os.signalFd() catch fail("cannot receive signals");
    const folder_buf = gpa.alloc(u8, files.max_path) catch fail("out of memory");
    const folder = folder_buf[0 .. (os.call(.getcwd, .{ folder_buf.ptr, folder_buf.len }) catch fail("the current folder cannot be named")) - 1];
    var who_buf: [16]u8 = undefined;
    context = .{ .gpa = gpa, .who = std.fmt.bufPrint(&who_buf, "uid {d}", .{r.uid}) catch unreachable, .request = r, .tty = tty, .folder = folder }; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value

    const d = decide.decide(gpa, r) catch refuse(decide.reason);
    context.?.who = d.caller.name;
    const body = context.?.entry(log.max_entry, "runs", d.path);
    if (body.full) refuse("the command is too long to log (64 KB at most), so it was not run; use fewer files, or put it in a script");
    var turn: terminal.Turn = undefined;
    if (tty) |t| turn = terminal.Turn.init(attempts.turnFile(r.uid) catch refuse("the count of attempts cannot be read"), t) catch refuse("the terminal cannot be used");
    if (r.uid != 0) {
        const t = tty orelse refuse("there is no terminal to ask for a password on");
        authenticate(r.uid, d.caller.name, t, signals, &turn, d.warns);
        const again = decide.decide(gpa, r) catch refuse(decide.reason);
        secret.wipe();
        if (!std.mem.eql(u8, &again.print, &d.print)) refuse("the rules, the accounts or the program changed in the meantime");
    }

    const env = environment(gpa, d, r.uid, init.environ.block.slice) catch refuse("out of memory");
    const argv = gpa.allocSentinel(?[*:0]const u8, r.command.len, null) catch refuse("out of memory");
    for (r.command, argv, 0..) |a, *z, i| z.* = gpa.dupeSentinel(u8, if (i == 0) d.path else a, 0) catch refuse("out of memory");
    (if (r.uid == 0)
        enter(gpa, .ran, body.list.items, 0)
    else
        attempts.tell(r.uid, .{ .ran = body.list.items.len + after }, true, Run{ .c = context.?, .body = body.list.items }, writeRun)) catch |e| {
        if (e == error.Full) refuse("the commands of your account have filled their share of the log for this hour; try again later");
        // No use in trying to log that.
        context = null;
        refuse(log.file ++ " does not take the entry, and nothing is run without one");
    };
    secret.scrubStack();

    allowed = .{ .r = r, .print = d.print };
    const job: session.Job = .{
        .path = argv[0].?,
        .argv = argv.ptr,
        .envp = env.ptr,
        .uid = d.target.uid,
        .gid = d.target.gid,
        .groups = d.groups,
        .tty = tty,
        .signals = signals,
        .turn = if (tty != null) &turn else null,
        .still_allowed = if (r.uid != 0) &stillAllowed else null,
        .note = &note,
    };
    const end: session.End = if (tty == null) session.replace(&job) else session.run(&job) catch {
        note("could not be given a terminal");
        fail("cannot give the command a terminal of its own");
    };
    if (tty != null) switch (end) {
        .exit => |s| ended("status", s),
        .signal => |s| ended("signal", s),
        .not_started => {},
    };
    switch (end) {
        .exit => |s| leave(s),
        .signal => |s| die(s),
        .not_started => |e| {
            note("could not be started");
            if (e == .TIMEDOUT) fail("too much time passed since this was allowed; try again");
            if (e == .STALE) fail("the rules, the accounts or the program changed in the meantime");
            say(&.{ "zsudo: cannot run the command: ", @tagName(e), "\n" });
            leave(if (e == .NOENT) 127 else 126);
        },
    }
}
