//! `Sys` for Linux and Zigix, by system calls without libc, and for macOS through libc.
const std = @import("std");
const builtin = @import("builtin");
const sysm = @import("sys.zig");
const linux = std.os.linux;
const Pid = sysm.Pid;
const Fd = sysm.Fd;
const Error = sysm.Error;

const mac = builtin.os.tag == .macos;
/// Both have the calls that take the same arguments under the same names.
const c = if (mac) std.c else linux;
const E = if (mac) std.c.E else linux.E;
const SIG = if (mac) std.c.SIG else linux.SIG;

const suspend_c = struct {
    extern "c" fn sigsuspend(*const std.c.sigset_t) c_int;
    extern "c" fn pselect(c_int, ?*[32]u32, ?*[32]u32, ?*[32]u32, ?*const std.c.timespec, *const std.c.sigset_t) c_int;
    extern "c" fn getpgrp() Pid;
    extern "c" fn tcgetpgrp(Fd) Pid;
    extern "c" fn tcsetpgrp(Fd, Pid) c_int;
};

fn errorOf(e: E) Error {
    return switch (e) {
        .PERM => error.Perm,
        .NOENT => error.NoEnt,
        .SRCH => error.Srch,
        .INTR => error.Intr,
        .IO => error.Io,
        .@"2BIG" => error.TooBig,
        .NOEXEC => error.NoExec,
        .BADF => error.BadFd,
        .CHILD => error.Child,
        .AGAIN => error.Again,
        .NOMEM => error.NoMem,
        .ACCES => error.Access,
        .EXIST => error.Exist,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .INVAL => error.Inval,
        .MFILE, .NFILE => error.MFile,
        .NOTTY => error.NotTty,
        .TXTBSY => error.TextBusy,
        .FBIG => error.FBig,
        .NOSPC => error.NoSpace,
        .ROFS => error.ROFs,
        .PIPE => error.Pipe,
        .RANGE => error.Range,
        .NAMETOOLONG => error.NameTooLong,
        .LOOP => error.Loop,
        else => error.Other,
    };
}

fn check(r: anytype) Error!usize {
    const e: E = if (mac) std.c.errno(r) else linux.errno(r);
    if (e != .SUCCESS) return errorOf(e);
    return @intCast(r);
}

fn read(fd: Fd, buf: []u8) Error!usize {
    return check(c.read(fd, buf.ptr, buf.len));
}
fn write(fd: Fd, bytes: []const u8) Error!usize {
    return check(c.write(fd, bytes.ptr, bytes.len));
}

fn open(path: [:0]const u8, o: sysm.Open, mode: u32) Error!Fd {
    const flags: c.O = .{
        .ACCMODE = if (o.read and o.write) .RDWR else if (o.write) .WRONLY else .RDONLY,
        .CREAT = o.create,
        .TRUNC = o.truncate,
        .APPEND = o.append,
        .EXCL = o.exclusive,
        .CLOEXEC = o.cloexec,
        .NOCTTY = o.noctty,
        .DIRECTORY = o.directory,
    };
    const r = if (mac) std.c.open(path, flags, mode) else linux.openat(linux.AT.FDCWD, path, flags, mode);
    return @intCast(try check(r));
}

fn close(fd: Fd) void {
    _ = c.close(fd);
}
fn dup2(from: Fd, to: Fd) Error!void {
    if (from == to) return setCloexec(to, false);
    _ = try check(if (mac) std.c.dup2(from, to) else linux.dup3(from, to, 0));
}

fn fcntl(fd: Fd, cmd: i32, arg: usize) Error!usize {
    return check(if (mac) std.c.fcntl(fd, cmd, @as(c_int, @intCast(arg))) else linux.fcntl(fd, cmd, arg));
}
fn dupHigh(fd: Fd, min: Fd) Error!Fd {
    return @intCast(try fcntl(fd, c.F.DUPFD_CLOEXEC, @intCast(min)));
}
fn setCloexec(fd: Fd, on: bool) void {
    _ = fcntl(fd, c.F.SETFD, @intFromBool(on)) catch {};
}
fn fdCloexec(fd: Fd) Error!bool {
    return try fcntl(fd, c.F.GETFD, 0) & 1 != 0;
}
fn fdMode(fd: Fd) Error!sysm.FdMode {
    const flags = try fcntl(fd, c.F.GETFL, 0) & 3;
    return .{ .read = flags != 1, .write = flags != 0 };
}
fn pipe() Error![2]Fd {
    var p: [2]Fd = undefined;
    _ = try check(if (mac) std.c.pipe(&p) else linux.pipe2(&p, .{}));
    return p;
}
fn seekBy(fd: Fd, n: i64) Error!void {
    _ = try check(if (mac) std.c.lseek(fd, n, 1) else linux.lseek(fd, n, 1));
}

