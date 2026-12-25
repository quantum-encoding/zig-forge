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

const mac_c = struct {
    extern "c" fn sigsuspend(*const std.c.sigset_t) c_int;
    extern "c" fn pselect(c_int, ?*[32]u32, ?*[32]u32, ?*[32]u32, ?*const std.c.timespec, *const std.c.sigset_t) c_int;
    extern "c" fn mkfifo([*:0]const u8, std.c.mode_t) c_int;
    extern "c" fn getloadavg([*]f64, c_int) c_int;
    extern "c" fn ttyname_r(Fd, [*]u8, usize) c_int;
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
        .TXTBSY => error.TextBusy,
        .FBIG => error.FBig,
        .NOSPC => error.NoSpace,
        .ROFS => error.ROFs,
        .PIPE => error.Pipe,
        .NAMETOOLONG => error.NameTooLong,
        .LOOP => error.Loop,
        .NOSYS => error.NoSys,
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
        .NONBLOCK = o.nonblock,
        .CLOEXEC = true,
        .NOCTTY = true,
    };
    while (true) {
        const r = if (mac) std.c.open(path, flags, mode) else linux.openat(linux.AT.FDCWD, path, flags, mode);
        return @intCast(check(r) catch |e| {
            if (e == error.Intr and sysm.pendingSignal() == 0) continue;
            return e;
        });
    }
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
fn setCloexec(fd: Fd, on: bool) void {
    _ = fcntl(fd, c.F.SETFD, @intFromBool(on)) catch {};
}
fn setNonblock(fd: Fd) void {
    const flags = fcntl(fd, c.F.GETFL, 0) catch return;
    const bit: usize = if (mac) 4 else 0o4000;
    _ = fcntl(fd, c.F.SETFL, flags | bit) catch {};
}
fn pipe() Error![2]Fd {
    var p: [2]Fd = undefined;
    if (mac) {
        _ = try check(std.c.pipe(&p));
        setCloexec(p[0], true);
        setCloexec(p[1], true);
    } else _ = try check(linux.pipe2(&p, .{ .CLOEXEC = true }));
    return p;
}
fn rewind(fd: Fd) Error!void {
    _ = try check(if (mac) std.c.lseek(fd, 0, 0) else linux.lseek(fd, 0, 0));
}
fn truncate(fd: Fd) Error!void {
    _ = try check(c.ftruncate(fd, 0));
}
fn lock(fd: Fd, on: bool) void {
    // LOCK_EX is 2 and LOCK_UN is 8 on both.
    while (true) {
        const r = if (mac) std.c.flock(fd, if (on) 2 else 8) else linux.syscall2(.flock, @intCast(fd), if (on) 2 else 8);
        _ = check(r) catch |e| if (e == error.Intr) continue;
        return;
    }
}
fn isatty(fd: Fd) bool {
    var t: c.termios = undefined;
    _ = check(c.tcgetattr(fd, &t)) catch return false;
    return true;
}
fn ttyName(fd: Fd, buf: []u8) ?[]const u8 {
    if (!isatty(fd)) return null;
    if (mac) {
        if (mac_c.ttyname_r(fd, buf.ptr, buf.len) != 0) return null;
        return std.mem.sliceTo(buf, 0);
    }
    var link: [32]u8 = undefined;
    const path = std.fmt.bufPrint(&link, "/proc/self/fd/{d}\x00", .{fd}) catch return null;
    return readlink(path[0 .. path.len - 1 :0], buf) catch null;
}

// ---- Signals ----

const fatal = [_]SIG{ .HUP, .INT, .QUIT, .TERM };
/// As it was when make began; what children get.
var first_mask = std.mem.zeroes(c.sigset_t);

fn onFatal(sig: SIG) callconv(.c) void {
    @as(*volatile u8, &sysm.fatal_signal).* = @intCast(@intFromEnum(sig));
}
fn onChild(_: SIG) callconv(.c) void {}

fn addSignal(set: *c.sigset_t, sig: SIG) void {
    if (mac) _ = std.c.sigaddset(set, sig) else linux.sigaddset(set, sig);
}
fn setMask(set: *const c.sigset_t, old: ?*c.sigset_t) void {
    _ = c.sigprocmask(SIG.SETMASK, set, old);
}

