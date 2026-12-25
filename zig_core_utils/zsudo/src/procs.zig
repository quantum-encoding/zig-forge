//! What other processes are doing, from /proc.

const std = @import("std");
const os = @import("os.zig");

pub const Session = struct {
    /// The terminal, and the session it belongs to: this process's.
    tty: os.fd_t,
    id: i32,
    /// Who may have programs on it, besides root.
    caller: u32,
    /// Another user's programs do not matter: the administrator has said so.
    strangers_ok: bool = false,
    /// The process that started this one, to be left out like this one itself.
    parent: i32,
    /// Another of this one's own.
    own: i32 = 0,

    pub const Seen = union(enum) {
        clear,
        /// A program of this other user is in the session, or has the terminal open. It could
        /// take the foreground, or join its group, and read.
        stranger: u32,
        /// A program that shares this process's group, or that waits for input from the terminal.
        reader,
        /// None of these in the time there was, and not everything was looked at.
        cut,
    };

    pub const Look = struct {
        /// Also for programs that already wait for input.
        waiting: bool = false,
        /// Also for other users' programs outside the session that have the terminal open.
        everywhere: bool = false,
        /// Give up after this long. Anybody can have many processes and open files.
        within: u64 = 100 * std.time.ns_per_ms,
    };

    /// Look at the processes. A state that cannot be seen or is not known counts as the worse one.
    pub fn look(s: Session, what: Look) os.Failed!Seen {
        const t = try Terminal.of(s.tty);
        end = try os.sinceBoot() + what.within;
        var found: Seen = .clear;
        // The session first: nobody outside it can make that slow with open files.
        for ([_]bool{ true, false }) |inside| {
            if (!inside and !what.everywhere) break;
            switch (try s.pass(t, inside, what.waiting)) {
                .clear => {},
                .stranger => |uid| return .{ .stranger = uid },
                .reader => found = .reader,
                .cut => if (found == .clear) {
                    found = .cut;
                },
            }
        }
        return found;
    }

    fn pass(s: Session, t: Terminal, inside: bool, waiting: bool) os.Failed!Seen {
        const me = std.os.linux.getpid();
        const dir = try os.openAt(os.cwd, "/proc", os.O.RDONLY | os.O.DIRECTORY, 0);
        defer os.close(dir);
        var found: Seen = .clear;
        var b: [8192]u8 align(8) = undefined;
        while (true) {
            const n = try os.call(.getdents64, .{ dir, &b, b.len });
            if (n == 0) return found;
            var at: usize = 0;
            while (at < n) {
                const len = std.mem.readInt(u16, b[at + 16 ..][0..2], .little);
                const name = std.mem.sliceTo(b[at + 19 .. at + len], 0);
                at += len;
                const pid = std.fmt.parseInt(i32, name, 10) catch continue;
                if (pid == me or pid == s.parent or (s.own != 0 and pid == s.own)) continue;
                if (over()) return if (found == .clear) .cut else found;
                const p = placeOf(pid) orelse continue;
                if (inside != (p.session == s.id)) continue;
                if (!s.strangers_ok) if (strangerIn(pid, s.caller)) |uid|
                    if (inside or holds(pid, t, false)) return .{ .stranger = uid };
                if (!inside) continue;
                if (p.group == me) found = .reader;
                // One that is stopped asks the kernel again when it goes on.
                if (waiting and !p.stopped and threadsRead(pid, t)) found = .reader;
            }
        }
    }
};

/// When the present look has to end.
var end: u64 = 0;

/// Or when there is something to read here.
pub var until: os.fd_t = -1;

fn over() bool {
    if (until >= 0) {
        var p = [_]os.Poll{.{ .fd = until, .events = os.IN }};
        if ((os.poll(&p, 0) catch return true) != 0) return true;
    }
    return (os.sinceBoot() catch return true) >= end;
}

const Terminal = struct {
    /// As TIOCGDEV gives it.
    device: u32,
    /// The file system and number of its file, if it is one in /dev/pts: in a container the same
    /// device number means another terminal.
    file: ?[3]u64,

    fn of(fd: os.fd_t) os.Failed!Terminal {
        const d = try os.ttyDevice(fd);
        const major = d >> 8 & 0xfff;
        if (major < 136 or major > 143) return .{ .device = d, .file = null };
        var p: [40]u8 = undefined;
        const minor = (d & 0xff) | (d >> 12 & 0xfff00);
        const s = os.stat(std.fmt.bufPrintSentinel(&p, "/dev/pts/{d}", .{(major - 136) << 20 | minor}, 0) catch unreachable) catch return .{ .device = d, .file = null }; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
        return .{ .device = d, .file = if (deviceOf(s) == d) fileOf(s) else null };
    }

    fn deviceOf(s: os.Stat) ?u32 {
        if (s.mode & 0o170000 != 0o020000) return null;
        return (s.rdev_minor & 0xff) | s.rdev_major << 8 | (s.rdev_minor & ~@as(u32, 0xff)) << 12;
    }

    fn fileOf(s: os.Stat) [3]u64 {
        return .{ s.dev_major, s.dev_minor, s.ino };
    }

    /// Whether `path` is this terminal. `inside`: for a process of its session /dev/tty is, too.
    fn is(t: Terminal, path: [*:0]const u8, inside: bool) bool {
        const s = os.stat(path) catch return false;
        const d = deviceOf(s) orelse return false;
        if (d == 5 << 8) return inside;
        if (d != t.device) return false;
        return if (t.file) |f| std.meta.eql(f, fileOf(s)) else true;
    }
};