fn getattr(fd: Fd) ?c.termios {
    var t: c.termios = undefined;
    _ = check(c.tcgetattr(fd, &t)) catch return null;
    return t;
}
fn isatty(fd: Fd) bool {
    return getattr(fd) != null;
}

fn fork() Error!Pid {
    return @intCast(try check(c.fork()));
}
fn exec(path: [:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) Error {
    _ = check(c.execve(path, argv, envp)) catch |e| return e;
    return error.Other;
}
fn exit(code: u8) noreturn {
    if (mac) std.c._exit(code) else linux.exit_group(code);
}

fn wait(nohang: bool, stopped: bool) Error!?sysm.Wait {
    const WCONTINUED = if (mac) 0x10 else 8;
    var st: i32 = 0;
    const flags: u32 = @as(u32, @intFromBool(nohang)) | if (stopped) @as(u32, 2 | WCONTINUED) else 0;
    const pid = try check(c.wait4(-1, &st, if (mac) @intCast(flags) else flags, null));
    if (pid == 0) return null;
    const s: u32 = @bitCast(st);
    const low = s & 0x7F;
    const high: u8 = @truncate(s >> 8);
    const status: sysm.Status = if (low == 0)
        .{ .exited = high }
    else if (low == 0x7F)
        // macOS tells "continued" as a stop by SIGCONT.
        (if (mac and high == 0x13) .continued else .{ .stopped = high })
    else if (s == 0xFFFF)
        .continued
    else
        .{ .signaled = .{ .sig = @intCast(low), .core = s & 0x80 != 0 } };
    return .{ .pid = @intCast(pid), .status = if (s == 0xFFFF) .continued else status };
}

fn getpid() Pid {
    return c.getpid();
}
fn getppid() Pid {
    return c.getppid();
}
fn getuid(effective: bool) u32 {
    return if (effective) c.geteuid() else c.getuid();
}
fn getgid(effective: bool) u32 {
    return if (effective) c.getegid() else c.getgid();
}
fn getpgrp() Pid {
    if (mac) return suspend_c.getpgrp();
    return @intCast(check(linux.getpgid(0)) catch 0);
}
fn setpgid(pid: Pid, group: Pid) Error!void {
    _ = try check(c.setpgid(pid, group));
}
fn tcgetpgrp(fd: Fd) Error!Pid {
    if (mac) return @intCast(try check(suspend_c.tcgetpgrp(fd)));
    var g: Pid = 0;
    _ = try check(linux.tcgetpgrp(fd, &g));
    return g;
}
/// The terminal may be changed from the background with SIGTTOU blocked. A trap for it is not
/// for the shell's own changes.
fn blockTtou() c.sigset_t {
    var set = if (mac) @as(c.sigset_t, 0) else linux.sigemptyset();
    if (mac) _ = std.c.sigaddset(&set, .TTOU) else linux.sigaddset(&set, .TTOU);
    var old = set;
    _ = c.sigprocmask(SIG.BLOCK, &set, &old);
    return old;
}
fn unblock(old: c.sigset_t) void {
    _ = c.sigprocmask(SIG.SETMASK, &old, null);
}

fn tcsetpgrp(fd: Fd, group: Pid) Error!void {
    const old = blockTtou();
    defer unblock(old);
    _ = try check(if (mac) suspend_c.tcsetpgrp(fd, group) else linux.tcsetpgrp(fd, &group));
}

// ---- Signals ----

fn kill(pid: Pid, sig: u8) Error!void {
    _ = try check(c.kill(pid, @enumFromInt(@intCast(sig))));
}

fn onSignal(sig: SIG) callconv(.c) void {
    sysm.note(@intFromEnum(sig));
}

fn actionOf(a: c.Sigaction) sysm.Action {
    if (a.handler.handler == SIG.DFL) return .default;
    return if (a.handler.handler == SIG.IGN) .ignore else .catch_it;
}

fn sigaction(sig: u8, act: sysm.Action) Error!sysm.Action {
    if (sig == sys.n.kill or sig == sys.n.stop) return error.Inval;
    var old: c.Sigaction = undefined;
    // No SA_RESTART: a signal must end a read or a wait, so that its trap can run.
    const new: c.Sigaction = .{
        .handler = .{ .handler = switch (act) {
            .default => SIG.DFL,
            .ignore => SIG.IGN,
            .catch_it => onSignal,
        } },
        .mask = std.mem.zeroes(c.sigset_t),
        .flags = 0,
    };
    _ = try check(c.sigaction(@enumFromInt(@intCast(sig)), &new, &old));
    return actionOf(old);
}
fn sigQuery(sig: u8) Error!sysm.Action {
    if (sig == sys.n.kill or sig == sys.n.stop) return .default;
    var old: c.Sigaction = undefined;
    _ = try check(c.sigaction(@enumFromInt(@intCast(sig)), null, &old));
    return actionOf(old);
}
fn sigBlock(on: bool) void {
    var set = std.mem.zeroes(c.sigset_t);
    if (on) @memset(std.mem.asBytes(&set), 0xFF);
    _ = c.sigprocmask(SIG.SETMASK, &set, null);
}
fn sigSuspend() void {
    const none = std.mem.zeroes(c.sigset_t);
    if (mac) {
        _ = suspend_c.sigsuspend(&none);
    } else _ = linux.syscall2(.rt_sigsuspend, @intFromPtr(&none), @sizeOf(linux.sigset_t));
}

// ---- Files ----

fn chdir(path: [:0]const u8) Error!void {
    _ = try check(c.chdir(path));
}
fn getcwd(buf: []u8) Error![]const u8 {
    if (mac) {
        const p = std.c.getcwd(buf.ptr, buf.len) orelse return errorOf(std.c.errno(@as(c_int, -1)));
        return std.mem.sliceTo(p[0..buf.len], 0);
    }
    _ = try check(linux.getcwd(buf.ptr, buf.len));
    const p = std.mem.sliceTo(buf, 0);
    // Linux says "(unreachable)" of a directory outside the root.
    return if (p.len > 0 and p[0] == '/') p else error.NoEnt;
}

fn kindOf(mode: u32) sysm.Kind {
    return switch (mode & 0o170000) {
        0o100000 => .file,
        0o040000 => .dir,
        0o020000 => .char,
        0o060000 => .block,
        0o010000 => .fifo,
        0o120000 => .link,
        0o140000 => .socket,
        else => .unknown,
    };
}

fn statAt(dir: Fd, path: [*:0]const u8, flags: u32) Error!sysm.Stat {
    if (mac) {
        var st: std.c.Stat = undefined;
        _ = try check(std.c.fstatat(dir, path, &st, flags));
        return .{
            .kind = kindOf(st.mode),
            .mode = st.mode,
            .size = @intCast(@max(st.size, 0)),
            .dev = @as(u32, @bitCast(st.dev)),
            .ino = st.ino,
            .uid = st.uid,
            .gid = st.gid,
            .mtime_s = st.mtimespec.sec,
            .mtime_ns = st.mtimespec.nsec,
        };
    }
    var st = std.mem.zeroes(linux.Statx);
    _ = try check(linux.statx(dir, path, flags, linux.STATX.BASIC_STATS, &st));
    return .{
        .kind = kindOf(st.mode),
        .mode = st.mode,
        .size = st.size,
        .dev = @as(u64, st.dev_major) << 32 | st.dev_minor,
        .ino = st.ino,
        .uid = st.uid,
        .gid = st.gid,
        .mtime_s = st.mtime.sec,
        .mtime_ns = st.mtime.nsec,
    };
}
fn stat(path: [:0]const u8, follow: bool) Error!sysm.Stat {
    return statAt(c.AT.FDCWD, path, if (follow) 0 else c.AT.SYMLINK_NOFOLLOW);
}
fn fstat(fd: Fd) Error!sysm.Stat {
    if (!mac) return statAt(fd, "", linux.AT.EMPTY_PATH);
    var st: std.c.Stat = undefined;
    _ = try check(std.c.fstat(fd, &st));
    return .{ .kind = kindOf(st.mode), .mode = st.mode, .size = @intCast(@max(st.size, 0)), .dev = @as(u32, @bitCast(st.dev)), .ino = st.ino, .uid = st.uid, .gid = st.gid, .mtime_s = 0, .mtime_ns = 0 };
}

fn access(path: [:0]const u8, mode: u3) bool {
    if (mac) return std.c.faccessat(std.c.AT.FDCWD, path, mode, std.c.AT.EACCESS) == 0;
    const at: usize = @bitCast(@as(isize, linux.AT.FDCWD));
    const r = linux.syscall4(.faccessat2, at, @intFromPtr(path.ptr), mode, 0x200);
    // Before Linux 5.8 the check is with the real ids.
    if (linux.errno(r) == .NOSYS) return linux.errno(linux.faccessat(linux.AT.FDCWD, path, mode, 0)) == .SUCCESS;
    return linux.errno(r) == .SUCCESS;
}

fn umask(mask: u32) u32 {
    if (mac) return std.c.umask(@intCast(mask));
    return @intCast(linux.syscall1(.umask, mask));
}

fn listDir(path: [:0]const u8, ctx: *anyopaque, each: *const fn (*anyopaque, []const u8) bool) Error!void {
    if (mac) {
        const d = std.c.opendir(path) orelse return errorOf(std.c.errno(@as(c_int, -1)));
        defer _ = std.c.closedir(d);
        while (std.c.readdir(d)) |e| {
            const name: [*:0]const u8 = @ptrCast(&e.name);
            if (!each(ctx, std.mem.span(name))) return;
        }
        return;
    }
    const fd = try open(path, .{ .directory = true, .cloexec = true }, 0);
    defer close(fd);
    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const n = try check(linux.getdents64(fd, &buf, buf.len));
        if (n == 0) return;
        var i: usize = 0;
        // ino 8, off 8, reclen 2, type 1, name.
        while (i + 19 < n) {
            const len = std.mem.readInt(u16, buf[i + 16 ..][0..2], .native);
            if (len < 20 or i + len > n) return;
            if (!each(ctx, std.mem.sliceTo(buf[i + 19 .. i + len], 0))) return;
            i += len;
        }
    }
}

