//! The Linux system calls this program makes. Every result is checked by its caller: a call
//! either returns a value or an error, and `last` says which.

const std = @import("std");
const linux = std.os.linux;

pub const fd_t = i32;
pub const E = linux.E;
pub const Failed = error{Failed};

/// Why the last call that failed did.
pub var last: E = .SUCCESS;

fn ok(rc: usize) Failed!usize {
    const v: isize = @bitCast(rc);
    if (v < 0 and v > -4096) {
        last = @enumFromInt(@as(u16, @intCast(-v)));
        return error.Failed;
    }
    return rc;
}

fn arg(v: anytype) usize {
    return switch (@typeInfo(@TypeOf(v))) {
        .pointer => |p| if (p.size == .slice) @intFromPtr(v.ptr) else @intFromPtr(v),
        .optional => @intFromPtr(v),
        .comptime_int => if (v < 0) @bitCast(@as(isize, v)) else v,
        .int => |i| if (i.signedness == .signed) @bitCast(@as(isize, v)) else v,
        else => @compileError("not an argument of a system call"),
    };
}

pub fn call(comptime nr: linux.SYS, a: anytype) Failed!usize {
    return ok(raw(nr, a));
}

fn raw(comptime nr: linux.SYS, a: anytype) usize {
    return switch (a.len) {
        0 => linux.syscall0(nr),
        1 => linux.syscall1(nr, arg(a[0])),
        2 => linux.syscall2(nr, arg(a[0]), arg(a[1])),
        3 => linux.syscall3(nr, arg(a[0]), arg(a[1]), arg(a[2])),
        4 => linux.syscall4(nr, arg(a[0]), arg(a[1]), arg(a[2]), arg(a[3])),
        5 => linux.syscall5(nr, arg(a[0]), arg(a[1]), arg(a[2]), arg(a[3]), arg(a[4])),
        6 => linux.syscall6(nr, arg(a[0]), arg(a[1]), arg(a[2]), arg(a[3]), arg(a[4]), arg(a[5])),
        else => @compileError("too many arguments"),
    };
}

// ── Files ───────────────────────────────────────────────────────────────────

const is_arm = @import("builtin").cpu.arch == .aarch64;
pub const O = struct {
    pub const RDONLY = 0;
    pub const WRONLY = 1;
    pub const RDWR = 2;
    pub const CREAT = 0o100;
    pub const EXCL = 0o200;
    pub const NOCTTY = 0o400;
    pub const APPEND = 0o2000;
    pub const NONBLOCK = 0o4000;
    pub const DIRECTORY = if (is_arm) 0o40000 else 0o200000;
    pub const NOFOLLOW = if (is_arm) 0o100000 else 0o400000;
    pub const CLOEXEC = 0o2000000;
    /// A file without a name in the folder that is opened.
    pub const TMPFILE = 0o20000000 | DIRECTORY;
};
pub const cwd: fd_t = -100;

/// Interrupted calls do not happen: every signal is blocked for as long as this runs.
pub fn openAt(dir: fd_t, path: [*:0]const u8, flags: u32, mode: u32) Failed!fd_t {
    return @intCast(try call(.openat, .{ dir, path, flags | O.CLOEXEC, mode }));
}

pub fn close(fd: fd_t) void {
    _ = raw(.close, .{fd});
}

pub fn read(fd: fd_t, buf: []u8) Failed!usize {
    return call(.read, .{ fd, buf.ptr, buf.len });
}

pub fn write(fd: fd_t, buf: []const u8) Failed!usize {
    return call(.write, .{ fd, buf.ptr, buf.len });
}

