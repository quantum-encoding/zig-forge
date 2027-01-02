//! The account files on disk: locks, and replacing several of them so that a crash at any
//! moment leaves the old accounts or the new ones, or is put right by the next change.
//!
//! The locks are those of shadow-utils: fcntl on `.pwd.lock`, as
//! lckpwdf(3) takes it, and `passwd.lock` and so on, which hold the number of the process.
//!
//! To change files, `commit` writes `passwd+` and so on beside them and flushes these to the
//! disk, then writes down in a journal which is to replace what, then gives them their names.
//! The next program that takes the locks looks at the journal and finishes or forgets it.

const std = @import("std");
const core = @import("core");
const accounts = @import("accounts");
const sys = core.sys;
const linux = std.os.linux;
const Journal = accounts.Journal;
pub const staged = @import("staged.zig");

/// In the order in which shadow-utils locks them.
pub const Which = enum { passwd, group, gshadow, shadow };
pub const names = [_][]const u8{ "passwd", "group", "gshadow", "shadow" };
const journal_name = ".accounts.journal";
const max_file = 256 << 20;

pub const Store = struct {
    etc: sys.fd_t,
    /// "" or the directory of --prefix.
    prefix: []const u8,
    tables: [4]?accounts.Table = @splat(null),
    /// What was read, to see whether it changed.
    old: [4][]const u8 = @splat(""),
    defs: []const u8 = "",
    defaults: []const u8 = "",

    pub fn table(s: *Store, w: Which) *accounts.Table {
        return &s.tables[@intFromEnum(w)].?;
    }
    /// Group passwords and administrators are optional.
    pub fn has(s: *const Store, w: Which) bool {
        return s.tables[@intFromEnum(w)] != null;
    }

    pub fn path(s: *const Store, p: []const u8) []const u8 {
        return if (s.prefix.len == 0) p else std.mem.concat(core.arena, u8, &.{ s.prefix, p }) catch core.oom();
    }
};

/// Exit status when the files cannot be locked, read or written: 1, but 10 for groupadd.
pub var failure: u8 = 1;

/// Lock and read everything. `prefix` goes before /etc.
pub fn open(prefix: []const u8) Store {
    var s: Store = .{ .etc = undefined, .prefix = prefix };
    const dir = s.path("/etc");
    s.etc = sys.open(dir, .{ .directory = true }) catch |e| core.dieErr(failure, e, "cannot open {f}", .{core.qa(dir)});
    etc = s.etc;
    core.at_exit = &atExit;
    inline for (.{ "HUP", "INT", "TERM", "QUIT" }) |n| {
        const x = comptime core.proc.sig(n);
        if (!sys.isIgnored(x)) sys.onSignal(x, .{ .call = onSignal }) catch {};
    }
    lockAll();
    recover();
    const counts = [_]usize{ accounts.passwd.count, accounts.group.count, accounts.gshadow.count, accounts.shadow.count };
    for (names, 0..) |n, i| {
        const text = read(n) catch |e| {
            if (e == error.ENOENT and i == @intFromEnum(Which.gshadow)) continue;
            core.dieErr(failure, e, "cannot read {f}", .{core.qa(s.path(core.join("/etc", n)))});
        };
        s.old[i] = text;
        s.tables[i] = accounts.Table.parse(core.arena, text, counts[i]) catch core.oom();
    }
    if (read(staged.note_name)) |text| staged.recover(&s, text, s.table(.passwd)) else |e| {
        if (e != error.ENOENT) core.dieErr(failure, e, "cannot read /etc/{s}", .{staged.note_name});
    }
    s.defs = read("login.defs") catch |e| if (e == error.ENOENT) "" else core.dieErr(failure, e, "cannot read /etc/login.defs", .{});
    s.defaults = core.input.readFile(s.path("/etc/default/useradd")) catch "";
    return s;
}

/// A regular file in etc, never through a link.
fn read(name: []const u8) sys.Error![]const u8 {
    const fd = try sys.openAt(etc, name, .{ .nofollow = true, .nonblock = true });
    defer sys.close(fd);
    const st = try sys.fstat(fd);
    if (!st.isReg()) return error.EINVAL;
    if (st.size > max_file) return error.EFBIG;
    return core.input.readAll(fd);
}