fn unlink(path: [:0]const u8) void {
    _ = if (mac) std.c.unlink(path) else linux.unlinkat(linux.AT.FDCWD, path, 0);
}

fn homeOf(user: []const u8, out: []u8) ?[]const u8 {
    if (mac) {
        var name: [256:0]u8 = undefined;
        if (user.len >= name.len) return null;
        @memcpy(name[0..user.len], user);
        name[user.len] = 0;
        const pw = std.c.getpwnam(name[0..user.len :0]) orelse return null;
        const dir = std.mem.span(pw.dir orelse return null);
        if (dir.len > out.len) return null;
        @memcpy(out[0..dir.len], dir);
        return out[0..dir.len];
    }
    const fd = open("/etc/passwd", .{ .cloexec = true, .noctty = true }, 0) catch return null;
    defer close(fd);
    // name:password:uid:gid:gecos:home:shell, matched as it streams by.
    var buf: [1024]u8 = undefined;
    var field: usize = 0;
    var at: usize = 0;
    var match = true;
    var len: usize = 0;
    while (true) {
        const n = read(fd, &buf) catch |e| if (e == error.Intr) continue else return null;
        if (n == 0) return null;
        for (buf[0..n]) |b| {
            if (b == ':' or b == '\n') {
                if (field == 0 and at != user.len) match = false;
                if (field == 5 and match and len <= out.len) return out[0..len];
                field += 1;
                at = 0;
                len = 0;
                if (b == '\n') {
                    field = 0;
                    match = true;
                }
                continue;
            }
            if (field == 0) {
                if (at >= user.len or user[at] != b) match = false;
                at += 1;
            } else if (field == 5) {
                if (len < out.len) out[len] = b;
                len += 1;
            }
        }
    }
}

