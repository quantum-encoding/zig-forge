//! What is remembered of each account from one call to the next: the count of its password
//! attempts, and what the log has yet to tell of it. One small file for each, of one size, in a
//! folder that only root can read and that is empty after a boot. If it cannot be read or
//! written, there is no attempt.

const std = @import("std");
const os = @import("os.zig");
const files = @import("files.zig");
const limit = @import("limit.zig");
const procs = @import("procs.zig");

const folder = "/run/zsudo";
const patience = 2 * std.time.ns_per_s;

pub const Step = enum {
    /// Only say how long to wait.
    look,
    /// Count an attempt, unless one may not be made yet.
    count,
    /// The password was right.
    clear,
};

const Held = struct {
    fd: os.fd_t,
    r: limit.Record,
    now: u64,
    /// The file held a record, and need not be written if nothing changes.
    whole: bool,

    fn save(h: Held) os.Failed!void {
        const out = h.r.encode();
        if (try os.call(.pwrite64, .{ h.fd, &out, out.len, 0 }) != out.len) return error.Failed;
        _ = try os.call(.ftruncate, .{ h.fd, out.len });
    }
};

/// The account's record, for this process alone until it is closed.
fn hold(uid: u32) os.Failed!Held {
    const fd = try open(uid);
    errdefer os.close(fd);
    const start = try os.sinceBoot();
    while (true) {
        // LOCK_EX, not waiting. A caller can stop a process that holds it, and so keep only
        // itself waiting.
        if (os.call(.flock, .{ fd, 2 | 4 })) |_| break else |e| if (os.last != .AGAIN) return e;
        if (try os.sinceBoot() - start > patience) return error.Failed;
        os.sleep(10 * std.time.ns_per_ms);
    }
    var b: [limit.size + 1]u8 = undefined;
    const n = try os.call(.pread64, .{ fd, &b, b.len, 0 });
    const now = try os.sinceBoot();
    return .{ .fd = fd, .r = .decode(b[0..n], now), .now = now, .whole = n == limit.size };
}

/// Nanoseconds to wait before an attempt; 0: it may be made, and with `count` it was counted.
pub fn step(uid: u32, what: Step) os.Failed!u64 {
    var h = try hold(uid);
    defer os.close(h.fd);
    const wait = h.r.wait(h.now);
    switch (what) {
        .look => if (h.whole) return wait,
        .count => if (wait == 0) h.r.count(h.now) else if (h.whole) return wait,
        .clear => h.r.clear(here()),
    }
    try h.save();
    return wait;
}

fn here() limit.Session {
    const id = os.call(.getsid, .{0}) catch return .{};
    return .{ .id = @intCast(id), .start = procs.startOf(@intCast(id)) orelse 0 };
}

pub const Broken = enum { none, some, more };

/// Whether prompts of this account were broken off and it has not given the right password in
/// another session since. The caller's screen can be painted over; this cannot.
pub fn broken(uid: u32) os.Failed!Broken {
    const h = try hold(uid);
    defer os.close(h.fd);
    return if (h.r.broken == 0) .none else if (h.r.more) .more else .some;
}

pub fn breakOff(uid: u32) os.Failed!void {
    var h = try hold(uid);
    defer os.close(h.fd);
    h.r.breakOff(here());
    return h.save();
}

/// `Full`: the account's commands have filled their share of the log.
pub const TellError = os.Failed || error{Full};

/// What an entry is about, and the bytes that count towards the account's share of the log.
pub const About = union(enum) {
    /// A command: it does not run without its entry.
    ran: usize,
    /// One of these after many is only counted.
    refused,
    /// A refusal that is logged by itself for as long as the share lasts.
    grave: usize,
};

/// Log something of this account, together with how many attempts and refusals before it were
/// left out. They are forgotten only once the entry is there: this process may be ended by its
/// caller at any point. `counted`: it is about an attempt that `step` has counted.
pub fn tell(uid: u32, about: About, counted: bool, ctx: anytype, comptime write: fn (@TypeOf(ctx), limit.Say, u32) os.Failed!void) TellError!void {
    const refused = about != .ran;
    var h = try hold(uid);
    defer os.close(h.fd);
    if (about == .ran and !h.r.spend(h.now, about.ran)) return error.Full;
    var say: limit.Say = if (refused) h.r.refuse(h.now, counted) else .whole;
    if (about == .grave and say != .whole and h.r.spend(h.now, about.grave)) say = .whole;
    if (say != .nothing) {
        const own = @intFromBool(refused or counted);
        const done = write(ctx, say, h.r.untold -| own);
        if (done) |_| {
            // A number of refusals says nothing of attempts that were cut off.
            if (say == .whole) h.r.told();
        } else |e| {
            h.save() catch {};
            return e;
        }
    }
    return h.save();
}

/// A file of the account's, for holding one byte for each terminal: see terminal.Turn.
pub fn turnFile(uid: u32) os.Failed!os.fd_t {
    return open(uid);
}

fn open(uid: u32) os.Failed!os.fd_t {
    var real: files.Path = .{};
    const run = files.walk("/run", &real) catch return error.Failed;
    if (!run.isDir()) return error.Failed;
    if (os.call(.mkdirat, .{ os.cwd, folder, 0o700 })) |_| {} else |e| if (os.last != .EXIST) return e;
    const d = try os.lstat(folder);
    if (!d.isDir() or d.uid != 0 or d.mode & 0o077 != 0) return error.Failed;

    var b1: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&b1, folder ++ "/{d}", .{uid}, 0) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
    const flags = os.O.RDWR | os.O.NOFOLLOW | os.O.NONBLOCK | os.O.NOCTTY;
    const fd = os.openAt(os.cwd, path, flags, 0) catch |e| fd: {
        if (os.last != .NOENT) return e;
        // It gets its name only when it is complete, so that nobody finds an empty one, and has
        // none before, so that nothing stays behind if this process is ended here.
        const f = try os.openAt(os.cwd, folder, os.O.RDWR | os.O.TMPFILE, 0o600);
        defer os.close(f);
        const empty = (limit.Record{}).encode();
        if (try os.write(f, &empty) != empty.len) return error.Failed;
        var b2: [40]u8 = undefined;
        const own = std.fmt.bufPrintSentinel(&b2, "/proc/self/fd/{d}", .{f}, 0) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
        // AT_SYMLINK_FOLLOW
        if (os.call(.linkat, .{ os.cwd, own, os.cwd, path, 0x400 })) |_| {} else |x| if (os.last != .EXIST) return x;
        break :fd try os.openAt(os.cwd, path, flags, 0);
    };
    errdefer os.close(fd);
    const s = try os.fstat(fd);
    if (!s.isFile() or s.uid != 0 or s.mode & 0o077 != 0) return error.Failed;
    return fd;
}