pub const Stat = extern struct {
    mask: u32,
    blksize: u32,
    attributes: u64,
    nlink: u32,
    uid: u32,
    gid: u32,
    mode: u16,
    pad: u16,
    ino: u64,
    size: u64,
    blocks: u64,
    attributes_mask: u64,
    atime: Time,
    btime: Time,
    ctime: Time,
    mtime: Time,
    rdev_major: u32,
    rdev_minor: u32,
    dev_major: u32,
    dev_minor: u32,
    spare: [14]u64,

    const Time = extern struct { sec: i64, nsec: u32, pad: i32 };

    pub fn isDir(s: Stat) bool {
        return s.mode & 0o170000 == 0o040000;
    }
    pub fn isFile(s: Stat) bool {
        return s.mode & 0o170000 == 0o100000;
    }
    pub fn isLink(s: Stat) bool {
        return s.mode & 0o170000 == 0o120000;
    }
    pub fn isSocket(s: Stat) bool {
        return s.mode & 0o170000 == 0o140000;
    }
    /// Owned by root, and nobody else may write to it.
    pub fn isRoots(s: Stat) bool {
        return s.uid == 0 and s.mode & 0o022 == 0;
    }
};
comptime {
    std.debug.assert(@sizeOf(Stat) == 256 and @offsetOf(Stat, "ino") == 32 and @offsetOf(Stat, "rdev_major") == 128);
}

const EMPTY_PATH = 0x1000;
const SYMLINK_NOFOLLOW = 0x100;
const basic_stats = 0x7ff;

fn statx(dir: fd_t, path: [*:0]const u8, flags: u32) Failed!Stat {
    var s: Stat = undefined;
    _ = try call(.statx, .{ dir, path, flags, basic_stats, &s });
    if (s.mask & basic_stats != basic_stats) {
        last = .NOSYS;
        return error.Failed;
    }
    return s;
}

pub fn fstat(fd: fd_t) Failed!Stat {
    return statx(fd, "", EMPTY_PATH);
}

pub fn lstat(path: [*:0]const u8) Failed!Stat {
    return statx(cwd, path, SYMLINK_NOFOLLOW);
}

/// Of what `path` leads to, without opening it.
pub fn stat(path: [*:0]const u8) Failed!Stat {
    return statx(cwd, path, 0);
}

pub fn readlink(path: [*:0]const u8, buf: []u8) Failed![]u8 {
    return buf[0..try call(.readlinkat, .{ cwd, path, buf.ptr, buf.len })];
}

// ── Processes ───────────────────────────────────────────────────────────────

pub fn exit(status: u8) noreturn {
    while (true) _ = raw(.exit_group, .{@as(u32, status)});
}

/// Hold one byte of a file, whether the file is that long or not, for as long as `fd` is open
/// or until `on` is false. It is this descriptor's, not the process's. False: somebody has it.
pub fn holdByte(fd: fd_t, at: u64, on: bool) Failed!bool {
    var l: extern struct { kind: i16, whence: i16, start: i64, len: i64, pid: i32 } = .{ .kind = if (on) 1 else 2, .whence = 0, .start = @intCast(at), .len = 1, .pid = 0 };
    // F_OFD_SETLK
    if (call(.fcntl, .{ fd, 37, &l })) |_| return true else |e| return if (last == .AGAIN or last == .ACCES) false else e;
}

/// 0 in the child.
pub fn fork() Failed!i32 {
    return @intCast(try call(.clone, .{ SIG.CHLD, 0, 0, 0, 0 }));
}

pub const Ids = struct { real: u32, effective: u32, saved: u32 };

pub fn uids() Failed!Ids {
    var r: Ids = undefined;
    _ = try call(.getresuid, .{ &r.real, &r.effective, &r.saved });
    return r;
}

pub fn gids() Failed!Ids {
    var r: Ids = undefined;
    _ = try call(.getresgid, .{ &r.real, &r.effective, &r.saved });
    return r;
}

pub fn kill(pid: i32, sig: u32) void {
    _ = raw(.kill, .{ pid, sig });
}

/// Nanoseconds since boot, sleep included. Nobody can set this clock.
pub fn sinceBoot() Failed!u64 {
    return clock(7);
}

/// Seconds since 1970.
pub fn realTime() Failed!u64 {
    return try clock(0) / std.time.ns_per_s;
}

/// 1: since boot, without the time the system slept.
pub fn clock(id: u32) Failed!u64 {
    var t: [2]i64 = undefined;
    _ = try call(.clock_gettime, .{ id, &t });
    if (t[0] < 0) return error.Failed;
    return @as(u64, @intCast(t[0])) * std.time.ns_per_s + @as(u64, @intCast(t[1]));
}