/// SIGCHLD stays blocked but in `pause`, so that a child that ends just before is noticed.
fn catchSignals() void {
    var old: c.Sigaction = undefined;
    // No SA_RESTART: a signal must end what blocks.
    var act: c.Sigaction = .{ .handler = .{ .handler = onFatal }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 };
    for (fatal) |s| {
        _ = c.sigaction(s, null, &old);
        if (old.handler.handler != SIG.IGN) _ = c.sigaction(s, &act, null);
    }
    act.handler = .{ .handler = onChild };
    _ = c.sigaction(SIG.CHLD, &act, null);
    var block = std.mem.zeroes(c.sigset_t);
    addSignal(&block, SIG.CHLD);
    _ = c.sigprocmask(SIG.BLOCK, &block, &first_mask);
}

fn raise(sig: u8) noreturn {
    const act: c.Sigaction = .{ .handler = .{ .handler = SIG.DFL }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 };
    _ = c.sigaction(@enumFromInt(sig), &act, null);
    const none = std.mem.zeroes(c.sigset_t);
    setMask(&none, null);
    _ = c.kill(c.getpid(), @enumFromInt(sig));
    exit(128 +| sig);
}
fn kill(pid: Pid, sig: u8) void {
    _ = c.kill(pid, @enumFromInt(sig));
}

fn pause(fd: Fd, ms: i32) bool {
    var all = std.mem.zeroes(c.sigset_t);
    addSignal(&all, SIG.CHLD);
    for (fatal) |s| addSignal(&all, s);
    var before: c.sigset_t = undefined;
    _ = c.sigprocmask(SIG.BLOCK, &all, &before);
    defer setMask(&before, null);
    if (sysm.pendingSignal() != 0) return false;
    var open_mask = first_mask;
    if (mac) {
        _ = std.c.sigdelset(&open_mask, SIG.CHLD);
    } else {
        const word = &open_mask[0];
        word.* &= ~(@as(@TypeOf(word.*), 1) << @intCast(@intFromEnum(SIG.CHLD) - 1));
    }
    const ts: c.timespec = .{ .sec = @divTrunc(@max(ms, 0), 1000), .nsec = @as(isize, @rem(@max(ms, 0), 1000)) * 1_000_000 };
    if (mac) {
        // It has no ppoll. Descriptors here are far below the 1024 of an fd_set.
        var set: [32]u32 = @splat(0);
        const has = fd >= 0 and fd < 1024;
        if (has) {
            const n: u32 = @bitCast(fd);
            set[n / 32] = @as(u32, 1) << @as(u5, @truncate(n));
        }
        return mac_c.pselect(if (has) fd + 1 else 0, if (has) &set else null, null, null, if (ms < 0) null else &ts, &open_mask) > 0;
    }
    if (fd < 0 and ms < 0) {
        _ = linux.syscall2(.rt_sigsuspend, @intFromPtr(&open_mask), linux.NSIG / 8);
        return false;
    }
    var p = [1]c.pollfd{.{ .fd = fd, .events = 1, .revents = 0 }};
    const r = linux.syscall5(.ppoll, @intFromPtr(&p), @intFromBool(fd >= 0), if (ms < 0) 0 else @intFromPtr(&ts), @intFromPtr(&open_mask), linux.NSIG / 8);
    return (check(r) catch 0) > 0;
}

const signal_names_linux = [_][]const u8{
    "",                         "Hangup",                   "Interrupt",             "Quit",
    "Illegal instruction",      "Trace/breakpoint trap",    "Aborted",               "Bus error",
    "Floating point exception", "Killed",                   "User defined signal 1", "Segmentation fault",
    "User defined signal 2",    "Broken pipe",              "Alarm clock",           "Terminated",
    "Stack fault",              "Child exited",             "Continued",             "Stopped (signal)",
    "Stopped",                  "Stopped (tty input)",      "Stopped (tty output)",  "Urgent I/O condition",
    "CPU time limit exceeded",  "File size limit exceeded", "Virtual timer expired", "Profiling timer expired",
    "Window changed",           "I/O possible",             "Power failure",         "Bad system call",
};
const signal_names_mac = [_][]const u8{
    "",                         "Hangup",                  "Interrupt",             "Quit",
    "Illegal instruction",      "Trace/BPT trap",          "Abort trap",            "EMT trap",
    "Floating point exception", "Killed",                  "Bus error",             "Segmentation fault",
    "Bad system call",          "Broken pipe",             "Alarm clock",           "Terminated",
    "Urgent I/O condition",     "Suspended (signal)",      "Suspended",             "Continued",
    "Child exited",             "Stopped (tty input)",     "Stopped (tty output)",  "I/O possible",
    "Cputime limit exceeded",   "Filesize limit exceeded", "Virtual timer expired", "Profiling timer expired",
    "Window size changes",      "Information request",     "User defined signal 1", "User defined signal 2",
};
fn signalName(sig: u8) []const u8 {
    const names: []const []const u8 = if (mac) &signal_names_mac else &signal_names_linux;
    return if (sig < names.len) names[sig] else "Real-time signal";
}