/// When the process started, in ticks since boot; null if it is gone.
pub fn startOf(pid: i32) ?u64 {
    var p: [40]u8 = undefined;
    var b: [1024]u8 = undefined;
    const s = slurp(std.fmt.bufPrintSentinel(&p, "/proc/{d}/stat", .{pid}, 0) catch unreachable, &b) orelse return null; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
    var it = std.mem.tokenizeScalar(u8, s[(std.mem.lastIndexOfScalar(u8, s, ')') orelse return null) + 1 ..], ' ');
    // The 22nd field; the name was the second.
    for (0..19) |_| _ = it.next();
    return std.fmt.parseInt(u64, it.next() orelse return null, 10) catch null;
}

const Place = struct { group: i32, session: i32, stopped: bool };

/// Null: gone, with all its threads, or as good as.
fn placeOf(pid: i32) ?Place {
    var p: [40]u8 = undefined;
    var b: [512]u8 = undefined;
    const s = slurp(std.fmt.bufPrintSentinel(&p, "/proc/{d}/stat", .{pid}, 0) catch unreachable, &b) orelse return null; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
    // The name is in parentheses and may hold anything.
    var it = std.mem.tokenizeScalar(u8, s[(std.mem.lastIndexOfScalar(u8, s, ')') orelse return null) + 1 ..], ' ');
    const state = (it.next() orelse return null)[0];
    // Its first thread has ended. The others may run on.
    if ((state == 'Z' or state == 'X') and !anyThread(pid, {}, alive)) return null;
    _ = it.next();
    const group = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const session = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    return .{ .group = group, .session = session, .stopped = state == 'T' or state == 't' };
}

fn alive(pid: i32, tid: i32, _: void) bool {
    var p: [64]u8 = undefined;
    var b: [512]u8 = undefined;
    const s = slurp(std.fmt.bufPrintSentinel(&p, "/proc/{d}/task/{d}/stat", .{ pid, tid }, 0) catch unreachable, &b) orelse return false; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
    const at = (std.mem.lastIndexOfScalar(u8, s, ')') orelse return true) + 2;
    return at >= s.len or (s[at] != 'Z' and s[at] != 'X');
}

/// A user id that one of the process's threads has and that is neither `uid` nor root's; null if
/// there is none. Each thread can have its own.
fn strangerIn(pid: i32, uid: u32) ?u32 {
    var found: ?u32 = null;
    const yes = anyThread(pid, .{ .uid = uid, .found = &found }, struct {
        fn f(of: i32, tid: i32, x: anytype) bool {
            x.found.* = strangerThread(of, tid, x.uid);
            return x.found.* != null;
        }
    }.f);
    return found orelse if (yes) std.math.maxInt(u32) else null;
}

fn strangerThread(pid: i32, tid: i32, uid: u32) ?u32 {
    const unknown = std.math.maxInt(u32);
    var p: [64]u8 = undefined;
    var b: [4096]u8 = undefined;
    const s = slurp(std.fmt.bufPrintSentinel(&p, "/proc/{d}/task/{d}/status", .{ pid, tid }, 0) catch unreachable, &b) orelse return null; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
    var lines = std.mem.splitScalar(u8, s, '\n');
    while (lines.next()) |l| {
        if (!std.mem.startsWith(u8, l, "Uid:")) continue;
        var it = std.mem.tokenizeAny(u8, l[4..], " \t");
        var n: usize = 0;
        while (it.next()) |w| : (n += 1) {
            const v = std.fmt.parseInt(u32, w, 10) catch return unknown;
            if (v != uid and v != 0) return v;
        }
        return if (n == 4) null else unknown;
    }
    return unknown;
}

fn slurp(path: [:0]const u8, buf: []u8) ?[]u8 {
    const fd = os.openAt(os.cwd, path, os.O.RDONLY, 0) catch return null;
    defer os.close(fd);
    return buf[0 .. os.read(fd, buf) catch return null];
}