// ---- Time and limits ----

fn hundredths(t: anytype) u64 {
    return @as(u64, @intCast(@max(t.sec, 0))) * 100 + @as(u64, @intCast(@max(t.usec, 0))) / 10_000;
}
fn times() sysm.Times {
    var self = std.mem.zeroes(c.rusage);
    var kids = std.mem.zeroes(c.rusage);
    _ = c.getrusage(0, &self);
    _ = c.getrusage(-1, &kids);
    return .{ .user = hundredths(self.utime), .system = hundredths(self.stime), .child_user = hundredths(kids.utime), .child_system = hundredths(kids.stime) };
}
fn now() i64 {
    var ts: c.timespec = undefined;
    _ = check(c.clock_gettime(.REALTIME, &ts)) catch return 0;
    return ts.sec;
}

fn resource(which: u8) Error!c.rlimit_resource {
    return switch (which) {
        't' => .CPU,
        'f' => .FSIZE,
        'd' => .DATA,
        's' => .STACK,
        'c' => .CORE,
        'm' => .RSS,
        'l' => .MEMLOCK,
        'p' => .NPROC,
        'n' => .NOFILE,
        'v' => c.rlimit_resource.AS,
        else => error.Inval,
    };
}
const no_limit: u64 = if (mac) (1 << 63) - 1 else std.math.maxInt(u64);
fn getLimit(which: u8) Error!sysm.Limit {
    const r = try resource(which);
    var l: c.rlimit = undefined;
    _ = try check(if (mac) std.c.getrlimit(r, &l) else linux.prlimit(0, r, null, &l));
    return .{ .soft = if (l.cur >= no_limit) null else l.cur, .hard = if (l.max >= no_limit) null else l.max };
}
fn setLimit(which: u8, to: sysm.Limit) Error!void {
    const r = try resource(which);
    const l: c.rlimit = .{ .cur = @min(to.soft orelse no_limit, no_limit), .max = @min(to.hard orelse no_limit, no_limit) };
    _ = try check(if (mac) std.c.setrlimit(r, &l) else linux.prlimit(0, r, &l, null));
}