// ---- Processes ----

fn exit(code: u8) noreturn {
    if (mac) std.c._exit(code) else linux.exit_group(code);
}

fn tryPaths(s: *const sysm.Spawn, script: ?[:null]?[*:0]const u8) Error {
    var refused: ?Error = null;
    for (s.paths) |p| {
        _ = check(c.execve(p, s.argv.ptr, s.envp.ptr)) catch |e| switch (e) {
            error.NoEnt, error.NotDir => continue,
            // A name that may not be run does not hide a later one in $PATH.
            error.Access => {
                refused = e;
                continue;
            },
            error.NoExec => if (script) |v| {
                v[1] = p.ptr;
                _ = check(c.execve(s.shell, v.ptr, s.envp.ptr)) catch |x| return x;
            } else return e,
            else => return e,
        };
    }
    return refused orelse error.NoEnt;
}

/// `shell file arguments...`, for a script without `#!`.
fn scriptArgs(s: *const sysm.Spawn, buf: []?[*:0]const u8) ?[:null]?[*:0]const u8 {
    if (s.argv.len + 2 > buf.len or s.argv.len == 0) return null;
    buf[0] = s.shell.ptr;
    for (s.argv[1..], buf[2..][0 .. s.argv.len - 1]) |a, *b| b.* = a;
    buf[s.argv.len + 1] = null;
    return buf[0 .. s.argv.len + 1 :null];
}

fn exec(s: *const sysm.Spawn) Error {
    var buf: [1024]?[*:0]const u8 = undefined;
    setMask(&first_mask, null);
    return tryPaths(s, scriptArgs(s, &buf));
}

fn spawn(s: *const sysm.Spawn) Error!Pid {
    var buf: [1024]?[*:0]const u8 = undefined;
    const script = scriptArgs(s, &buf);
    const report = try pipe();
    const pid = check(c.fork()) catch |e| {
        close(report[0]);
        close(report[1]);
        return e;
    };
    if (pid == 0) {
        const e = child: {
            dup2(s.stdin, 0) catch |e| break :child e;
            dup2(s.stdout, 1) catch |e| break :child e;
            dup2(s.stderr, 2) catch |e| break :child e;
            for (s.keep) |fd| if (fd >= 0) setCloexec(fd, false);
            setMask(&first_mask, null);
            break :child tryPaths(s, script);
        };
        const code: u16 = @intFromError(e);
        _ = write(report[1], std.mem.asBytes(&code)) catch {};
        exit(127);
    }
    close(report[1]);
    defer close(report[0]);
    var code: u16 = 0;
    const n = while (true) break read(report[0], std.mem.asBytes(&code)) catch |e| if (e == error.Intr) continue else 0;
    if (n == 0) return @intCast(pid);
    var st: i32 = 0;
    while (true) {
        _ = check(c.wait4(@intCast(pid), @ptrCast(&st), 0, null)) catch |e| if (e == error.Intr) continue;
        break;
    }
    if (n != 2) return error.Other;
    return @as(Error, @errorCast(@errorFromInt(code)));
}