pub fn sleep(ns: u64) void {
    var t = [2]u64{ ns / std.time.ns_per_s, ns % std.time.ns_per_s };
    _ = raw(.nanosleep, .{ &t, 0 });
}

pub const Poll = extern struct { fd: fd_t, events: i16, revents: i16 = 0 };
pub const IN = 1;
pub const OUT = 4;
pub const ERR = 8;
pub const HUP = 16;

/// `ms` below 0: for ever.
pub fn poll(p: []Poll, ms: i64) Failed!usize {
    var t = [2]i64{ @divFloor(ms, 1000), @mod(ms, 1000) * std.time.ns_per_ms };
    return call(.ppoll, .{ p.ptr, p.len, @as(usize, if (ms < 0) 0 else @intFromPtr(&t)), 0, 8 });
}

// ── Signals ─────────────────────────────────────────────────────────────────

pub const SIG = struct {
    pub const HUP = 1;
    pub const INT = 2;
    pub const QUIT = 3;
    pub const USR1 = 10;
    pub const USR2 = 12;
    pub const PIPE = 13;
    pub const TERM = 15;
    pub const CHLD = 17;
    pub const CONT = 18;
    pub const STOP = 19;
    pub const TSTP = 20;
    pub const TTIN = 21;
    pub const TTOU = 22;
    pub const WINCH = 28;
};

fn bit(sig: u32) u64 {
    return @as(u64, 1) << @intCast(sig - 1);
}

const all_signals: u64 = std.math.maxInt(u64);

/// Signals wait from here on; `signalFd` hands them over one by one.
pub fn blockSignals() Failed!void {
    _ = try call(.rt_sigprocmask, .{ 2, &all_signals, 0, 8 });
}

pub fn unblockSignals() Failed!void {
    const none: u64 = 0;
    _ = try call(.rt_sigprocmask, .{ 2, &none, 0, 8 });
}

pub fn signalFd() Failed!fd_t {
    return @intCast(try call(.signalfd4, .{ -1, &all_signals, 8, O.CLOEXEC | O.NONBLOCK }));
}

/// The next waiting signal, or null.
pub fn nextSignal(fd: fd_t) ?u32 {
    var info: [128]u8 align(8) = undefined;
    if ((read(fd, &info) catch return null) != info.len) return null;
    return std.mem.readInt(u32, info[0..4], .little);
}

/// Every signal as in a program just started: a caller may have had some ignored.
pub fn defaultSignals() Failed!void {
    const none = [4]u64{ 0, 0, 0, 0 };
    var s: u32 = 1;
    while (s <= 64) : (s += 1) {
        if (s == 9 or s == SIG.STOP) continue;
        _ = try call(.rt_sigaction, .{ s, &none, 0, 8 });
    }
}

/// Let the default action of `sig` happen: stop, or end.
pub fn takeSignal(pid: i32, sig: u32) void {
    kill(pid, sig);
    const but = all_signals & ~bit(sig);
    _ = raw(.rt_sigprocmask, .{ 2, &but, 0, 8 });
    _ = raw(.rt_sigprocmask, .{ 2, &all_signals, 0, 8 });
}

// ── Terminals ───────────────────────────────────────────────────────────────

