//! Facts about this machine, session and terminal, for hostname, hostid, logname,
//! nproc, tty and uname.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");

const C = struct {
    extern "c" fn getlogin() ?[*:0]const u8;
    extern "c" fn ttyname(fd: c_int) ?[*:0]const u8;
    extern "c" fn gethostid() c_long;
    extern "c" fn getloadavg(v: *[3]f64, n: c_int) c_int;
    extern "c" fn wait4(pid: c_int, status: *c_int, options: c_int, usage: *std.c.rusage) c_int;
    extern "c" fn tcgetattr(fd: c_int, t: *Terminal) c_int;
    extern "c" fn tcsetattr(fd: c_int, how: c_int, t: *const Terminal) c_int;
    extern "c" fn ioctl(fd: c_int, req: c_ulong, ...) c_int;
    extern "c" fn sethostname(name: [*]const u8, len: c_int) c_int;
};

fn check(r: usize) sys.Error!void {
    const s: isize = @bitCast(r);
    if (s < 0 and s > -4096) return core.errno.from(@enumFromInt(@as(u16, @intCast(-s))));
}

// ── Host name and number ────────────────────────────────────────────────────

pub fn setHostname(name: []const u8) sys.Error!void {
    if (sys.is_linux) return check(std.os.linux.syscall2(.sethostname, @intFromPtr(name.ptr), name.len));
    if (C.sethostname(name.ptr, std.math.cast(c_int, name.len) orelse return error.EINVAL) != 0)
        return core.errno.from(@enumFromInt(std.c._errno().*));
}

/// One line of /etc/hosts.
pub const HostLine = struct {
    address: []const u8,
    /// The official name; aliases follow in `rest`.
    name: []const u8,
    rest: []const u8,

    fn parse(line: []const u8) ?HostLine {
        const l = line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len];
        var it = std.mem.tokenizeAny(u8, l, " \t\r");
        const a = it.next() orelse return null;
        const n = it.next() orelse return null;
        return .{ .address = a, .name = n, .rest = it.rest() };
    }

    pub fn has(h: *const HostLine, name: []const u8) bool {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
        var it = std.mem.tokenizeAny(u8, h.rest, " \t\r");
        while (it.next()) |x| if (std.ascii.eqlIgnoreCase(x, name)) return true;
        return false;
    }

    pub fn ipv4(h: *const HostLine) ?[4]u8 {
        var r: [4]u8 = undefined;
        var it = std.mem.splitScalar(u8, h.address, '.');
        for (&r) |*b| b.* = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
        return if (it.next() == null) r else null;
    }
};

/// The lines of /etc/hosts that name `name`, in file order. This is the only
/// source of addresses here: there is no resolver.
pub fn hostLines(name: []const u8) []HostLine {
    var r: std.ArrayListUnmanaged(HostLine) = .empty;
    const text = core.input.readFile("/etc/hosts") catch return &.{};
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const h = HostLine.parse(l) orelse continue;
        if (h.has(name)) r.append(core.arena, h) catch core.oom();
    }
    return r.items;
}

/// The number gethostid gives: /etc/hostid if there is one, else the host's IPv4
/// address with its halves exchanged, else 0.
pub fn hostId() u32 {
    if (!sys.is_linux) return @truncate(@as(c_ulong, @bitCast(C.gethostid())));
    var b: [4]u8 = undefined;
    if (core.input.readInto(sys.cwd, "/etc/hostid", &b)) |s| {
        if (s.len == 4) return @bitCast(b);
    } else |_| {}
    const u = sys.uname() catch return 0;
    for (hostLines(u.nodename())) |h| if (h.ipv4()) |a| {
        return std.math.rotl(u32, @bitCast(a), 16);
    };
    return 0;
}

// ── Session and terminal ────────────────────────────────────────────────────

/// The name the user logged in with, or null if the system does not know.
pub fn loginName() ?[]const u8 {
    if (!sys.is_linux) return core.dupe(std.mem.span(C.getlogin() orelse return null));
    var b: [16]u8 = undefined;
    const s = core.input.readInto(sys.cwd, "/proc/self/loginuid", &b) catch return null;
    const uid = std.fmt.parseInt(u32, std.mem.trim(u8, s, " \n"), 10) catch return null;
    if (uid == std.math.maxInt(u32)) return null;
    return if (core.users.byUid(uid)) |u| u.name else null;
}