// ── Locks ───────────────────────────────────────────────────────────────────

var etc: sys.fd_t = -1;
var locked: [names.len]bool = @splat(false);

fn atExit() void {
    // With a journal there the account comes with the next change, and then so does the home.
    if (etc >= 0) if (sys.statAt(etc, journal_name, .nofollow)) |_| {} else |e| if (e == error.ENOENT) staged.abandon();
    unlock();
}

fn unlock() void {
    for (&locked, names) |*l, n| if (l.*) {
        l.* = false;
        var b: [32]u8 = undefined;
        sys.unlinkAt(etc, std.fmt.bufPrint(&b, "{s}.lock", .{n}) catch continue) catch {};
    };
}

fn onSignal(n: c_int) callconv(.c) void {
    unlock();
    const s: u8 = @intCast(n);
    sys.onSignal(s, .default) catch {};
    sys.maskSignal(s, false);
    sys.kill(sys.getpid(), s) catch {};
    sys.exit(128 +| s);
}

/// While the files are being replaced a signal has to wait.
fn holdSignals(on: bool) void {
    inline for (.{ "HUP", "INT", "TERM", "QUIT" }) |n| sys.maskSignal(comptime core.proc.sig(n), on);
}

const Flock = extern struct { type: i16, whence: i16, start: i64, len: i64, pid: i32 };

fn lockAll() void {
    // Fifteen seconds, as lckpwdf waits.
    const fd = sys.openAt(etc, ".pwd.lock", .{ .mode = .w, .create = true, .nofollow = true, .perm = 0o600 }) catch |e|
        core.dieErr(failure, e, "cannot lock the account files", .{});
    var tries: usize = 150;
    if (sys.is_linux) while (true) : (tries -= 1) {
        const l: Flock = .{ .type = 1, .whence = 0, .start = 0, .len = 0, .pid = 0 };
        const r = linux.syscall3(.fcntl, @intCast(fd), 6, @intFromPtr(&l));
        switch (std.os.linux.errno(r)) {
            .SUCCESS => break,
            .ACCES, .AGAIN => {},
            // A file system without such locks; those below remain.
            else => break,
        }
        if (tries == 0) core.die(failure, "the account files are locked by another program; try again later", .{});
        pause();
    };
    for (names, &locked) |n, *l| {
        while (true) : (tries -|= 1) {
            if (lockOne(n) catch |e| core.dieErr(failure, e, "cannot lock /etc/{s}", .{n})) break;
            if (tries == 0) core.die(failure, "cannot lock /etc/{s}; try again later.", .{n});
            pause();
        }
        l.* = true;
    }
}

fn pause() void {
    var t: sys.Time = .{ .nsec = 100000000 };
    _ = sys.sleep(&t);
}

/// Make "NAME.lock" with our number in it, all at once. False while another has it.
fn lockOne(name: []const u8) sys.Error!bool {
    const pid = std.fmt.allocPrint(core.arena, "{d}", .{sys.getpid()}) catch core.oom();
    const mine = std.mem.concat(core.arena, u8, &.{ name, ".", pid }) catch core.oom();
    const lock = std.mem.concat(core.arena, u8, &.{ name, ".lock" }) catch core.oom();
    sys.unlinkAt(etc, mine) catch |e| if (e != error.ENOENT) return e;
    const fd = try sys.openAt(etc, mine, .{ .mode = .w, .create = true, .excl = true, .nofollow = true, .perm = 0o600 });
    defer sys.unlinkAt(etc, mine) catch {};
    sys.writeAll(fd, pid) catch |e| {
        sys.close(fd);
        return e;
    };
    try sys.closeChecked(fd);
    if (sys.linkAt(etc, mine, etc, lock, .nofollow)) return true else |e| if (e != error.EEXIST) return e;
    // Left behind by a program that is gone?
    const owner = holder(lock) orelse return false;
    if (sys.kill(owner, 0)) return false else |e| if (e != error.ESRCH) return false;
    // Take it away under a name of our own and look again: it could be a new one by now.
    const stale = std.mem.concat(core.arena, u8, &.{ mine, ".old" }) catch core.oom();
    sys.renameAt(etc, lock, etc, stale, .replace) catch |e| return if (e == error.ENOENT) false else e;
    const again = holder(stale);
    if (again == null or again.? != owner) {
        sys.linkAt(etc, stale, etc, lock, .nofollow) catch {};
        sys.unlinkAt(etc, stale) catch {};
        return false;
    }
    try sys.unlinkAt(etc, stale);
    sys.linkAt(etc, mine, etc, lock, .nofollow) catch |e| return if (e == error.EEXIST) false else e;
    return true;
}