pub const Termios = extern struct {
    iflag: u32,
    oflag: u32,
    cflag: u32,
    lflag: u32,
    line: u8,
    cc: [19]u8,

    pub const OPOST = 1;
    pub const ISIG = 1;
    pub const ICANON = 2;
    pub const ECHO = 0o10;
    pub const ECHOE = 0o20;
    pub const ECHOK = 0o40;
    pub const ECHONL = 0o100;
    pub const IEXTEN = 0o100000;
    pub const ICRNL = 0o400;
    pub const VTIME = 5;
    pub const VERASE = 2;
    pub const VKILL = 3;
    pub const VMIN = 6;
    pub const VWERASE = 14;
    pub const VEOL = 11;
    pub const VEOL2 = 16;

    /// The keys that end a line without Enter. They come as its last byte.
    pub const give_up = 3;
    pub const no_more = 4;

    /// For a password: a whole line at a time, not shown. No key makes a signal, and none is taken
    /// from the settings there were: whoever else has the terminal can have chosen a letter.
    pub fn hidden(t: Termios) Termios {
        var r = t;
        // IGNBRK BRKINT PARMRK ISTRIP INLCR IGNCR ICRNL IUCLC
        r.iflag &= ~@as(u32, 0o1 | 0o2 | 0o10 | 0o40 | 0o100 | 0o200 | 0o1000);
        r.iflag |= ICRNL;
        r.lflag = ICANON | IEXTEN;
        r.cc = @splat(0);
        const erase = t.cc[VERASE];
        r.cc[VERASE] = if (erase == 8) 8 else 0x7f;
        r.cc[VKILL] = 0x15;
        r.cc[VWERASE] = 0x17;
        r.cc[VMIN] = 1;
        r.cc[VEOL] = give_up;
        r.cc[VEOL2] = no_more;
        return r;
    }

    /// Whether what counts for reading is the same.
    pub fn readsLike(t: Termios, o: Termios) bool {
        return t.iflag == o.iflag and t.lflag == o.lflag and t.line == o.line and std.mem.eql(u8, &t.cc, &o.cc);
    }

    /// Every byte is handed on as it is typed; output is left alone.
    pub fn raw(t: Termios) Termios {
        var r = t;
        // IGNBRK BRKINT PARMRK ISTRIP INLCR IGNCR ICRNL IXON
        r.iflag &= ~@as(u32, 0o1 | 0o2 | 0o10 | 0o40 | 0o100 | 0o200 | ICRNL | 0o2000);
        r.oflag &= ~@as(u32, OPOST);
        r.lflag &= ~@as(u32, ECHO | ECHONL | ICANON | ISIG | IEXTEN);
        r.cc[VMIN] = 1;
        r.cc[VTIME] = 0;
        return r;
    }
};

pub const Winsize = extern struct { row: u16, col: u16, x: u16, y: u16 };

pub fn ioctl(fd: fd_t, req: u32, a: anytype) Failed!usize {
    return call(.ioctl, .{ fd, req, a });
}

pub fn getTermios(fd: fd_t) Failed!Termios {
    var t: Termios = undefined;
    _ = try ioctl(fd, 0x5401, &t);
    return t;
}

/// `flush`: throw away what was typed and not read.
pub fn setTermios(fd: fd_t, t: *const Termios, flush: bool) Failed!void {
    _ = try ioctl(fd, if (flush) 0x5404 else 0x5402, t);
}

/// Throw away what was typed and not read.
pub fn flushInput(fd: fd_t) void {
    _ = raw(.ioctl, .{ fd, 0x540b, 0 });
}

pub fn foregroundOf(fd: fd_t) Failed!i32 {
    var g: i32 = undefined;
    _ = try ioctl(fd, 0x540f, &g);
    return g;
}

pub fn setForeground(fd: fd_t, group: i32) Failed!void {
    _ = try ioctl(fd, 0x5410, &group);
}

pub fn getWinsize(fd: fd_t) Failed!Winsize {
    var w: Winsize = undefined;
    _ = try ioctl(fd, 0x5413, &w);
    return w;
}

pub fn setWinsize(fd: fd_t, w: *const Winsize) Failed!void {
    _ = try ioctl(fd, 0x5414, w);
}

/// The device number of a terminal, also of one opened as /dev/tty; fails if `fd` is none.
pub fn ttyDevice(fd: fd_t) Failed!u32 {
    var d: u32 = undefined;
    _ = try ioctl(fd, 0x80045432, &d);
    return d;
}

pub const Pty = struct { master: fd_t, slave: fd_t };

pub fn openPty() Failed!Pty {
    const m = try openAt(cwd, "/dev/ptmx", O.RDWR | O.NOCTTY | O.NONBLOCK, 0);
    const zero: i32 = 0;
    _ = try ioctl(m, 0x40045431, &zero);
    const p = try ioctl(m, 0x5441, O.RDWR | O.NOCTTY | O.CLOEXEC);
    return .{ .master = m, .slave = @intCast(p) };
}