/// The path of the terminal open as `fd`, or null if it cannot be named.
pub fn ttyPath(fd: sys.fd_t, buf: *[4096]u8) ?[]const u8 {
    if (!sys.is_linux) return std.mem.span(C.ttyname(fd) orelse return null);
    const st = sys.fstat(fd) catch return null;
    var p: [32]u8 = undefined;
    const link = std.fmt.bufPrint(&p, "/proc/self/fd/{d}", .{fd}) catch unreachable;
    if (sys.readlinkAt(sys.cwd, link, buf)) |t| {
        // The link may name something of another mount or of the past.
        if (isTty(t, st)) return t;
    } else |_| {}
    for ([_][]const u8{ "/dev/pts", "/dev" }) |dir| {
        var d = sys.Dir.open(sys.cwd, dir, .follow) catch continue;
        defer d.deinit();
        while (d.nextChild() catch null) |e| {
            const t = std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, e.name }) catch continue;
            if (isTty(t, st)) return t;
        }
    }
    return null;
}

/// A copy of `fd` out of the way of the standard descriptors, closed by exec.
pub fn dupHigh(fd: sys.fd_t) sys.Error!sys.fd_t {
    if (sys.is_linux) {
        const r = std.os.linux.syscall3(.fcntl, @intCast(fd), 1030, 3); // F_DUPFD_CLOEXEC
        try check(r);
        return @intCast(r);
    }
    const r = std.c.fcntl(fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 3));
    return if (r < 0) core.errno.from(@enumFromInt(std.c._errno().*)) else r;
}

fn isTty(path: []const u8, st: sys.Stat) bool {
    const x = sys.lstat(path) catch return false;
    return x.kind() == sys.S.IFCHR and x.same(st);
}

// ── Signals and locks ───────────────────────────────────────────────────────

/// Send a signal that carries a number, as sigqueue(3) does.
pub fn sigqueue(pid: sys.pid_t, signal: u8, value: i32) sys.Error!void {
    if (!sys.is_linux) return error.ENOSYS;
    // siginfo_t: signal, errno, code SI_QUEUE, padding, sender, its user, value.
    var info: [32]i32 = @splat(0);
    info[0] = signal;
    info[2] = -1;
    info[4] = sys.getpid();
    info[5] = @bitCast(sys.getuid());
    info[6] = value;
    return check(std.os.linux.syscall3(.rt_sigqueueinfo, @bitCast(@as(isize, pid)), signal, @intFromPtr(&info)));
}

/// Whether another process holds a write lock of either kind on the file.
pub fn isLocked(fd: sys.fd_t) bool {
    if (!sys.is_linux) return false;
    const n: usize = @intCast(fd);
    // LOCK_SH | LOCK_NB
    check(std.os.linux.syscall2(.flock, n, 1 | 4)) catch |e| if (e == error.EAGAIN) return true;
    const Lock = extern struct { kind: i16 = 0, whence: i16 = 0, start: i64 = 0, len: i64 = 0, pid: i32 = 0 };
    const l: Lock = .{};
    // F_SETLK of a read lock on all of it
    check(std.os.linux.syscall3(.fcntl, n, 6, @intFromPtr(&l))) catch |e| return e == error.EAGAIN or e == error.EACCES;
    return false;
}

// ── Running time and load ───────────────────────────────────────────────────

/// Seconds since the system started, or null if it does not tell.
pub fn uptime() ?u64 {
    if (sys.is_linux) return (core.procfs.uptime() orelse return null) / core.procfs.hz;
    return @intCast(@max(sys.now(.real).sec - (startTime() orelse return null), 0));
}