fn holder(lock: []const u8) ?sys.pid_t {
    var b: [32]u8 = undefined;
    const fd = sys.openAt(etc, lock, .{ .nofollow = true, .nonblock = true }) catch return null;
    defer sys.close(fd);
    const s = b[0 .. sys.readFull(fd, &b) catch return null];
    const v = std.fmt.parseInt(sys.pid_t, std.mem.trim(u8, s, "\x00\n "), 10) catch return null;
    return if (v > 0) v else null;
}

// ── Replacing ───────────────────────────────────────────────────────────────

fn hash(s: []const u8) Journal.Hash {
    var h: Journal.Hash = undefined;
    std.crypto.hash.sha2.Sha256.hash(s, &h, .{});
    return h;
}

fn suffixed(name: []const u8, end: []const u8) []const u8 {
    return std.mem.concat(core.arena, u8, &.{ name, end }) catch core.oom();
}

/// Write a file beside `like`, with its owner and permissions, and flush it to the disk.
fn prepare(name: []const u8, text: []const u8, like: ?[]const u8) sys.Error!void {
    sys.unlinkAt(etc, name) catch |e| if (e != error.ENOENT) return e;
    const fd = try sys.openAt(etc, name, .{ .mode = .w, .create = true, .excl = true, .nofollow = true, .perm = 0o600 });
    errdefer sys.unlinkAt(etc, name) catch {};
    {
        errdefer sys.close(fd);
        if (like) |l| {
            const st = try sys.statAt(etc, l, .nofollow);
            try sys.fchown(fd, st.uid, st.gid);
            try sys.fchmod(fd, st.mode & 0o777);
        }
        try sys.writeAll(fd, text);
        try sys.fsync(fd);
    }
    try sys.closeChecked(fd);
}

/// For tests of what a crash leaves: a program that was built for them ends, as if the
/// power had failed, after so many steps that change the disk.
var steps_left: ?usize = null;

pub fn step() void {
    const n = steps_left orelse return;
    if (n == 0) sys.exit(99);
    steps_left = n - 1;
}

pub fn countSteps() void {
    if (@import("crash").possible and steps_left == null) if (core.getenv("CRASH_AFTER")) |v| {
        steps_left = std.fmt.parseInt(usize, v, 10) catch null;
    };
}

/// Replace what changed. `order` is such that an account never appears before what belongs
/// to it: files that give rights last, or first when rights are taken away.
pub fn commit(s: *Store, order: []const Which) void {
    countSteps();
    var steps: std.ArrayListUnmanaged(Journal.Step) = .empty;
    for (order) |w| {
        const i = @intFromEnum(w);
        const t = &(s.tables[i] orelse continue);
        if (!t.changed) continue;
        const text = t.text() catch core.oom();
        if (std.mem.eql(u8, text, s.old[i])) continue;
        steps.append(core.arena, .{ .name = names[i], .old = hash(s.old[i]), .new = hash(text) }) catch core.oom();
        const n = names[i];
        const failed = "cannot write /etc/{s}";
        step();
        prepare(suffixed(n, "+"), text, n) catch |e| {
            for (steps.items) |x| sys.unlinkAt(etc, suffixed(x.name, "+")) catch {};
            core.dieErr(failure, e, failed, .{n});
        };
    }
    if (steps.items.len == 0) return;
    holdSignals(true);
    defer holdSignals(false);
    // One file alone changes in one step.
    if (steps.items.len > 1) {
        step();
        const j = Journal.write(core.arena, steps.items) catch core.oom();
        if (writeJournal(j)) |_| {} else |e| {
            for (steps.items) |x| sys.unlinkAt(etc, suffixed(x.name, "+")) catch {};
            core.dieErr(failure, e, "cannot write /etc/{s}", .{journal_name});
        }
    }
    for (steps.items) |x| {
        step();
        // The one before stays as "passwd-". That it does is a convenience, not a promise.
        const i = for (names, 0..) |n, k| {
            if (std.mem.eql(u8, n, x.name)) break k;
        } else unreachable;
        backup(x.name, s.old[i]);
        step();
        sys.renameAt(etc, suffixed(x.name, "+"), etc, x.name, .replace) catch |e|
            core.dieErr(failure, e, "cannot replace /etc/{s}; the next change of an account will try again", .{x.name});
    }
    step();
    sys.fsync(etc) catch {};
    step();
    if (steps.items.len > 1) sys.unlinkAt(etc, journal_name) catch {};
    step();
}