fn wait(block: bool) Error!?sysm.Wait {
    while (true) {
        var st: i32 = 0;
        const pid = check(c.wait4(-1, @ptrCast(&st), 1, null)) catch |e| if (e == error.Intr) 0 else return e;
        if (pid == 0) {
            if (sysm.pendingSignal() != 0) return error.Intr;
            if (!block) return null;
            _ = pause(-1, -1);
            continue;
        }
        const s: u32 = @bitCast(st);
        const low: u8 = @intCast(s & 0x7F);
        const status: sysm.Status = if (low == 0)
            .{ .exited = @truncate(s >> 8) }
        else if (low == 0x7F)
            continue
        else
            .{ .signaled = .{ .sig = low, .core = s & 0x80 != 0 } };
        return .{ .pid = @intCast(pid), .status = status };
    }
}
fn getpid() Pid {
    return c.getpid();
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
fn nanoseconds(t: anytype) i64 {
    return (@as(i64, @intCast(t.sec)) *| 1_000_000_000) +| @as(i64, @intCast(t.nsec));
}
fn fromMac(st: std.c.Stat) sysm.Stat {
    return .{
        .kind = kindOf(st.mode),
        .mode = st.mode,
        .size = @intCast(@max(st.size, 0)),
        .dev = @as(u32, @bitCast(st.dev)),
        .ino = st.ino,
        .mtime = nanoseconds(st.mtimespec),
    };
}
fn statx(dir: Fd, path: [*:0]const u8, flags: u32) Error!sysm.Stat {
    var st = std.mem.zeroes(linux.Statx);
    _ = try check(linux.statx(dir, path, flags, linux.STATX.BASIC_STATS, &st));
    return .{
        .kind = kindOf(st.mode),
        .mode = st.mode,
        .size = st.size,
        .dev = @as(u64, st.dev_major) << 32 | st.dev_minor,
        .ino = st.ino,
        .mtime = nanoseconds(st.mtime),
    };
}
fn stat(path: [:0]const u8, follow: bool) Error!sysm.Stat {
    const flags: u32 = if (follow) 0 else c.AT.SYMLINK_NOFOLLOW;
    if (!mac) return statx(linux.AT.FDCWD, path, flags);
    var st: std.c.Stat = undefined;
    _ = try check(std.c.fstatat(std.c.AT.FDCWD, path, &st, flags));
    return fromMac(st);
}
fn fstat(fd: Fd) Error!sysm.Stat {
    if (!mac) return statx(fd, "", linux.AT.EMPTY_PATH);
    var st: std.c.Stat = undefined;
    _ = try check(std.c.fstat(fd, &st));
    return fromMac(st);
}
fn readlink(path: [:0]const u8, buf: []u8) Error![]const u8 {
    const n = try check(if (mac) std.c.readlink(path, buf.ptr, buf.len) else linux.readlinkat(linux.AT.FDCWD, path, buf.ptr, buf.len));
    return buf[0..n];
}

fn listDir(path: [:0]const u8, ctx: *anyopaque, each: *const fn (*anyopaque, []const u8) void) Error!void {
    if (mac) {
        const d = std.c.opendir(path) orelse return errorOf(std.c.errno(@as(c_int, -1)));
        defer _ = std.c.closedir(d);
        while (std.c.readdir(d)) |e| {
            const name: [*:0]const u8 = @ptrCast(&e.name);
            each(ctx, std.mem.span(name));
        }
        return;
    }
    const flags: linux.O = .{ .DIRECTORY = true, .CLOEXEC = true };
    const fd: Fd = @intCast(try check(linux.openat(linux.AT.FDCWD, path, flags, 0)));
    defer close(fd);
    var buf: [8192]u8 align(8) = undefined;
    while (true) {
        const n = try check(linux.getdents64(fd, &buf, buf.len));
        if (n == 0) return;
        var i: usize = 0;
        // ino 8, off 8, reclen 2, type 1, name.
        while (i + 19 < n) {
            const len = std.mem.readInt(u16, buf[i + 16 ..][0..2], .native);
            if (len < 20 or i + len > n) return;
            each(ctx, std.mem.sliceTo(buf[i + 19 .. i + len], 0));
            i += len;
        }
    }
}

fn unlink(path: [:0]const u8) Error!void {
    _ = try check(if (mac) std.c.unlink(path) else linux.unlinkat(linux.AT.FDCWD, path, 0));
}
fn mkfifo(path: [:0]const u8) Error!void {
    _ = try check(if (mac) mac_c.mkfifo(path, 0o600) else linux.mknodat(linux.AT.FDCWD, path, 0o010600, 0));
}
fn touch(path: [:0]const u8) Error!void {
    _ = try check(c.utimensat(c.AT.FDCWD, path, null, 0));
}

fn homeOf(user: []const u8, out: []u8) ?[]const u8 {
    if (mac) {
        var name: [256:0]u8 = undefined;
        if (user.len >= name.len) return null;
        @memcpy(name[0..user.len], user);
        name[user.len] = 0;
        const pw = (if (user.len == 0) std.c.getpwuid(std.c.getuid()) else std.c.getpwnam(name[0..user.len :0])) orelse return null;
        const dir = std.mem.span(pw.dir orelse return null);
        if (dir.len > out.len) return null;
        @memcpy(out[0..dir.len], dir);
        return out[0..dir.len];
    }
    const fd = open("/etc/passwd", .{}, 0) catch return null;
    defer close(fd);
    var id: [16]u8 = undefined;
    const uid = std.fmt.bufPrint(&id, "{d}", .{linux.getuid()}) catch return null;
    // name:password:uid:gid:gecos:home:shell
    const want: usize = if (user.len == 0) 2 else 0;
    const key = if (user.len == 0) uid else user;
    var line: [1024]u8 = undefined;
    var len: usize = 0;
    var buf: [1024]u8 = undefined;
    while (true) {
        const n = read(fd, &buf) catch return null;
        if (n == 0) return null;
        for (buf[0..n]) |b| {
            if (b != '\n') {
                if (len < line.len) line[len] = b;
                len += 1;
                continue;
            }
            const full = len <= line.len;
            const text = line[0..@min(len, line.len)];
            len = 0;
            if (!full) continue;
            var it = std.mem.splitScalar(u8, text, ':');
            var hit = false;
            var i: usize = 0;
            while (it.next()) |f| : (i += 1) {
                if (i == want) hit = std.mem.eql(u8, f, key);
                if (i == 5 and hit and f.len <= out.len) {
                    @memcpy(out[0..f.len], f);
                    return out[0..f.len];
                }
            }
        }
    }
}

fn now() i64 {
    var ts: c.timespec = undefined;
    _ = check(c.clock_gettime(.REALTIME, &ts)) catch return 0;
    return nanoseconds(ts);
}
fn loadAverage() ?f64 {
    if (mac) {
        var l: [1]f64 = undefined;
        return if (mac_c.getloadavg(&l, 1) == 1) l[0] else null;
    }
    const fd = open("/proc/loadavg", .{}, 0) catch return null;
    defer close(fd);
    var buf: [64]u8 = undefined;
    const n = read(fd, &buf) catch return null;
    return std.fmt.parseFloat(f64, std.mem.sliceTo(buf[0..n], ' ')) catch null;
}
fn random() u64 {
    var v: u64 = 0;
    if (mac) std.c.arc4random_buf(@ptrCast(&v), 8) else _ = linux.getrandom(@ptrCast(&v), 8, 0);
    return v;
}

pub const sys: sysm.Sys = .{
    .read = read,
    .write = write,
    .open = open,
    .close = close,
    .pipe = pipe,
    .setNonblock = setNonblock,
    .rewind = rewind,
    .truncate = truncate,
    .fstat = fstat,
    .lock = lock,
    .isatty = isatty,
    .ttyName = ttyName,
    .spawn = spawn,
    .exec = exec,
    .exit = exit,
    .raise = raise,
    .wait = wait,
    .pause = pause,
    .kill = kill,
    .catchSignals = catchSignals,
    .signalName = signalName,
    .getpid = getpid,
    .chdir = chdir,
    .getcwd = getcwd,
    .stat = stat,
    .readlink = readlink,
    .listDir = listDir,
    .unlink = unlink,
    .mkfifo = mkfifo,
    .touch = touch,
    .homeOf = homeOf,
    .now = now,
    .loadAverage = loadAverage,
    .random = random,
    .host = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag),
    .sig_term = @intCast(@intFromEnum(SIG.TERM)),
};

/// A program started with one of these closed would give its number to a file.
pub fn openStandard() void {
    for (0..3) |fd| {
        _ = fcntl(@intCast(fd), c.F.GETFD, 0) catch {
            const r = open("/dev/null", .{ .write = true }, 0) catch return;
            setCloexec(r, false);
        };
    }
}

/// Bytes of native stack this process may use.
pub fn stackSize() usize {
    var l: c.rlimit = undefined;
    _ = check(if (mac) std.c.getrlimit(.STACK, &l) else linux.prlimit(0, .STACK, null, &l)) catch return 8 << 20;
    return @intCast(@min(l.cur, 64 << 20));
}