/// When the system started, in seconds since 1970, or null if it does not tell.
pub fn startTime() ?i64 {
    if (sys.is_linux) {
        const up: i64 = @intCast(core.procfs.uptime() orelse return null);
        const t = sys.now(.real);
        // Whole seconds of both would give one of two results, by the time of the call.
        return @divFloor(t.sec * 100 + t.nsec / 10000000 - up, 100);
    }
    var t: extern struct { sec: i64, usec: i64 } = undefined;
    var n: usize = @sizeOf(@TypeOf(t));
    if (std.c.sysctlbyname("kern.boottime", &t, &n, null, 0) != 0) return null;
    return t.sec;
}

/// The load over 1, 5 and 15 minutes with two decimals.
pub fn loadAverages() ?[3][]const u8 {
    if (sys.is_linux) return (@import("sysinfo.zig").Load.read() catch return null).average;
    var v: [3]f64 = undefined;
    if (C.getloadavg(&v, 3) != 3) return null;
    var r: [3][]const u8 = undefined;
    for (v, &r) |x, *s| s.* = std.fmt.allocPrint(core.arena, "{d:.2}", .{x}) catch return null;
    return r;
}

// ── What a child used ───────────────────────────────────────────────────────

pub const Usage = struct {
    /// The status word of wait(2).
    status: u32,
    /// Microseconds.
    user: u64,
    system: u64,
    /// kB.
    max_rss: u64,
    minor_faults: u64,
    major_faults: u64,
    swaps: u64,
    in_blocks: u64,
    out_blocks: u64,
    sent: u64,
    received: u64,
    signals: u64,
    voluntary: u64,
    involuntary: u64,
};

/// Wait for a child to end and tell what it and its own children used.
pub fn waitUsage(pid: sys.pid_t) sys.Error!Usage {
    var st: i32 = 0;
    if (sys.is_linux) {
        // Two times of seconds and microseconds, then fourteen counters.
        var r: [18]i64 = @splat(0);
        while (true) {
            check(std.os.linux.syscall4(.wait4, @bitCast(@as(isize, pid)), @intFromPtr(&st), 0, @intFromPtr(&r))) catch |e|
                if (e == error.EINTR) continue else return e;
            break;
        }
        const n: [18]u64 = @bitCast(r);
        return .{
            .status = @bitCast(st),
            .user = n[0] * 1000000 + n[1],
            .system = n[2] * 1000000 + n[3],
            .max_rss = n[4],
            .minor_faults = n[8],
            .major_faults = n[9],
            .swaps = n[10],
            .in_blocks = n[11],
            .out_blocks = n[12],
            .sent = n[13],
            .received = n[14],
            .signals = n[15],
            .voluntary = n[16],
            .involuntary = n[17],
        };
    }
    var r: std.c.rusage = undefined;
    while (C.wait4(pid, &st, 0, &r) < 0) {
        const e = core.errno.from(@enumFromInt(std.c._errno().*));
        if (e != error.EINTR) return e;
    }
    const micros = struct {
        fn f(t: anytype) u64 {
            return @as(u64, @intCast(t.sec)) * 1000000 + @as(u64, @intCast(t.usec));
        }
    }.f;
    return .{
        .status = @bitCast(st),
        .user = micros(r.utime),
        .system = micros(r.stime),
        // Darwin counts bytes.
        .max_rss = @as(u64, @intCast(r.maxrss)) / 1024,
        .minor_faults = @intCast(r.minflt),
        .major_faults = @intCast(r.majflt),
        .swaps = @intCast(r.nswap),
        .in_blocks = @intCast(r.inblock),
        .out_blocks = @intCast(r.oublock),
        .sent = @intCast(r.msgsnd),
        .received = @intCast(r.msgrcv),
        .signals = @intCast(r.nsignals),
        .voluntary = @intCast(r.nvcsw),
        .involuntary = @intCast(r.nivcsw),
    };
}

// ── Terminal settings ───────────────────────────────────────────────────────

/// struct termios of the kernel: Linux has 32-bit flags, a line discipline and the
/// speed inside the control flags; Darwin 64-bit flags and separate speeds.
pub const Terminal = if (sys.is_linux) extern struct {
    input: u32 = 0,
    output: u32 = 0,
    control: u32 = 0,
    local: u32 = 0,
    line: u8 = 0,
    cc: [19]u8 = @splat(0),
} else extern struct {
    input: u64 = 0,
    output: u64 = 0,
    control: u64 = 0,
    local: u64 = 0,
    cc: [20]u8 = @splat(0),
    ispeed: u64 = 0,
    ospeed: u64 = 0,
};