fn writeJournal(text: []const u8) sys.Error!void {
    // The prepared files must be found again as well.
    try sys.fsync(etc);
    try replace(journal_name, text);
}

/// Write a file of root's alone in etc, whole or not at all.
pub fn replace(name: []const u8, text: []const u8) sys.Error!void {
    const new = suffixed(name, "+");
    try prepare(new, text, null);
    step();
    try sys.renameAt(etc, new, etc, name, .replace);
    try sys.fsync(etc);
}

pub fn removeFromEtc(name: []const u8) void {
    sys.unlinkAt(etc, name) catch {};
    sys.fsync(etc) catch {};
}

fn backup(name: []const u8, text: []const u8) void {
    const tmp = suffixed(name, "-+");
    prepare(tmp, text, name) catch return;
    step();
    sys.renameAt(etc, tmp, etc, suffixed(name, "-"), .replace) catch sys.unlinkAt(etc, tmp) catch {};
}

/// What was being written when a crash came and has no name yet: nobody waits for it, so it is not looked at. Of the account
/// files one may hold passwords.
fn forgetUnnamed() void {
    for ([_][]const u8{ journal_name, staged.note_name }) |n| sys.unlinkAt(etc, suffixed(n, "+")) catch {};
    for (names) |n| sys.unlinkAt(etc, suffixed(n, "-+")) catch {};
}

/// The prepared files, for which no journal waits.
fn forgetPrepared() void {
    for (names) |n| sys.unlinkAt(etc, suffixed(n, "+")) catch {};
}

/// Finish what a crash interrupted. A file that has changed since then is left alone, and
/// then so are all.
fn recover() void {
    forgetUnnamed();
    const text = read(journal_name) catch |e| {
        if (e == error.ENOENT) return forgetPrepared();
        core.dieErr(failure, e, "cannot read /etc/{s}", .{journal_name});
    };
    finish: {
        const steps = (Journal.read(core.arena, text, &names) catch core.oom()) orelse break :finish;
        var todo: std.ArrayListUnmanaged([]const u8) = .empty;
        for (steps) |x| {
            const now = hash(read(x.name) catch break :finish);
            if (std.mem.eql(u8, &now, &x.new)) continue;
            const next = hash(read(suffixed(x.name, "+")) catch break :finish);
            if (!std.mem.eql(u8, &now, &x.old) or !std.mem.eql(u8, &next, &x.new)) break :finish;
            todo.append(core.arena, x.name) catch core.oom();
        }
        for (todo.items) |n| sys.renameAt(etc, suffixed(n, "+"), etc, n, .replace) catch |e| core.dieErr(failure, e, "cannot replace /etc/{s}", .{n});
        sys.fsync(etc) catch {};
        sys.unlinkAt(etc, journal_name) catch {};
        if (todo.items.len > 0) core.warn("finished a change of accounts that was interrupted", .{});
        return;
    }
    core.warn("a change of accounts was interrupted and cannot be finished, as the files have changed since; compare /etc/passwd, group and shadow", .{});
    sys.unlinkAt(etc, journal_name) catch {};
    forgetPrepared();
}