// ---- The terminal ----

var before_raw: ?c.termios = null;
var saved: ?c.termios = null;

fn rawMode(fd: Fd, on: bool) Error!void {
    if (!on) {
        if (before_raw) |*t| _ = c.tcsetattr(fd, .NOW, t);
        before_raw = null;
        return;
    }
    if (before_raw != null) return;
    var t = getattr(fd) orelse return error.NotTty;
    before_raw = t;
    t.lflag.ICANON = false;
    t.lflag.ECHO = false;
    t.lflag.ISIG = false;
    t.lflag.IEXTEN = false;
    t.iflag.ICRNL = false;
    t.iflag.INLCR = false;
    t.iflag.IXON = false;
    t.cc[@intFromEnum(c.V.MIN)] = 1;
    t.cc[@intFromEnum(c.V.TIME)] = 0;
    _ = try check(c.tcsetattr(fd, .NOW, &t));
}
fn saveTty(fd: Fd) void {
    saved = getattr(fd);
}
fn restoreTty(fd: Fd) void {
    const old = blockTtou();
    defer unblock(old);
    if (saved) |*t| _ = c.tcsetattr(fd, .NOW, t);
}
fn winsize(fd: Fd) ?sysm.Winsize {
    var w = std.mem.zeroes(std.posix.winsize);
    if (mac) {
        if (std.c.ioctl(fd, 0x40087468, &w) != 0) return null;
    } else if (linux.errno(linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&w))) != .SUCCESS) return null;
    return .{ .rows = w.row, .cols = w.col };
}
fn poll(fd: Fd, ms: i32) bool {
    var p = [1]c.pollfd{.{ .fd = fd, .events = 1, .revents = 0 }};
    return (check(c.poll(&p, 1, ms)) catch 0) > 0;
}

fn waitRead(fd: Fd) void {
    const none = std.mem.zeroes(c.sigset_t);
    if (mac) {
        // It has no ppoll. Descriptors here are far below the 1024 of an fd_set.
        var set: [32]u32 = @splat(0);
        if (fd < 0 or fd >= 1024) return;
        const n: u32 = @bitCast(fd);
        set[n / 32] = @as(u32, 1) << @as(u5, @truncate(n));
        _ = suspend_c.pselect(fd + 1, &set, null, null, null, &none);
        return;
    }
    var p = [1]c.pollfd{.{ .fd = fd, .events = 1, .revents = 0 }};
    _ = linux.syscall5(.ppoll, @intFromPtr(&p), 1, 0, @intFromPtr(&none), @sizeOf(linux.sigset_t));
}