pub fn getTerminal(fd: sys.fd_t) sys.Error!Terminal {
    var t: Terminal = .{};
    if (sys.is_linux) {
        try check(std.os.linux.syscall3(.ioctl, @bitCast(@as(isize, fd)), 0x5401, @intFromPtr(&t)));
    } else if (C.tcgetattr(fd, &t) != 0) return core.errno.from(@enumFromInt(std.c._errno().*));
    return t;
}

/// Change the settings, with `drain` once pending output has been sent.
pub fn setTerminal(fd: sys.fd_t, t: *const Terminal, drain: bool) sys.Error!void {
    if (sys.is_linux) {
        return check(std.os.linux.syscall3(.ioctl, @bitCast(@as(isize, fd)), if (drain) 0x5403 else 0x5402, @intFromPtr(t)));
    }
    if (C.tcsetattr(fd, @intFromBool(drain), t) != 0) return core.errno.from(@enumFromInt(std.c._errno().*));
}

pub fn setWindowSize(fd: sys.fd_t, size: sys.Size) sys.Error!void {
    // Pixels are not known and set to 0, as stty does.
    const w = [4]u16{ size.rows, size.cols, 0, 0 };
    if (sys.is_linux) return check(std.os.linux.syscall3(.ioctl, @bitCast(@as(isize, fd)), 0x5414, @intFromPtr(&w)));
    if (C.ioctl(fd, 0x80087467, &w) != 0) return core.errno.from(@enumFromInt(std.c._errno().*));
}

// ── Processors ──────────────────────────────────────────────────────────────

/// Processors the system has, whether or not this process may use them.
pub fn cpuInstalled() u32 {
    if (!sys.is_linux) return sys.cpuCount();
    var b: [4096]u8 = undefined;
    for ([_][]const u8{ "/sys/devices/system/cpu/possible", "/sys/devices/system/cpu/online" }) |f| {
        const s = core.input.readInto(sys.cwd, f, &b) catch continue;
        if (countList(std.mem.trim(u8, s, " \n"))) |n| return n;
    }
    // Lines "cpu0", "cpu1", ... of the statistics.
    const s = core.input.readFile("/proc/stat") catch return sys.cpuCount();
    var n: u32 = 0;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| {
        if (l.len > 3 and std.mem.startsWith(u8, l, "cpu") and std.ascii.isDigit(l[3])) n += 1;
    }
    return if (n == 0) sys.cpuCount() else n;
}

/// How many numbers a list like "0-3,8" holds. Null if it is not such a list.
fn countList(s: []const u8) ?u32 {
    var n: u32 = 0;
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |r| {
        const dash = std.mem.indexOfScalar(u8, r, '-');
        const a = std.fmt.parseInt(u16, r[0 .. dash orelse r.len], 10) catch return null;
        const b = if (dash) |k| std.fmt.parseInt(u16, r[k + 1 ..], 10) catch return null else a;
        if (b < a) return null;
        n += @as(u32, b - a) + 1;
    }
    return n;
}

test "processor lists" {
    try std.testing.expectEqual(4, countList("0-3").?);
    try std.testing.expectEqual(1, countList("0").?);
    try std.testing.expectEqual(7, countList("0-3,8,10-11").?);
    try std.testing.expectEqual(null, countList(""));
    try std.testing.expectEqual(null, countList("3-1"));
}

test "lines of /etc/hosts" {
    const h = HostLine.parse("127.0.1.1\tbox.example.org box # me").?;
    try std.testing.expectEqualStrings("box.example.org", h.name);
    try std.testing.expect(h.has("BOX"));
    try std.testing.expect(!h.has("me"));
    try std.testing.expectEqual([4]u8{ 127, 0, 1, 1 }, h.ipv4().?);
    try std.testing.expectEqual(null, HostLine.parse("# 127.0.0.1 x"));
    try std.testing.expectEqual(null, HostLine.parse("::1 localhost").?.ipv4());
}