/// Whether `f` says yes to one of the process's threads. Also if they cannot be listed.
fn anyThread(pid: i32, x: anytype, f: anytype) bool {
    var p: [64]u8 = undefined;
    const dir = os.openAt(os.cwd, std.fmt.bufPrintSentinel(&p, "/proc/{d}/task", .{pid}, 0) catch unreachable, os.O.RDONLY | os.O.DIRECTORY, 0) catch return os.last != .NOENT; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
    defer os.close(dir);
    var b: [4096]u8 align(8) = undefined;
    while (true) {
        const n = os.call(.getdents64, .{ dir, &b, b.len }) catch return os.last != .NOENT;
        if (n == 0 or over()) return false;
        var at: usize = 0;
        while (at < n) {
            const len = std.mem.readInt(u16, b[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(b[at + 19 .. at + len], 0);
            at += len;
            const tid = std.fmt.parseInt(i32, name, 10) catch continue;
            if (f(pid, tid, x)) return true;
        }
    }
}

fn threadsRead(pid: i32, t: Terminal) bool {
    return anyThread(pid, t, threadReads);
}

const SYS = std.os.linux.SYS;

fn has(comptime names: []const []const u8, nr: isize) bool {
    inline for (names) |n| if (@hasField(SYS, n) and nr == @intFromEnum(@field(SYS, n))) return true;
    return false;
}

/// Calls that wait, but take nothing from a terminal. poll and its like only say that there is
/// input; the read that follows is then stopped by the kernel.
const harmless = [_][]const u8{
    "poll",       "ppoll",         "select",          "pselect6", "epoll_wait",      "epoll_pwait", "epoll_pwait2",
    "wait4",      "waitid",        "nanosleep",       "futex",    "clock_nanosleep", "futex_waitv", "restart_syscall",
    "pause",      "rt_sigsuspend", "rt_sigtimedwait", "accept",   "accept4",         "connect",     "recvfrom",
    "recvmsg",    "recvmmsg",      "sendto",          "sendmsg",  "sendmmsg",        "write",       "writev",
    "pwrite64",   "pwritev",       "flock",           "fsync",    "fdatasync",       "msgrcv",      "semtimedop",
    "exit_group", "exit",          "vfork",           "clone",    "clone3",          "execve",      "openat",
};
/// Calls whose first argument, or second, is what they read from.
const reading = [_][]const u8{ "read", "readv", "pread64", "preadv", "preadv2", "splice", "sendfile", "tee", "copy_file_range" };

fn threadReads(pid: i32, tid: i32, t: Terminal) bool {
    var p: [80]u8 = undefined;
    var b: [256]u8 = undefined;
    const s = slurp(std.fmt.bufPrintSentinel(&p, "/proc/{d}/task/{d}/syscall", .{ pid, tid }, 0) catch unreachable, &b) orelse { // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
        // Gone, or a kernel that does not tell.
        return os.last != .NOENT and os.last != .SRCH;
    };
    if (std.mem.startsWith(u8, s, "running")) return false;
    var it = std.mem.tokenizeAny(u8, s, " \n");
    const nr = std.fmt.parseInt(isize, it.next() orelse return true, 10) catch return true;
    if (nr < 0 or has(&harmless, nr)) return false;
    if (has(&reading, nr)) {
        for (0..2) |_| {
            const v = std.fmt.parseInt(u64, it.next() orelse return true, 0) catch return true;
            const fd = std.math.cast(u31, v) orelse continue;
            if (t.is(std.fmt.bufPrintSentinel(&p, "/proc/{d}/task/{d}/fd/{d}", .{ pid, tid, fd }, 0) catch unreachable, true)) return true; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
        }
        return false;
    }
    // Any other: the numbers mean something else in a 32-bit program, and new ones appear.
    return threadHolds(pid, tid, t, true);
}

/// Whether the process has the terminal open. A thread can have open files of its own; most share
/// the process's, and are not looked at one by one.
fn holds(pid: i32, t: Terminal, inside: bool) bool {
    var seen: i32 = 0;
    return anyThread(pid, .{ .t = t, .inside = inside, .seen = &seen }, struct {
        fn f(of: i32, tid: i32, x: anytype) bool {
            // KCMP_FILES
            if (x.seen.* != 0) if (os.call(.kcmp, .{ x.seen.*, tid, 2, 0, 0 })) |same| {
                if (same == 0) return false;
            } else |_| {};
            if (alive(of, tid, {})) x.seen.* = tid;
            return threadHolds(of, tid, x.t, x.inside);
        }
    }.f);
}

fn threadHolds(pid: i32, tid: i32, t: Terminal, inside: bool) bool {
    var p: [80]u8 = undefined;
    const dir = os.openAt(os.cwd, std.fmt.bufPrintSentinel(&p, "/proc/{d}/task/{d}/fd", .{ pid, tid }, 0) catch unreachable, os.O.RDONLY | os.O.DIRECTORY, 0) catch return os.last != .NOENT; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
    defer os.close(dir);
    var b: [4096]u8 align(8) = undefined;
    while (true) {
        const n = os.call(.getdents64, .{ dir, &b, b.len }) catch return os.last != .NOENT;
        if (n == 0 or over()) return false;
        var at: usize = 0;
        while (at < n) {
            const len = std.mem.readInt(u16, b[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(b[at + 19 .. at + len], 0);
            at += len;
            if (!std.ascii.isDigit(name[0])) continue;
            if (t.is(std.fmt.bufPrintSentinel(&p, "/proc/{d}/task/{d}/fd/{s}", .{ pid, tid, name }, 0) catch continue, inside)) {
                if (inside) return true;
                // The link's rights say what the file was opened for. `write` and `wall`, which
                // anybody can start, have it open only to write.
                if ((os.lstat(@ptrCast(&p)) catch return true).mode & 0o400 != 0) return true;
            }
        }
    }
}