fn signal(comptime n: u8, comptime name: []const u8) sysm.Signal {
    return .{ .num = n, .name = name };
}
const signals_linux = [_]sysm.Signal{
    signal(1, "HUP"),   signal(2, "INT"),     signal(3, "QUIT"),  signal(4, "ILL"),     signal(5, "TRAP"),  signal(6, "ABRT"),
    signal(7, "BUS"),   signal(8, "FPE"),     signal(9, "KILL"),  signal(10, "USR1"),   signal(11, "SEGV"), signal(12, "USR2"),
    signal(13, "PIPE"), signal(14, "ALRM"),   signal(15, "TERM"), signal(16, "STKFLT"), signal(17, "CHLD"), signal(18, "CONT"),
    signal(19, "STOP"), signal(20, "TSTP"),   signal(21, "TTIN"), signal(22, "TTOU"),   signal(23, "URG"),  signal(24, "XCPU"),
    signal(25, "XFSZ"), signal(26, "VTALRM"), signal(27, "PROF"), signal(28, "WINCH"),  signal(29, "IO"),   signal(30, "PWR"),
    signal(31, "SYS"),
};
const signals_mac = [_]sysm.Signal{
    signal(1, "HUP"),   signal(2, "INT"),     signal(3, "QUIT"),  signal(4, "ILL"),    signal(5, "TRAP"),  signal(6, "ABRT"),
    signal(7, "EMT"),   signal(8, "FPE"),     signal(9, "KILL"),  signal(10, "BUS"),   signal(11, "SEGV"), signal(12, "SYS"),
    signal(13, "PIPE"), signal(14, "ALRM"),   signal(15, "TERM"), signal(16, "URG"),   signal(17, "STOP"), signal(18, "TSTP"),
    signal(19, "CONT"), signal(20, "CHLD"),   signal(21, "TTIN"), signal(22, "TTOU"),  signal(23, "IO"),   signal(24, "XCPU"),
    signal(25, "XFSZ"), signal(26, "VTALRM"), signal(27, "PROF"), signal(28, "WINCH"), signal(29, "INFO"), signal(30, "USR1"),
    signal(31, "USR2"),
};

pub const sys: sysm.Sys = .{
    .signals = if (mac) &signals_mac else &signals_linux,
    .n = if (mac)
        .{ .int = 2, .quit = 3, .term = 15, .hup = 1, .pipe = 13, .kill = 9, .stop = 17, .cont = 19, .chld = 20, .tstp = 18, .ttin = 21, .ttou = 22, .winch = 28 }
    else
        .{ .int = 2, .quit = 3, .term = 15, .hup = 1, .pipe = 13, .kill = 9, .stop = 19, .cont = 18, .chld = 17, .tstp = 20, .ttin = 21, .ttou = 22, .winch = 28 },
    .read = read,
    .write = write,
    .open = open,
    .close = close,
    .dup2 = dup2,
    .dupHigh = dupHigh,
    .setCloexec = setCloexec,
    .fdCloexec = fdCloexec,
    .fdMode = fdMode,
    .pipe = pipe,
    .seekBy = seekBy,
    .isatty = isatty,
    .fork = fork,
    .exec = exec,
    .exit = exit,
    .wait = wait,
    .getpid = getpid,
    .getppid = getppid,
    .getuid = getuid,
    .getgid = getgid,
    .getpgrp = getpgrp,
    .setpgid = setpgid,
    .tcgetpgrp = tcgetpgrp,
    .tcsetpgrp = tcsetpgrp,
    .kill = kill,
    .sigaction = sigaction,
    .sigQuery = sigQuery,
    .sigBlock = sigBlock,
    .sigSuspend = sigSuspend,
    .chdir = chdir,
    .getcwd = getcwd,
    .stat = stat,
    .fstat = fstat,
    .access = access,
    .umask = umask,
    .listDir = listDir,
    .unlink = unlink,
    .homeOf = homeOf,
    .times = times,
    .now = now,
    .getLimit = getLimit,
    .setLimit = setLimit,
    .rawMode = rawMode,
    .saveTty = saveTty,
    .restoreTty = restoreTty,
    .winsize = winsize,
    .poll = poll,
    .waitRead = waitRead,
};

/// Bytes of native stack this process may use.
pub fn stackSize() usize {
    const l = getLimit('s') catch return 8 << 20;
    return @intCast(@min(l.soft orelse 64 << 20, 64 << 20));
}
