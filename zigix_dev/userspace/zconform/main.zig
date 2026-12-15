//! zconform: what Linux does for a few hundred system calls, and whether this
//! kernel does the same.
//!
//! One static binary with no libc. It runs unchanged on Linux and on Zigix.
//! Every check prints one line, `name=value`. On Linux, `zconform --record`
//! writes those lines down: that file is the expectation (`golden-<arch>.txt`,
//! built into the binary). Run with no arguments it makes the same calls,
//! compares, and reports every line that differs.
//!
//! Nothing here comes from this tree: system call numbers are Zig's own
//! Linux tables (std.os.linux.SYS), structures are laid out from the Linux
//! headers, and no expected value is written by hand.
//!
//! Every call goes through `zc_probe`, which also checks that the kernel
//! handed back the caller's registers: Linux changes the result register (and
//! rcx/r11 on x86_64) and nothing else, and compiled code depends on that.
//!
//! Checks run in groups, each in its own child with a time limit, so a call
//! that hangs or kills its caller costs one group, not the run.

const std = @import("std");
const builtin = @import("builtin");
const SYS = std.os.linux.SYS;

const is_x86 = builtin.cpu.arch == .x86_64;

comptime {
    asm (switch (builtin.cpu.arch) {
        .x86_64 =>
        \\.global zc_probe
        \\.type zc_probe, @function
        \\zc_probe:
        \\  push %rbx
        \\  push %rbp
        \\  push %r12
        \\  push %r13
        \\  push %r14
        \\  push %r15
        \\  push %rdx
        \\  mov %rdi, %rax
        \\  mov %rsi, %r11
        \\  mov 0(%r11), %rdi
        \\  mov 8(%r11), %rsi
        \\  mov 16(%r11), %rdx
        \\  mov 24(%r11), %r10
        \\  mov 32(%r11), %r8
        \\  mov 40(%r11), %r9
        \\  movabs $0x5a5a000000000001, %rbx
        \\  movabs $0x5a5a000000000002, %rbp
        \\  movabs $0x5a5a000000000003, %r12
        \\  movabs $0x5a5a000000000004, %r13
        \\  movabs $0x5a5a000000000005, %r14
        \\  movabs $0x5a5a000000000006, %r15
        \\  syscall
        \\  pop %rcx
        \\  mov %rax, 0(%rcx)
        \\  mov %rdi, 8(%rcx)
        \\  mov %rsi, 16(%rcx)
        \\  mov %rdx, 24(%rcx)
        \\  mov %r10, 32(%rcx)
        \\  mov %r8, 40(%rcx)
        \\  mov %r9, 48(%rcx)
        \\  mov %rbx, 56(%rcx)
        \\  mov %rbp, 64(%rcx)
        \\  mov %r12, 72(%rcx)
        \\  mov %r13, 80(%rcx)
        \\  mov %r14, 88(%rcx)
        \\  mov %r15, 96(%rcx)
        \\  pop %r15
        \\  pop %r14
        \\  pop %r13
        \\  pop %r12
        \\  pop %rbp
        \\  pop %rbx
        \\  ret
        \\.global zc_restorer
        \\.type zc_restorer, @function
        \\zc_restorer:
        \\  mov $15, %eax
        \\  syscall
        \\.global zc_entry
        \\.type zc_entry, @function
        \\zc_entry:
        \\  xor %ebp, %ebp
        \\  mov %rsp, %rdi
        \\  and $-16, %rsp
        \\  call zc_main
        ,
        .aarch64 =>
        \\.global zc_probe
        \\.type zc_probe, %function
        \\zc_probe:
        \\  stp x29, x30, [sp, #-112]!
        \\  stp x19, x20, [sp, #16]
        \\  stp x21, x22, [sp, #32]
        \\  stp x23, x24, [sp, #48]
        \\  stp x25, x26, [sp, #64]
        \\  stp x27, x28, [sp, #80]
        \\  str x2, [sp, #96]
        \\  mov x8, x0
        \\  mov x9, x1
        \\  ldr x0, [x9]
        \\  ldr x1, [x9, #8]
        \\  ldr x2, [x9, #16]
        \\  ldr x3, [x9, #24]
        \\  ldr x4, [x9, #32]
        \\  ldr x5, [x9, #40]
        \\  mov x6, #0x1006
        \\  mov x7, #0x1007
        \\  mov x9, #0x1009
        \\  mov x10, #0x100a
        \\  mov x11, #0x100b
        \\  mov x12, #0x100c
        \\  mov x13, #0x100d
        \\  mov x14, #0x100e
        \\  mov x15, #0x100f
        \\  mov x19, #0x1013
        \\  mov x20, #0x1014
        \\  mov x21, #0x1015
        \\  mov x22, #0x1016
        \\  mov x23, #0x1017
        \\  mov x24, #0x1018
        \\  mov x25, #0x1019
        \\  mov x26, #0x101a
        \\  mov x27, #0x101b
        \\  mov x28, #0x101c
        \\  svc #0
        \\  ldr x16, [sp, #96]
        \\  str x0, [x16]
        \\  str x1, [x16, #8]
        \\  str x2, [x16, #16]
        \\  str x3, [x16, #24]
        \\  str x4, [x16, #32]
        \\  str x5, [x16, #40]
        \\  str x6, [x16, #48]
        \\  str x7, [x16, #56]
        \\  str x8, [x16, #64]
        \\  str x9, [x16, #72]
        \\  str x10, [x16, #80]
        \\  str x11, [x16, #88]
        \\  str x12, [x16, #96]
        \\  str x13, [x16, #104]
        \\  str x14, [x16, #112]
        \\  str x15, [x16, #120]
        \\  str x19, [x16, #128]
        \\  str x20, [x16, #136]
        \\  str x21, [x16, #144]
        \\  str x22, [x16, #152]
        \\  str x23, [x16, #160]
        \\  str x24, [x16, #168]
        \\  str x25, [x16, #176]
        \\  str x26, [x16, #184]
        \\  str x27, [x16, #192]
        \\  str x28, [x16, #200]
        \\  ldp x19, x20, [sp, #16]
        \\  ldp x21, x22, [sp, #32]
        \\  ldp x23, x24, [sp, #48]
        \\  ldp x25, x26, [sp, #64]
        \\  ldp x27, x28, [sp, #80]
        \\  ldp x29, x30, [sp], #112
        \\  ret
        \\.global zc_entry
        \\.type zc_entry, %function
        \\zc_entry:
        \\  mov x29, #0
        \\  mov x30, #0
        \\  mov x0, sp
        \\  and sp, x0, #-16
        \\  bl zc_main
        ,
        else => @compileError("zconform: x86_64 and aarch64 only"),
    });
}

/// Make system call `nr` with `args`, and store every register the kernel
/// must hand back unchanged (and the result) in `out`.
extern fn zc_probe(nr: usize, args: *const [6]usize, out: *[32]usize) callconv(.c) usize;
extern fn zc_restorer() callconv(.c) void;

// ---------------------------------------------------------------- numbers

/// The number of the first of `names` that Zig's Linux table has for this
/// architecture (a call is spelled differently in some Zig versions).
fn nr(comptime names: []const []const u8) usize {
    inline for (names) |name| {
        if (@hasField(SYS, name)) return @intFromEnum(@field(SYS, name));
    }
    @compileError("no such system call here: " ++ names[0]);
}

const N = struct {
    const read = nr(&.{"read"});
    const write = nr(&.{"write"});
    const close = nr(&.{"close"});
    const pread64 = nr(&.{"pread64"});
    const pwrite64 = nr(&.{"pwrite64"});
    const readv = nr(&.{"readv"});
    const writev = nr(&.{"writev"});
    const lseek = nr(&.{"lseek"});
    const fsync = nr(&.{"fsync"});
    const fdatasync = nr(&.{"fdatasync"});
    const ftruncate = nr(&.{"ftruncate"});
    const truncate = nr(&.{"truncate"});
    const fstat = nr(&.{"fstat"});
    const newfstatat = nr(&.{ "newfstatat", "fstatat64", "fstatat" });
    const statx = nr(&.{"statx"});
    const getdents64 = nr(&.{"getdents64"});
    const fcntl = nr(&.{"fcntl"});
    const dup = nr(&.{"dup"});
    const dup3 = nr(&.{"dup3"});
    const ioctl = nr(&.{"ioctl"});
    const flock = nr(&.{"flock"});
    const fchmod = nr(&.{"fchmod"});
    const fchown = nr(&.{"fchown"});
    const fchdir = nr(&.{"fchdir"});
    const chdir = nr(&.{"chdir"});
    const getcwd = nr(&.{"getcwd"});
    const fstatfs = nr(&.{"fstatfs"});
    const fallocate = nr(&.{"fallocate"});
    const openat = nr(&.{"openat"});
    const mkdirat = nr(&.{"mkdirat"});
    const unlinkat = nr(&.{"unlinkat"});
    const renameat = nr(&.{"renameat"});
    const renameat2 = nr(&.{"renameat2"});
    const linkat = nr(&.{"linkat"});
    const symlinkat = nr(&.{"symlinkat"});
    const readlinkat = nr(&.{"readlinkat"});
    const fchmodat = nr(&.{"fchmodat"});
    const fchownat = nr(&.{"fchownat"});
    const faccessat = nr(&.{"faccessat"});
    const utimensat = nr(&.{"utimensat"});
    const pipe2 = nr(&.{"pipe2"});
    const ppoll = nr(&.{"ppoll"});
    const epoll_create1 = nr(&.{"epoll_create1"});
    const epoll_ctl = nr(&.{"epoll_ctl"});
    const epoll_pwait = nr(&.{"epoll_pwait"});
    const eventfd2 = nr(&.{"eventfd2"});
    const socket = nr(&.{"socket"});
    const socketpair = nr(&.{"socketpair"});
    const bind = nr(&.{"bind"});
    const listen = nr(&.{"listen"});
    const connect = nr(&.{"connect"});
    const accept = nr(&.{"accept"});
    const accept4 = nr(&.{"accept4"});
    const getsockname = nr(&.{"getsockname"});
    const getpeername = nr(&.{"getpeername"});
    const sendto = nr(&.{"sendto"});
    const recvfrom = nr(&.{"recvfrom"});
    const sendmsg = nr(&.{"sendmsg"});
    const recvmsg = nr(&.{"recvmsg"});
    const shutdown = nr(&.{"shutdown"});
    const setsockopt = nr(&.{"setsockopt"});
    const getsockopt = nr(&.{"getsockopt"});
    const mmap = nr(&.{"mmap"});
    const munmap = nr(&.{"munmap"});
    const mprotect = nr(&.{"mprotect"});
    const mremap = nr(&.{"mremap"});
    const madvise = nr(&.{"madvise"});
    const brk = nr(&.{"brk"});
    const clone = nr(&.{"clone"});
    const execve = nr(&.{"execve"});
    const exit_group = nr(&.{"exit_group"});
    const wait4 = nr(&.{"wait4"});
    const kill = nr(&.{"kill"});
    const tgkill = nr(&.{"tgkill"});
    const getpid = nr(&.{"getpid"});
    const getppid = nr(&.{"getppid"});
    const gettid = nr(&.{"gettid"});
    const getuid = nr(&.{"getuid"});
    const geteuid = nr(&.{"geteuid"});
    const getgid = nr(&.{"getgid"});
    const getegid = nr(&.{"getegid"});
    const getpgid = nr(&.{"getpgid"});
    const getsid = nr(&.{"getsid"});
    const umask = nr(&.{"umask"});
    const uname = nr(&.{"uname"});
    const sched_yield = nr(&.{"sched_yield"});
    const sched_getaffinity = nr(&.{"sched_getaffinity"});
    const rt_sigaction = nr(&.{"rt_sigaction"});
    const rt_sigprocmask = nr(&.{"rt_sigprocmask"});
    const rt_sigpending = nr(&.{"rt_sigpending"});
    const sigaltstack = nr(&.{"sigaltstack"});
    const setitimer = nr(&.{"setitimer"});
    const nanosleep = nr(&.{"nanosleep"});
    const clock_gettime = nr(&.{"clock_gettime"});
    const clock_getres = nr(&.{"clock_getres"});
    const clock_nanosleep = nr(&.{"clock_nanosleep"});
    const gettimeofday = nr(&.{"gettimeofday"});
    const getrandom = nr(&.{"getrandom"});
    const prlimit64 = nr(&.{"prlimit64"});
    const sysinfo = nr(&.{"sysinfo"});
    const getrusage = nr(&.{"getrusage"});
    const futex = nr(&.{"futex"});
    const set_tid_address = nr(&.{"set_tid_address"});
    const prctl = nr(&.{"prctl"});
};

// ---------------------------------------------------------------- the call

/// System call numbers after which a register came back changed (this group).
var reg_faults: [16]usize = undefined;
var reg_fault_count: usize = 0;

fn noteRegFault(n: usize) void {
    for (reg_faults[0..reg_fault_count]) |known| {
        if (known == n) return;
    }
    if (reg_fault_count < reg_faults.len) {
        reg_faults[reg_fault_count] = n;
        reg_fault_count += 1;
    }
}

fn sc(n: usize, a: [6]usize) isize {
    var out: [32]usize = undefined;
    const r = zc_probe(n, &a, &out);
    var ok = true;
    if (is_x86) {
        // rdi rsi rdx r10 r8 r9, then rbx rbp r12..r15.
        inline for (0..6) |i| ok = ok and out[1 + i] == a[i];
        inline for (0..6) |i| ok = ok and out[7 + i] == 0x5a5a000000000001 + i;
    } else {
        // x1..x5 are arguments; x6 x7 x9..x15 x19..x28 held markers; x8 the number.
        inline for (1..6) |i| ok = ok and out[i] == a[i];
        ok = ok and out[6] == 0x1006 and out[7] == 0x1007 and out[8] == n;
        inline for (9..16) |i| ok = ok and out[i] == 0x1000 + i;
        inline for (0..10) |i| ok = ok and out[16 + i] == 0x1013 + i;
    }
    if (!ok) noteRegFault(n);
    return @bitCast(r);
}

/// A system call argument: a pointer, or an integer of either sign.
fn u(x: anytype) usize {
    const T = @TypeOf(x);
    return switch (@typeInfo(T)) {
        .pointer => @intFromPtr(x),
        .comptime_int => @bitCast(@as(isize, x)),
        .int => |info| if (info.signedness == .signed) @bitCast(@as(isize, x)) else @as(usize, x),
        else => @compileError("zconform: not a system call argument: " ++ @typeName(T)),
    };
}

fn c0(n: usize) isize {
    return sc(n, .{ 0, 0, 0, 0, 0, 0 });
}
fn c1(n: usize, a: anytype) isize {
    return sc(n, .{ u(a), 0, 0, 0, 0, 0 });
}
fn c2(n: usize, a: anytype, b: anytype) isize {
    return sc(n, .{ u(a), u(b), 0, 0, 0, 0 });
}
fn c3(n: usize, a: anytype, b: anytype, c: anytype) isize {
    return sc(n, .{ u(a), u(b), u(c), 0, 0, 0 });
}
fn c4(n: usize, a: anytype, b: anytype, c: anytype, d: anytype) isize {
    return sc(n, .{ u(a), u(b), u(c), u(d), 0, 0 });
}
fn c5(n: usize, a: anytype, b: anytype, c: anytype, d: anytype, e: anytype) isize {
    return sc(n, .{ u(a), u(b), u(c), u(d), u(e), 0 });
}
fn c6(n: usize, a: anytype, b: anytype, c: anytype, d: anytype, e: anytype, f: anytype) isize {
    return sc(n, .{ u(a), u(b), u(c), u(d), u(e), u(f) });
}

// ---------------------------------------------------------------- constants

const AT_FDCWD: isize = -100;
const AT_SYMLINK_NOFOLLOW = 0x100;
const AT_REMOVEDIR = 0x200;
const AT_EMPTY_PATH = 0x1000;

const O_RDONLY = 0;
const O_WRONLY = 1;
const O_RDWR = 2;
const O_CREAT = 0o100;
const O_EXCL = 0o200;
const O_TRUNC = 0o1000;
const O_APPEND = 0o2000;
const O_NONBLOCK = 0o4000;
const O_CLOEXEC = 0o2000000;
// Two flags that differ between the architectures.
const O_DIRECTORY = if (is_x86) 0o200000 else 0o40000;
const O_NOFOLLOW = if (is_x86) 0o400000 else 0o100000;

const SEEK_SET = 0;
const SEEK_CUR = 1;
const SEEK_END = 2;

const F_DUPFD = 0;
const F_GETFD = 1;
const F_SETFD = 2;
const F_GETFL = 3;
const F_SETFL = 4;

const PROT_NONE = 0;
const PROT_READ = 1;
const PROT_WRITE = 2;
const PROT_EXEC = 4;
const MAP_SHARED = 1;
const MAP_PRIVATE = 2;
const MAP_FIXED = 0x10;
const MAP_ANONYMOUS = 0x20;

const SIGKILL = 9;
const SIGUSR1 = 10;
const SIGSEGV = 11;
const SIGPIPE = 13;
const SIGALRM = 14;
const SIGTERM = 15;
const SIGCHLD = 17;

const POLLIN = 1;
const POLLOUT = 4;
const POLLERR = 8;
const POLLHUP = 0x10;

const Timespec = extern struct { sec: i64 = 0, nsec: i64 = 0 };
const PollFd = extern struct { fd: i32, events: i16, revents: i16 = 0 };
const IoVec = extern struct { base: usize, len: usize };
const SockAddrIn = extern struct { family: u16 = 2, port: u16 = 0, addr: u32 = 0, zero: [8]u8 = @splat(0) };
/// The kernel's `struct sigaction` (not the C library's).
const KSigAction = extern struct { handler: usize, flags: usize, restorer: usize, mask: u64 };

const page = 4096;

// ---------------------------------------------------------------- output

/// Where a group's lines go: the pipe to the parent.
var out_fd: usize = 1;

fn writeAll(fd: usize, bytes: []const u8) void {
    var done: usize = 0;
    while (done < bytes.len) {
        const r = c3(N.write, fd, bytes.ptr + done, bytes.len - done);
        if (r <= 0) return;
        done += @intCast(r);
    }
}

fn put(name: []const u8, value: []const u8) void {
    var b: [320]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "{s}={s}\n", .{ name, value }) catch return;
    writeAll(out_fd, s);
}

fn errName(e: isize) []const u8 {
    return switch (e) {
        1 => "EPERM",
        2 => "ENOENT",
        3 => "ESRCH",
        4 => "EINTR",
        5 => "EIO",
        6 => "ENXIO",
        7 => "E2BIG",
        8 => "ENOEXEC",
        9 => "EBADF",
        10 => "ECHILD",
        11 => "EAGAIN",
        12 => "ENOMEM",
        13 => "EACCES",
        14 => "EFAULT",
        16 => "EBUSY",
        17 => "EEXIST",
        18 => "EXDEV",
        19 => "ENODEV",
        20 => "ENOTDIR",
        21 => "EISDIR",
        22 => "EINVAL",
        24 => "EMFILE",
        25 => "ENOTTY",
        27 => "EFBIG",
        28 => "ENOSPC",
        29 => "ESPIPE",
        30 => "EROFS",
        31 => "EMLINK",
        32 => "EPIPE",
        34 => "ERANGE",
        36 => "ENAMETOOLONG",
        38 => "ENOSYS",
        39 => "ENOTEMPTY",
        40 => "ELOOP",
        75 => "EOVERFLOW",
        88 => "ENOTSOCK",
        89 => "EDESTADDRREQ",
        90 => "EMSGSIZE",
        91 => "EPROTOTYPE",
        92 => "ENOPROTOOPT",
        93 => "EPROTONOSUPPORT",
        94 => "ESOCKTNOSUPPORT",
        95 => "EOPNOTSUPP",
        97 => "EAFNOSUPPORT",
        98 => "EADDRINUSE",
        99 => "EADDRNOTAVAIL",
        101 => "ENETUNREACH",
        104 => "ECONNRESET",
        106 => "EISCONN",
        107 => "ENOTCONN",
        110 => "ETIMEDOUT",
        111 => "ECONNREFUSED",
        115 => "EINPROGRESS",
        else => "",
    };
}

fn isErr(r: isize) bool {
    return r < 0 and r >= -4095;
}

fn resText(r: isize, b: *[32]u8, exact: bool) []const u8 {
    if (isErr(r)) {
        const name = errName(-r);
        if (name.len != 0) return name;
        return std.fmt.bufPrint(b, "E{d}", .{-r}) catch "E?";
    }
    if (!exact) return "ok";
    return std.fmt.bufPrint(b, "{d}", .{r}) catch "?";
}

/// `name=ok` for any success, else the error's name: for results that are a
/// descriptor, an address or a process id.
fn E(name: []const u8, r: isize) void {
    var b: [32]u8 = undefined;
    put(name, resText(r, &b, false));
}

/// `name=<the number>`, or the error's name.
fn V(name: []const u8, r: isize) void {
    var b: [32]u8 = undefined;
    put(name, resText(r, &b, true));
}

fn B(name: []const u8, yes: bool) void {
    put(name, if (yes) "yes" else "no");
}

fn O(name: []const u8, value: usize) void {
    var b: [32]u8 = undefined;
    put(name, std.fmt.bufPrint(&b, "0o{o}", .{value}) catch "?");
}

fn X(name: []const u8, value: usize) void {
    var b: [32]u8 = undefined;
    put(name, std.fmt.bufPrint(&b, "0x{x}", .{value}) catch "?");
}

// ---------------------------------------------------------------- helpers

fn exitNow(code: usize) noreturn {
    _ = c1(N.exit_group, code);
    while (true) {}
}

fn fork() isize {
    if (is_x86) return c0(nr(&.{"fork"}));
    return c5(N.clone, SIGCHLD, 0, 0, 0, 0);
}

fn close(fd: isize) void {
    _ = c1(N.close, fd);
}

fn openAt(path: [*:0]const u8, flags: usize, mode: usize) isize {
    return c4(N.openat, AT_FDCWD, path, flags, mode);
}

fn unlink(path: [*:0]const u8) void {
    _ = c3(N.unlinkat, AT_FDCWD, path, 0);
}

fn rmdir(path: [*:0]const u8) void {
    _ = c3(N.unlinkat, AT_FDCWD, path, AT_REMOVEDIR);
}

fn nowMs() i64 {
    var ts: Timespec = .{};
    _ = c2(N.clock_gettime, 1, &ts);
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

fn sleepMs(ms: i64) void {
    var ts: Timespec = .{ .sec = @divTrunc(ms, 1000), .nsec = @rem(ms, 1000) * 1_000_000 };
    _ = c2(N.nanosleep, &ts, 0);
}

/// Wait for `pid`; the raw status, or -1 if it did not end within `ms`
/// (it is killed then).
fn reap(pid: isize, ms: i64) i64 {
    var status: i32 = 0;
    const deadline = nowMs() + ms;
    while (true) {
        const r = c4(N.wait4, pid, &status, 1, 0);
        if (r == pid) return status;
        if (isErr(r)) return -2;
        if (nowMs() >= deadline) break;
        sleepMs(5);
    }
    _ = c2(N.kill, pid, SIGKILL);
    _ = c4(N.wait4, pid, &status, 0, 0);
    return -1;
}

/// How a child that ran `f` ended: "exit N", "signal N" or "timeout".
fn childEnd(name: []const u8, comptime f: fn () void) void {
    const pid = fork();
    if (pid == 0) {
        f();
        exitNow(0);
    }
    if (pid < 0) return E(name, pid);
    endText(name, reap(pid, 5000));
}

fn endText(name: []const u8, status: i64) void {
    var b: [32]u8 = undefined;
    if (status == -1) return put(name, "timeout");
    if (status < 0) return put(name, "lost");
    const s: u32 = @intCast(status);
    if (s & 0x7f == 0) {
        put(name, std.fmt.bufPrint(&b, "exit {d}", .{(s >> 8) & 0xff}) catch "?");
    } else {
        put(name, std.fmt.bufPrint(&b, "signal {d}", .{s & 0x7f}) catch "?");
    }
}

/// The size and mode of a path, by statx.
const Stx = struct { ok: bool, mode: u16 = 0, size: u64 = 0, nlink: u32 = 0 };
fn statx(dirfd: isize, path: [*:0]const u8, flags: usize) Stx {
    var b: [256]u8 = @splat(0);
    const r = c5(N.statx, dirfd, path, flags, 0x7ff, &b);
    if (r != 0) return .{ .ok = false };
    return .{
        .ok = true,
        .nlink = std.mem.readInt(u32, b[16..20], .little),
        .mode = std.mem.readInt(u16, b[28..30], .little),
        .size = std.mem.readInt(u64, b[40..48], .little),
    };
}

fn typeName(mode: u32) []const u8 {
    return switch (mode & 0o170000) {
        0o100000 => "file",
        0o040000 => "dir",
        0o120000 => "symlink",
        0o010000 => "fifo",
        0o020000 => "chardev",
        0o140000 => "socket",
        else => "other",
    };
}

var buf: [4096]u8 = undefined;

// ---------------------------------------------------------------- groups

/// Every call with an argument Linux refuses in one particular way: a call at
/// the wrong number, or not there at all, answers differently.
fn groupNumbers() void {
    var small: [64]u8 = undefined;
    var iov: IoVec = .{ .base = @intFromPtr(&small), .len = 8 };
    var len: u32 = 16;
    var ts: Timespec = .{};

    // A descriptor that is not open.
    E("nr.read.badfd", c3(N.read, -1, &small, 1));
    E("nr.write.badfd", c3(N.write, -1, &small, 1));
    E("nr.pread64.badfd", c4(N.pread64, -1, &small, 1, 0));
    E("nr.pwrite64.badfd", c4(N.pwrite64, -1, &small, 1, 0));
    E("nr.readv.badfd", c3(N.readv, -1, &iov, 1));
    E("nr.writev.badfd", c3(N.writev, -1, &iov, 1));
    E("nr.lseek.badfd", c3(N.lseek, -1, 0, SEEK_SET));
    E("nr.fsync.badfd", c1(N.fsync, -1));
    E("nr.fdatasync.badfd", c1(N.fdatasync, -1));
    E("nr.ftruncate.badfd", c2(N.ftruncate, -1, 0));
    E("nr.fstat.badfd", c2(N.fstat, -1, &buf));
    E("nr.getdents64.badfd", c3(N.getdents64, -1, &buf, 512));
    E("nr.fcntl.badfd", c3(N.fcntl, -1, F_GETFD, 0));
    E("nr.dup.badfd", c1(N.dup, -1));
    E("nr.dup3.badfd", c3(N.dup3, -1, 9, 0));
    E("nr.ioctl.badfd", c3(N.ioctl, -1, 0x5401, &buf));
    E("nr.flock.badfd", c2(N.flock, -1, 1));
    E("nr.fchmod.badfd", c2(N.fchmod, -1, 0o644));
    E("nr.fchown.badfd", c3(N.fchown, -1, 0, 0));
    E("nr.fchdir.badfd", c1(N.fchdir, -1));
    E("nr.fstatfs.badfd", c2(N.fstatfs, -1, &buf));
    E("nr.fallocate.badfd", c4(N.fallocate, -1, 0, 0, 4096));
    E("nr.close.badfd", c1(N.close, -1));
    E("nr.mmap.badfd", c6(N.mmap, 0, page, PROT_READ, MAP_PRIVATE, -1, 0));
    E("nr.epoll_ctl.badfd", c4(N.epoll_ctl, -1, 1, 0, &buf));
    E("nr.epoll_pwait.badfd", c6(N.epoll_pwait, -1, &buf, 1, 0, 0, 8));
    E("nr.bind.badfd", c3(N.bind, -1, &buf, 16));
    E("nr.listen.badfd", c2(N.listen, -1, 1));
    E("nr.connect.badfd", c3(N.connect, -1, &buf, 16));
    E("nr.accept.badfd", c3(N.accept, -1, 0, 0));
    E("nr.accept4.badfd", c4(N.accept4, -1, 0, 0, 0));
    E("nr.getsockname.badfd", c3(N.getsockname, -1, &buf, &len));
    E("nr.getpeername.badfd", c3(N.getpeername, -1, &buf, &len));
    E("nr.sendto.badfd", c6(N.sendto, -1, &small, 1, 0, 0, 0));
    E("nr.recvfrom.badfd", c6(N.recvfrom, -1, &small, 1, 0, 0, 0));
    E("nr.sendmsg.badfd", c3(N.sendmsg, -1, &buf, 0));
    E("nr.recvmsg.badfd", c3(N.recvmsg, -1, &buf, 0));
    E("nr.shutdown.badfd", c2(N.shutdown, -1, 0));
    E("nr.setsockopt.badfd", c5(N.setsockopt, -1, 1, 2, &len, 4));
    E("nr.getsockopt.badfd", c5(N.getsockopt, -1, 1, 3, &buf, &len));

    // A relative name under a directory descriptor that is not open.
    E("nr.openat.baddir", c4(N.openat, -1, "x", O_RDONLY, 0));
    E("nr.mkdirat.baddir", c3(N.mkdirat, -1, "x", 0o755));
    E("nr.unlinkat.baddir", c3(N.unlinkat, -1, "x", 0));
    E("nr.renameat.baddir", c4(N.renameat, -1, "x", -1, "y"));
    E("nr.renameat2.baddir", c5(N.renameat2, -1, "x", -1, "y", 0));
    E("nr.linkat.baddir", c5(N.linkat, -1, "x", -1, "y", 0));
    E("nr.symlinkat.baddir", c3(N.symlinkat, "t", -1, "y"));
    E("nr.readlinkat.baddir", c4(N.readlinkat, -1, "x", &buf, 64));
    E("nr.fchmodat.baddir", c3(N.fchmodat, -1, "x", 0o644));
    E("nr.fchownat.baddir", c5(N.fchownat, -1, "x", 0, 0, 0));
    E("nr.faccessat.baddir", c3(N.faccessat, -1, "x", 0));
    E("nr.utimensat.baddir", c4(N.utimensat, -1, "x", 0, 0));
    E("nr.newfstatat.baddir", c4(N.newfstatat, -1, "x", &buf, 0));
    E("nr.statx.baddir", c5(N.statx, -1, "x", 0, 0x7ff, &buf));

    // A name that is not there.
    E("nr.openat.noent", c4(N.openat, AT_FDCWD, "no-such-name", O_RDONLY, 0));
    E("nr.unlinkat.noent", c3(N.unlinkat, AT_FDCWD, "no-such-name", 0));
    E("nr.rmdir.noent", c3(N.unlinkat, AT_FDCWD, "no-such-name", AT_REMOVEDIR));
    E("nr.renameat.noent", c4(N.renameat, AT_FDCWD, "no-such-name", AT_FDCWD, "other"));
    E("nr.linkat.noent", c5(N.linkat, AT_FDCWD, "no-such-name", AT_FDCWD, "other", 0));
    E("nr.readlinkat.noent", c4(N.readlinkat, AT_FDCWD, "no-such-name", &buf, 64));
    E("nr.fchmodat.noent", c3(N.fchmodat, AT_FDCWD, "no-such-name", 0o644));
    E("nr.faccessat.noent", c3(N.faccessat, AT_FDCWD, "no-such-name", 0));
    E("nr.utimensat.noent", c4(N.utimensat, AT_FDCWD, "no-such-name", 0, 0));
    E("nr.newfstatat.noent", c4(N.newfstatat, AT_FDCWD, "no-such-name", &buf, 0));
    E("nr.statx.noent", c5(N.statx, AT_FDCWD, "no-such-name", 0, 0x7ff, &buf));
    E("nr.chdir.noent", c1(N.chdir, "no-such-name"));
    E("nr.truncate.noent", c2(N.truncate, "no-such-name", 0));
    E("nr.execve.noent", c3(N.execve, "no-such-name", 0, 0));

    // A name at an address nothing is mapped at.
    E("nr.openat.badptr", c4(N.openat, AT_FDCWD, 8, O_RDONLY, 0));
    E("nr.mkdirat.badptr", c3(N.mkdirat, AT_FDCWD, 8, 0o755));
    E("nr.unlinkat.badptr", c3(N.unlinkat, AT_FDCWD, 8, 0));
    E("nr.chdir.badptr", c1(N.chdir, 8));
    E("nr.statx.badptr", c5(N.statx, AT_FDCWD, 8, 0, 0x7ff, &buf));
    E("nr.write.badptr", c3(N.write, 1, 8, 4));
    E("nr.clock_gettime.badptr", c2(N.clock_gettime, 1, 8));
    E("nr.uname.badptr", c1(N.uname, 8));
    E("nr.nanosleep.badptr", c2(N.nanosleep, 8, 0));
    E("nr.pipe2.badptr", c2(N.pipe2, 8, 0));

    // Calls that answer the same way every time.
    E("nr.getpid", c0(N.getpid));
    E("nr.getppid", c0(N.getppid));
    E("nr.gettid", c0(N.gettid));
    V("nr.getuid", c0(N.getuid));
    V("nr.geteuid", c0(N.geteuid));
    V("nr.getgid", c0(N.getgid));
    V("nr.getegid", c0(N.getegid));
    E("nr.getpgid", c1(N.getpgid, 0));
    E("nr.getsid", c1(N.getsid, 0));
    V("nr.sched_yield", c0(N.sched_yield));
    V("nr.uname", c1(N.uname, &buf));
    {
        const old = c1(N.umask, 0o027);
        O("nr.umask.second", @intCast(c1(N.umask, @as(usize, @intCast(old)))));
    }
    V("nr.clock_gettime.badclock", c2(N.clock_gettime, 99, &ts));
    V("nr.clock_getres", c2(N.clock_getres, 1, &ts));
    {
        var bad: Timespec = .{ .sec = 0, .nsec = 2_000_000_000 };
        V("nr.nanosleep.badnsec", c2(N.nanosleep, &bad, 0));
    }
    V("nr.gettimeofday", c2(N.gettimeofday, &buf, 0));
    V("nr.kill.nobody", c2(N.kill, 0x3ffffff0, 0));
    V("nr.kill.self.sig0", c2(N.kill, @as(usize, @intCast(c0(N.getpid))), 0));
    V("nr.kill.badsig", c2(N.kill, @as(usize, @intCast(c0(N.getpid))), 200));
    V("nr.tgkill.badsig", c3(N.tgkill, @as(usize, @intCast(c0(N.getpid))), @as(usize, @intCast(c0(N.gettid))), 200));
    V("nr.wait4.nochild", c4(N.wait4, -1, 0, 1, 0));
    V("nr.munmap.unaligned", c2(N.munmap, 4097, page));
    V("nr.mprotect.unaligned", c3(N.mprotect, 4097, page, PROT_READ));
    V("nr.mmap.len0", c6(N.mmap, 0, 0, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0));
    V("nr.mmap.noflags", c6(N.mmap, 0, page, PROT_READ, MAP_ANONYMOUS, -1, 0));
    V("nr.madvise.empty", c3(N.madvise, 0, 0, 0));
    E("nr.brk.query", c1(N.brk, 0));
    V("nr.getrandom", c3(N.getrandom, &small, 8, 0));
    V("nr.prlimit64.nofile", c4(N.prlimit64, 0, 7, 0, &buf));
    V("nr.sysinfo", c1(N.sysinfo, &buf));
    V("nr.getrusage", c2(N.getrusage, 0, &buf));
    V("nr.getcwd.short", c2(N.getcwd, &small, 1));
    E("nr.set_tid_address", c1(N.set_tid_address, &len));
    {
        var word: u32 = 1;
        V("nr.futex.wake.nobody", c3(N.futex, &word, 1, 1));
        V("nr.futex.wait.othervalue", c4(N.futex, &word, 0, 2, 0));
    }
    V("nr.pipe2.badflags", c2(N.pipe2, &buf, 0x7fff0000));
    V("nr.socket.badfamily", c3(N.socket, 9999, 1, 0));
    V("nr.socket.badtype", c3(N.socket, 2, 9999, 0));
    V("nr.epoll_create1.badflags", c1(N.epoll_create1, 0x7fff0000));
    V("nr.rt_sigprocmask.badhow", c4(N.rt_sigprocmask, 99, &buf, 0, 8));
    V("nr.rt_sigaction.sig0", c4(N.rt_sigaction, 0, 0, &buf, 8));
    V("nr.rt_sigaction.sigkill", blk: {
        var act: KSigAction = .{ .handler = 1, .flags = 0, .restorer = 0, .mask = 0 };
        break :blk c4(N.rt_sigaction, SIGKILL, &act, 0, 8);
    });
    V("nr.sigaltstack.query", c2(N.sigaltstack, 0, &buf));
    E("nr.sched_getaffinity", c3(N.sched_getaffinity, 0, 64, &buf));
    V("nr.prctl.getname", c2(N.prctl, 16, &buf));

    // Files every Linux program expects to find.
    E("env.dev.null", openAt("/dev/null", O_RDWR, 0));
    E("env.dev.zero", openAt("/dev/zero", O_RDONLY, 0));
    E("env.dev.urandom", openAt("/dev/urandom", O_RDONLY, 0));
    E("env.proc.self.exe", c4(N.readlinkat, AT_FDCWD, "/proc/self/exe", &buf, 256));
    E("env.tmp", c3(N.faccessat, AT_FDCWD, "/tmp", 0));

    if (is_x86) groupNumbersX86();
}

/// The calls only x86_64 still has under their old numbers.
fn groupNumbersX86() void {
    if (is_x86) {
    var small: [64]u8 = undefined;
    E("x86.open.noent", c3(nr(&.{"open"}), "no-such-name", O_RDONLY, 0));
    E("x86.stat.noent", c2(nr(&.{"stat"}), "no-such-name", &buf));
    E("x86.lstat.noent", c2(nr(&.{"lstat"}), "no-such-name", &buf));
    E("x86.access.noent", c2(nr(&.{"access"}), "no-such-name", 0));
    E("x86.mkdir.exists", c2(nr(&.{"mkdir"}), ".", 0o755));
    E("x86.rmdir.noent", c1(nr(&.{"rmdir"}), "no-such-name"));
    E("x86.unlink.noent", c1(nr(&.{"unlink"}), "no-such-name"));
    E("x86.rename.noent", c2(nr(&.{"rename"}), "no-such-name", "other"));
    E("x86.link.noent", c2(nr(&.{"link"}), "no-such-name", "other"));
    E("x86.readlink.noent", c3(nr(&.{"readlink"}), "no-such-name", &buf, 64));
    E("x86.chmod.noent", c2(nr(&.{"chmod"}), "no-such-name", 0o644));
    E("x86.chown.noent", c3(nr(&.{"chown"}), "no-such-name", 0, 0));
    E("x86.dup2.badfd", c2(nr(&.{"dup2"}), -1, 9));
    E("x86.pipe.badptr", c1(nr(&.{"pipe"}), 8));
    V("x86.poll.empty", c3(nr(&.{"poll"}), 0, 0, 0));
    E("x86.getdents.badfd", c3(nr(&.{"getdents"}), -1, &buf, 512));
    V("x86.epoll_create.zero", c1(nr(&.{"epoll_create"}), 0));
    E("x86.epoll_wait.badfd", c4(nr(&.{"epoll_wait"}), -1, &buf, 1, 0));
    E("x86.time", c1(nr(&.{"time"}), 0));
    E("x86.getpgrp", c0(nr(&.{"getpgrp"})));
    V("x86.alarm.none", c1(nr(&.{"alarm"}), 0));
    V("x86.arch_prctl.badcode", c2(nr(&.{"arch_prctl"}), 0x7777, &small));
    V("x86.clock_gettime.vs.getres", blk: {
        // 228 and 229 are neighbours: gettime fills a time, getres a resolution.
        var t: Timespec = .{};
        var r: Timespec = .{ .sec = 5, .nsec = 5 };
        _ = c2(N.clock_gettime, 0, &t);
        _ = c2(N.clock_getres, 0, &r);
        break :blk @intFromBool(t.sec > 1_000_000 and r.sec == 0);
    });
    }
}

/// One file: create, write, seek, read, truncate, flags, links.
fn groupFile() void {
    unlink("f1");
    unlink("f2");
    unlink("f3");
    unlink("s1");

    const fd = openAt("f1", O_CREAT | O_EXCL | O_RDWR, 0o644);
    E("file.create", fd);
    E("file.create.excl.again", openAt("f1", O_CREAT | O_EXCL | O_RDWR, 0o644));
    V("file.write", c3(N.write, fd, "0123456789", 10));
    V("file.lseek.cur", c3(N.lseek, fd, 0, SEEK_CUR));
    V("file.lseek.set", c3(N.lseek, fd, 0, SEEK_SET));
    @memset(buf[0..16], 0);
    V("file.read", c3(N.read, fd, &buf, 4));
    put("file.read.bytes", buf[0..4]);
    V("file.pread", c4(N.pread64, fd, &buf, 4, 6));
    put("file.pread.bytes", buf[0..4]);
    V("file.pread.keeps.position", c3(N.lseek, fd, 0, SEEK_CUR));
    V("file.pwrite.past.end", c4(N.pwrite64, fd, "XY", 2, 20));
    V("file.size.after.pwrite", @intCast(statx(AT_FDCWD, "f1", 0).size));
    buf[0] = 1;
    buf[3] = 1;
    V("file.pread.hole", c4(N.pread64, fd, &buf, 4, 12));
    B("file.hole.reads.zero", buf[0] == 0 and buf[1] == 0 and buf[2] == 0 and buf[3] == 0);
    V("file.ftruncate", c2(N.ftruncate, fd, 5));
    V("file.size.after.ftruncate", @intCast(statx(AT_FDCWD, "f1", 0).size));
    V("file.lseek.end", c3(N.lseek, fd, 0, SEEK_END));
    V("file.read.at.end", c3(N.read, fd, &buf, 4));
    V("file.lseek.negative", c3(N.lseek, fd, -1, SEEK_SET));
    V("file.lseek.badwhence", c3(N.lseek, fd, 0, 99));
    V("file.write.empty", c3(N.write, fd, "", 0));
    E("file.write.badptr", c3(N.write, fd, 8, 4));
    E("file.read.badptr", c3(N.read, fd, 8, 4));
    V("file.fsync", c1(N.fsync, fd));
    V("file.fdatasync", c1(N.fdatasync, fd));

    // What the two stat calls say.
    {
        const st = statx(AT_FDCWD, "f1", 0);
        put("file.statx.type", typeName(st.mode));
        O("file.statx.permissions", st.mode & 0o7777);
        V("file.statx.nlink", st.nlink);
        var sb: [144]u8 = @splat(0xAA);
        V("file.fstat", c2(N.fstat, fd, &sb));
        const mode_at: usize = if (is_x86) 24 else 16;
        const mode = std.mem.readInt(u32, sb[mode_at..][0..4], .little);
        put("file.fstat.type", typeName(mode));
        O("file.fstat.permissions", mode & 0o7777);
        V("file.fstat.size", @intCast(std.mem.readInt(u64, sb[48..56], .little)));
        var sb2: [144]u8 = @splat(0xAA);
        V("file.newfstatat", c4(N.newfstatat, AT_FDCWD, "f1", &sb2, 0));
        V("file.newfstatat.size", @intCast(std.mem.readInt(u64, sb2[48..56], .little)));
        V("file.newfstatat.empty.path", c4(N.newfstatat, fd, "", &sb2, AT_EMPTY_PATH));
        V("file.statx.empty.path", c5(N.statx, fd, "", AT_EMPTY_PATH, 0x7ff, &buf));
    }
    V("file.fchmod", c2(N.fchmod, fd, 0o600));
    O("file.permissions.after.fchmod", statx(AT_FDCWD, "f1", 0).mode & 0o7777);
    V("file.fchmodat", c3(N.fchmodat, AT_FDCWD, "f1", 0o640));
    O("file.permissions.after.fchmodat", statx(AT_FDCWD, "f1", 0).mode & 0o7777);
    V("file.faccessat.exists", c3(N.faccessat, AT_FDCWD, "f1", 0));

    // Descriptor flags and duplicates.
    {
        const d = c1(N.dup, fd);
        E("fd.dup", d);
        _ = c3(N.lseek, fd, 0, SEEK_SET);
        _ = c3(N.write, d, "ab", 2);
        V("fd.dup.shares.position", c3(N.lseek, fd, 0, SEEK_CUR));
        close(d);
        V("fd.dup3.cloexec", c3(N.dup3, fd, 40, O_CLOEXEC));
        V("fd.getfd.after.dup3", c3(N.fcntl, 40, F_GETFD, 0));
        V("fd.getfd.original", c3(N.fcntl, fd, F_GETFD, 0));
        V("fd.dup3.same", c3(N.dup3, fd, @as(usize, @intCast(fd)), 0));
        close(40);
        const d2 = c3(N.fcntl, fd, F_DUPFD, 50);
        B("fd.dupfd.at.least", d2 >= 50);
        close(d2);
        V("fd.setfd", c3(N.fcntl, fd, F_SETFD, 1));
        V("fd.getfd.after.setfd", c3(N.fcntl, fd, F_GETFD, 0));
        O("fd.getfl.access", @intCast(c3(N.fcntl, fd, F_GETFL, 0) & 3));
        V("fd.setfl", c3(N.fcntl, fd, F_SETFL, O_APPEND | O_NONBLOCK));
        O("fd.getfl.after.setfl", @intCast(c3(N.fcntl, fd, F_GETFL, 0) & (3 | O_APPEND | O_NONBLOCK)));
        _ = c3(N.fcntl, fd, F_SETFL, 0);
        V("fd.fcntl.badcmd", c3(N.fcntl, fd, 9999, 0));
    }
    V("file.close", c1(N.close, fd));
    V("file.close.again", c1(N.close, fd));

    // Open flags.
    {
        const a = openAt("f1", O_WRONLY | O_APPEND, 0);
        _ = c3(N.lseek, a, 0, SEEK_SET);
        _ = c3(N.write, a, "zz", 2);
        V("file.append.position", c3(N.lseek, a, 0, SEEK_CUR));
        E("file.read.on.writeonly", c3(N.read, a, &buf, 1));
        close(a);
        const r = openAt("f1", O_RDONLY, 0);
        E("file.write.on.readonly", c3(N.write, r, "q", 1));
        close(r);
        const t = openAt("f1", O_WRONLY | O_TRUNC, 0);
        close(t);
        V("file.size.after.trunc", @intCast(statx(AT_FDCWD, "f1", 0).size));
        E("file.open.directory.flag.on.file", openAt("f1", O_RDONLY | O_DIRECTORY, 0));
        E("file.open.through.file", openAt("f1/x", O_RDONLY, 0));
        E("file.open.dir.for.write", openAt(".", O_WRONLY, 0));
        const d = openAt(".", O_RDONLY | O_DIRECTORY, 0);
        E("file.open.dir", d);
        E("file.read.on.dir", c3(N.read, d, &buf, 16));
        close(d);
        V("file.truncate.path", c2(N.truncate, "f1", 3));
        V("file.size.after.truncate", @intCast(statx(AT_FDCWD, "f1", 0).size));
    }

    // Names: rename, hard link, symbolic link.
    V("name.rename", c4(N.renameat, AT_FDCWD, "f1", AT_FDCWD, "f2"));
    B("name.rename.old.gone", !statx(AT_FDCWD, "f1", 0).ok);
    B("name.rename.new.there", statx(AT_FDCWD, "f2", 0).ok);
    V("name.renameat2", c5(N.renameat2, AT_FDCWD, "f2", AT_FDCWD, "f1", 0));
    V("name.rename.back", c4(N.renameat, AT_FDCWD, "f1", AT_FDCWD, "f2"));
    V("name.link", c5(N.linkat, AT_FDCWD, "f2", AT_FDCWD, "f3", 0));
    V("name.link.nlink", statx(AT_FDCWD, "f3", 0).nlink);
    V("name.link.again", c5(N.linkat, AT_FDCWD, "f2", AT_FDCWD, "f3", 0));
    V("name.unlink", c3(N.unlinkat, AT_FDCWD, "f2", 0));
    V("name.unlink.nlink", statx(AT_FDCWD, "f3", 0).nlink);
    V("name.symlink", c3(N.symlinkat, "f3", AT_FDCWD, "s1"));
    @memset(buf[0..8], 0);
    V("name.readlink", c4(N.readlinkat, AT_FDCWD, "s1", &buf, 64));
    put("name.readlink.target", buf[0..2]);
    V("name.readlink.on.file", c4(N.readlinkat, AT_FDCWD, "f3", &buf, 64));
    put("name.symlink.statx.follows", typeName(statx(AT_FDCWD, "s1", 0).mode));
    put("name.symlink.statx.nofollow", typeName(statx(AT_FDCWD, "s1", AT_SYMLINK_NOFOLLOW).mode));
    {
        const s = openAt("s1", O_RDONLY, 0);
        E("name.open.through.symlink", s);
        close(s);
        E("name.open.nofollow", openAt("s1", O_RDONLY | O_NOFOLLOW, 0));
    }
    V("name.unlinkat.removedir.on.file", c3(N.unlinkat, AT_FDCWD, "f3", AT_REMOVEDIR));
    unlink("s1");
    unlink("f3");
    B("name.all.gone", !statx(AT_FDCWD, "f3", 0).ok and !statx(AT_FDCWD, "s1", AT_SYMLINK_NOFOLLOW).ok);

    // The character devices.
    {
        const n = openAt("/dev/null", O_RDWR, 0);
        if (n >= 0) {
            V("dev.null.write", c3(N.write, n, "abcde", 5));
            V("dev.null.read", c3(N.read, n, &buf, 8));
            put("dev.null.type", typeName(blk: {
                var sb: [256]u8 = @splat(0);
                _ = c5(N.statx, n, "", AT_EMPTY_PATH, 0x7ff, &sb);
                break :blk std.mem.readInt(u16, sb[28..30], .little);
            }));
            close(n);
        }
        const z = openAt("/dev/zero", O_RDONLY, 0);
        if (z >= 0) {
            @memset(buf[0..8], 7);
            V("dev.zero.read", c3(N.read, z, &buf, 8));
            B("dev.zero.is.zero", std.mem.allEqual(u8, buf[0..8], 0));
            close(z);
        }
    }
}

/// Directories: make, list, remove, change into.
fn groupDir() void {
    unlink("d1/a");
    unlink("d1/b");
    rmdir("d1/d2");
    rmdir("d1");

    V("dir.mkdir", c3(N.mkdirat, AT_FDCWD, "d1", 0o755));
    V("dir.mkdir.again", c3(N.mkdirat, AT_FDCWD, "d1", 0o755));
    V("dir.mkdir.no.parent", c3(N.mkdirat, AT_FDCWD, "d1/x/y", 0o755));
    V("dir.mkdir.nested", c3(N.mkdirat, AT_FDCWD, "d1/d2", 0o755));
    put("dir.statx.type", typeName(statx(AT_FDCWD, "d1", 0).mode));
    O("dir.statx.permissions", statx(AT_FDCWD, "d1", 0).mode & 0o7777);
    close(openAt("d1/a", O_CREAT | O_WRONLY, 0o644));
    close(openAt("d1/b", O_CREAT | O_WRONLY, 0o644));

    const d = openAt("d1", O_RDONLY | O_DIRECTORY, 0);
    E("dir.open", d);

    // What getdents64 lists: sorted here, because the order is the file
    // system's own.
    {
        var names: [8][16]u8 = undefined;
        var lens: [8]usize = @splat(0);
        var types: [8]u8 = @splat(0);
        var count: usize = 0;
        var dots: usize = 0;
        while (true) {
            const got = c3(N.getdents64, d, &buf, buf.len);
            if (got <= 0) break;
            var at: usize = 0;
            const end: usize = @intCast(got);
            while (at + 19 <= end) {
                const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
                if (reclen == 0) break;
                const dtype = buf[at + 18];
                const name = std.mem.sliceTo(buf[at + 19 .. @min(end, at + reclen)], 0);
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
                    dots += 1;
                } else if (count < names.len and name.len <= 16) {
                    @memcpy(names[count][0..name.len], name);
                    lens[count] = name.len;
                    types[count] = dtype;
                    count += 1;
                }
                at += reclen;
            }
        }
        // Insertion sort by name.
        var i: usize = 1;
        while (i < count) : (i += 1) {
            var j = i;
            while (j > 0 and std.mem.lessThan(u8, names[j][0..lens[j]], names[j - 1][0..lens[j - 1]])) : (j -= 1) {
                std.mem.swap([16]u8, &names[j], &names[j - 1]);
                std.mem.swap(usize, &lens[j], &lens[j - 1]);
                std.mem.swap(u8, &types[j], &types[j - 1]);
            }
        }
        var line: [128]u8 = undefined;
        var n: usize = 0;
        for (0..count) |k| {
            const piece = std.fmt.bufPrint(line[n..], "{s}:{d} ", .{ names[k][0..lens[k]], types[k] }) catch break;
            n += piece.len;
        }
        put("dir.getdents64.entries", line[0..n]);
        V("dir.getdents64.dot.entries", @intCast(dots));
    }

    // Names relative to the open directory.
    {
        const f = c4(N.openat, d, "c", O_CREAT | O_WRONLY, 0o644);
        E("dir.openat.relative.create", f);
        close(f);
        B("dir.openat.landed.in.dir", statx(AT_FDCWD, "d1/c", 0).ok);
        B("dir.statx.relative", statx(d, "c", 0).ok);
        V("dir.renameat.relative", c4(N.renameat, d, "c", d, "c2"));
        V("dir.unlinkat.relative", c3(N.unlinkat, d, "c2", 0));
        V("dir.mkdirat.relative", c3(N.mkdirat, d, "d3", 0o700));
        V("dir.unlinkat.relative.removedir", c3(N.unlinkat, d, "d3", AT_REMOVEDIR));
        V("dir.faccessat.relative", c3(N.faccessat, d, "a", 0));
    }

    V("dir.unlinkat.on.dir", c3(N.unlinkat, AT_FDCWD, "d1/d2", 0));
    V("dir.rmdir.not.empty", c3(N.unlinkat, AT_FDCWD, "d1", AT_REMOVEDIR));
    V("dir.rename.into.itself", c4(N.renameat, AT_FDCWD, "d1", AT_FDCWD, "d1/d2/in"));
    V("dir.rename.file.over.dir", c4(N.renameat, AT_FDCWD, "d1/a", AT_FDCWD, "d1/d2"));

    // The working directory.
    {
        var here: [256]u8 = undefined;
        const base = c2(N.getcwd, &here, here.len);
        V("dir.chdir", c1(N.chdir, "d1/d2"));
        var there: [256]u8 = undefined;
        const deeper = c2(N.getcwd, &there, there.len);
        V("dir.getcwd.grew.by", deeper - base);
        B("dir.getcwd.terminated", deeper > 0 and there[@intCast(deeper - 1)] == 0);
        B("dir.getcwd.ends.in.d2", deeper > 4 and std.mem.eql(u8, there[@intCast(deeper - 4)..@intCast(deeper - 1)], "/d2"));
        V("dir.chdir.dotdot", c1(N.chdir, ".."));
        V("dir.fchdir", c1(N.fchdir, d));
        V("dir.chdir.on.file", c1(N.chdir, "a"));
        _ = c1(N.chdir, &here);
        var back: [256]u8 = undefined;
        V("dir.getcwd.back", c2(N.getcwd, &back, back.len) - base);
    }
    close(d);

    unlink("d1/a");
    unlink("d1/b");
    V("dir.rmdir.nested", c3(N.unlinkat, AT_FDCWD, "d1/d2", AT_REMOVEDIR));
    V("dir.rmdir", c3(N.unlinkat, AT_FDCWD, "d1", AT_REMOVEDIR));
    V("dir.rmdir.again", c3(N.unlinkat, AT_FDCWD, "d1", AT_REMOVEDIR));
    V("dir.rmdir.dot", c3(N.unlinkat, AT_FDCWD, ".", AT_REMOVEDIR));
}

/// Pipes and poll.
fn groupPipe() void {
    var ign: KSigAction = .{ .handler = 1, .flags = 0, .restorer = 0, .mask = 0 };
    _ = c4(N.rt_sigaction, SIGPIPE, &ign, 0, 8);

    var p: [2]i32 = .{ -1, -1 };
    V("pipe.pipe2", c2(N.pipe2, &p, 0));
    O("pipe.getfl.read.end", @intCast(c3(N.fcntl, p[0], F_GETFL, 0) & 3));
    O("pipe.getfl.write.end", @intCast(c3(N.fcntl, p[1], F_GETFL, 0) & 3));
    put("pipe.fstat.type", typeName(blk: {
        var sb: [256]u8 = @splat(0);
        _ = c5(N.statx, p[0], "", AT_EMPTY_PATH, 0x7ff, &sb);
        break :blk std.mem.readInt(u16, sb[28..30], .little);
    }));
    V("pipe.lseek", c3(N.lseek, p[0], 0, SEEK_CUR));

    var pf: [2]PollFd = .{ .{ .fd = p[0], .events = POLLIN }, .{ .fd = p[1], .events = POLLOUT } };
    var zero: Timespec = .{};
    V("pipe.poll.empty", c5(N.ppoll, &pf, 2, &zero, 0, 8));
    X("pipe.poll.empty.read.end", @intCast(pf[0].revents));
    X("pipe.poll.empty.write.end", @intCast(pf[1].revents));

    V("pipe.write", c3(N.write, p[1], "hello", 5));
    pf[0].revents = 0;
    V("pipe.poll.readable", c5(N.ppoll, &pf, 1, &zero, 0, 8));
    X("pipe.poll.readable.events", @intCast(pf[0].revents));
    V("pipe.read.more.than.there", c3(N.read, p[0], &buf, 64));

    {
        var wait: Timespec = .{ .sec = 0, .nsec = 40_000_000 };
        const before = nowMs();
        pf[0].revents = 0;
        V("pipe.poll.timeout", c5(N.ppoll, &pf, 1, &wait, 0, 8));
        const took = nowMs() - before;
        B("pipe.poll.timeout.waited", took >= 35 and took < 3000);
    }

    close(p[1]);
    pf[0].revents = 0;
    V("pipe.poll.writer.closed", c5(N.ppoll, &pf, 1, &zero, 0, 8));
    X("pipe.poll.writer.closed.events", @intCast(pf[0].revents));
    V("pipe.read.writer.closed", c3(N.read, p[0], &buf, 64));
    close(p[0]);

    var q: [2]i32 = .{ -1, -1 };
    _ = c2(N.pipe2, &q, 0);
    close(q[0]);
    E("pipe.write.reader.closed", c3(N.write, q[1], "x", 1));
    pf[1] = .{ .fd = q[1], .events = POLLOUT };
    _ = c5(N.ppoll, @as([*]PollFd, &pf) + 1, 1, &zero, 0, 8);
    X("pipe.poll.reader.closed.events", @intCast(pf[1].revents));
    close(q[1]);

    var nb: [2]i32 = .{ -1, -1 };
    V("pipe.pipe2.nonblock.cloexec", c2(N.pipe2, &nb, O_NONBLOCK | O_CLOEXEC));
    E("pipe.nonblock.read.empty", c3(N.read, nb[0], &buf, 8));
    O("pipe.nonblock.getfl", @intCast(c3(N.fcntl, nb[0], F_GETFL, 0) & (3 | O_NONBLOCK)));
    V("pipe.cloexec.getfd", c3(N.fcntl, nb[0], F_GETFD, 0));
    // A pipe holds 64 KiB on Linux: a non-blocking writer finds that out.
    {
        @memset(&buf, 'p');
        var total: usize = 0;
        var last: isize = 0;
        while (total < 1 << 20) {
            last = c3(N.write, nb[1], &buf, buf.len);
            if (last <= 0) break;
            total += @intCast(last);
        }
        V("pipe.capacity", @intCast(total));
        E("pipe.nonblock.write.full", last);
    }
    close(nb[0]);
    close(nb[1]);

    // readv and writev move the pieces in order.
    {
        var r: [2]i32 = .{ -1, -1 };
        _ = c2(N.pipe2, &r, 0);
        const iov = [2]IoVec{ .{ .base = @intFromPtr("abc"), .len = 3 }, .{ .base = @intFromPtr("de"), .len = 2 } };
        V("pipe.writev", c3(N.writev, r[1], &iov, 2));
        var a: [2]u8 = undefined;
        var b: [8]u8 = undefined;
        const riov = [2]IoVec{ .{ .base = @intFromPtr(&a), .len = 2 }, .{ .base = @intFromPtr(&b), .len = 8 } };
        V("pipe.readv", c3(N.readv, r[0], &riov, 2));
        B("pipe.readv.split", a[0] == 'a' and a[1] == 'b' and b[0] == 'c' and b[2] == 'e');
        close(r[0]);
        close(r[1]);
    }

    // epoll on a pipe.
    {
        var e: [2]i32 = .{ -1, -1 };
        _ = c2(N.pipe2, &e, 0);
        const ep = c1(N.epoll_create1, 0);
        E("epoll.create1", ep);
        // struct epoll_event is packed on x86_64 (12 bytes) and not elsewhere.
        const data_at: usize = if (is_x86) 4 else 8;
        var ev: [16]u8 = @splat(0);
        std.mem.writeInt(u32, ev[0..4], POLLIN, .little);
        std.mem.writeInt(u64, ev[data_at..][0..8], 0x1122334455667788, .little);
        V("epoll.ctl.add", c4(N.epoll_ctl, ep, 1, e[0], &ev));
        V("epoll.ctl.add.again", c4(N.epoll_ctl, ep, 1, e[0], &ev));
        var got: [64]u8 = @splat(0);
        V("epoll.wait.nothing", c6(N.epoll_pwait, ep, &got, 4, 0, 0, 8));
        _ = c3(N.write, e[1], "x", 1);
        V("epoll.wait.readable", c6(N.epoll_pwait, ep, &got, 4, 0, 0, 8));
        X("epoll.wait.events", std.mem.readInt(u32, got[0..4], .little));
        B("epoll.wait.data", std.mem.readInt(u64, got[data_at..][0..8], .little) == 0x1122334455667788);
        V("epoll.ctl.del", c4(N.epoll_ctl, ep, 2, e[0], &ev));
        V("epoll.ctl.del.again", c4(N.epoll_ctl, ep, 2, e[0], &ev));
        V("epoll.wait.badmax", c6(N.epoll_pwait, ep, &got, 0, 0, 0, 8));
        close(ep);
        close(e[0]);
        close(e[1]);
    }

    // eventfd: a counter read as eight bytes.
    {
        const efd = c2(N.eventfd2, 3, 0);
        E("eventfd.create", efd);
        if (efd >= 0) {
            var one: u64 = 4;
            V("eventfd.write", c3(N.write, efd, &one, 8));
            var val: u64 = 0;
            V("eventfd.read", c3(N.read, efd, &val, 8));
            V("eventfd.value", @intCast(val));
            close(efd);
        }
    }
}

fn exitSeven() void {
    exitNow(7);
}
fn killSelf() void {
    _ = c2(N.kill, @as(usize, @intCast(c0(N.getpid))), SIGKILL);
}
fn termSelf() void {
    _ = c2(N.kill, @as(usize, @intCast(c0(N.getpid))), SIGTERM);
}
fn writeNull() void {
    const ptr: *volatile u8 = @ptrFromInt(8);
    ptr.* = 1;
}

/// Processes: fork, exit, wait, exec.
fn groupProcess() void {
    childEnd("proc.exit.code", exitSeven);
    childEnd("proc.killed", killSelf);
    childEnd("proc.sigterm.default", termSelf);
    childEnd("proc.bad.write", writeNull);

    const me = c0(N.getpid);
    B("proc.gettid.is.pid", c0(N.gettid) == me);
    {
        var p: [2]i32 = .{ -1, -1 };
        _ = c2(N.pipe2, &p, 0);
        const pid = fork();
        if (pid == 0) {
            var report: [2]isize = .{ c0(N.getppid), c0(N.getpid) };
            _ = c3(N.write, p[1], &report, 16);
            sleepMs(150);
            exitNow(3);
        }
        var report: [2]isize = .{ 0, 0 };
        _ = c3(N.read, p[0], &report, 16);
        B("proc.child.getppid.is.parent", report[0] == me);
        B("proc.child.getpid.is.fork.result", report[1] == pid);
        var status: i32 = 0;
        V("proc.wait4.nohang.running", c4(N.wait4, pid, &status, 1, 0));
        V("proc.kill.sig0.running", c2(N.kill, pid, 0));
        B("proc.wait4.returns.pid", c4(N.wait4, pid, &status, 0, 0) == pid);
        X("proc.wait4.status", @intCast(status));
        V("proc.wait4.again", c4(N.wait4, pid, &status, 0, 0));
        V("proc.kill.sig0.reaped", c2(N.kill, pid, 0));
        close(p[0]);
        close(p[1]);
    }
    {
        // wait4(-1) takes whichever child ends.
        const a = fork();
        if (a == 0) exitNow(11);
        var status: i32 = 0;
        const got = c4(N.wait4, -1, &status, 0, 0);
        B("proc.wait4.any.returns.child", got == a);
        X("proc.wait4.any.status", @intCast(status));
    }
    {
        // clone with only an exit signal is fork, on both architectures.
        const pid = c5(N.clone, SIGCHLD, 0, 0, 0, 0);
        if (pid == 0) exitNow(5);
        E("proc.clone.as.fork", pid);
        endText("proc.clone.child", reap(pid, 5000));
    }

    // exec: errors first, then this program again with an argument.
    close(openAt("notexec", O_CREAT | O_WRONLY | O_TRUNC, 0o755));
    E("proc.execve.empty.file", c3(N.execve, "notexec", 0, 0));
    {
        const t = openAt("text", O_CREAT | O_WRONLY | O_TRUNC, 0o644);
        _ = c3(N.write, t, "plain text\n", 11);
        close(t);
        E("proc.execve.not.executable", c3(N.execve, "text", 0, 0));
        _ = c3(N.fchmodat, AT_FDCWD, "text", 0o755);
        E("proc.execve.not.a.program", c3(N.execve, "text", 0, 0));
    }
    E("proc.execve.directory", c3(N.execve, ".", 0, 0));
    unlink("notexec");
    unlink("text");
    {
        const pid = fork();
        if (pid == 0) {
            const argv = [_:null]?[*:0]const u8{ self_path, "--exit-with", "42" };
            const envp = [_:null]?[*:0]const u8{"ZCONFORM=1"};
            _ = c3(N.execve, self_path, &argv, &envp);
            exitNow(99);
        }
        endText("proc.execve.self.with.argument", reap(pid, 8000));
    }
    {
        const pid = fork();
        if (pid == 0) {
            const argv = [_:null]?[*:0]const u8{ self_path, "--exit-if-env" };
            const envp = [_:null]?[*:0]const u8{ "A=1", "ZCONFORM=yes" };
            _ = c3(N.execve, self_path, &argv, &envp);
            exitNow(99);
        }
        endText("proc.execve.passes.environment", reap(pid, 8000));
    }
    {
        // A descriptor marked close-on-exec is closed in the new program.
        const tmp_fd = openAt("/tmp", O_RDONLY, 0);
        _ = c3(N.dup3, tmp_fd, 60, 0);
        _ = c3(N.dup3, tmp_fd, 61, O_CLOEXEC);
        const pid = fork();
        if (pid == 0) {
            const argv = [_:null]?[*:0]const u8{ self_path, "--exit-fd-state" };
            _ = c3(N.execve, self_path, &argv, 0);
            exitNow(99);
        }
        endText("proc.execve.cloexec", reap(pid, 8000));
        close(60);
        close(61);
        close(tmp_fd);
    }
}

var sig_seen: i32 = 0;
var sig_count: u32 = 0;

fn onSignal(sig: i32) callconv(.c) void {
    @as(*volatile i32, &sig_seen).* = sig;
    @as(*volatile u32, &sig_count).* += 1;
}

fn installHandler(sig: usize, handler: usize) isize {
    var act: KSigAction = .{
        .handler = handler,
        .flags = if (is_x86) 0x04000000 else 0,
        .restorer = if (is_x86) @intFromPtr(&zc_restorer) else 0,
        .mask = 0,
    };
    return c4(N.rt_sigaction, sig, &act, 0, 8);
}

fn seen() u32 {
    return @as(*volatile u32, &sig_count).*;
}

/// Signals: handlers, masks, what a signal interrupts.
fn groupSignal() void {
    const me: usize = @intCast(c0(N.getpid));
    V("sig.sigaction", installHandler(SIGUSR1, @intFromPtr(&onSignal)));
    {
        var old: KSigAction = undefined;
        V("sig.sigaction.query", c4(N.rt_sigaction, SIGUSR1, 0, &old, 8));
        B("sig.sigaction.query.handler", old.handler == @intFromPtr(&onSignal));
    }
    V("sig.kill.self", c2(N.kill, me, SIGUSR1));
    V("sig.handler.ran.before.kill.returned", seen());
    V("sig.handler.got.number", @as(*volatile i32, &sig_seen).*);

    // Blocked: it waits. Unblocked: it arrives.
    var set: u64 = @as(u64, 1) << (SIGUSR1 - 1);
    var old: u64 = 0xdead;
    V("sig.mask.block", c4(N.rt_sigprocmask, 0, &set, &old, 8));
    X("sig.mask.old", @intCast(old));
    _ = c2(N.kill, me, SIGUSR1);
    V("sig.blocked.not.delivered", seen());
    var pending: u64 = 0;
    V("sig.pending", c2(N.rt_sigpending, &pending, 8));
    X("sig.pending.set", @intCast(pending));
    V("sig.mask.unblock", c4(N.rt_sigprocmask, 1, &set, 0, 8));
    V("sig.unblocked.delivered", seen());
    var now: u64 = 0xdead;
    _ = c4(N.rt_sigprocmask, 0, 0, &now, 8);
    X("sig.mask.after", @intCast(now));

    // Ignored: nothing happens.
    V("sig.ignore", installHandler(SIGUSR1, 1));
    _ = c2(N.kill, me, SIGUSR1);
    V("sig.ignored.not.delivered", seen());

    // A child's end is a signal to its parent.
    {
        const before = seen();
        _ = installHandler(SIGCHLD, @intFromPtr(&onSignal));
        const pid = fork();
        if (pid == 0) exitNow(0);
        _ = reap(pid, 5000);
        B("sig.sigchld.on.child.exit", seen() > before);
        V("sig.sigchld.number", @as(*volatile i32, &sig_seen).*);
        _ = installHandler(SIGCHLD, 0);
    }

    // A timer's signal interrupts a sleep.
    {
        _ = installHandler(SIGALRM, @intFromPtr(&onSignal));
        var timer = [4]i64{ 0, 0, 0, 60_000 };
        V("sig.setitimer", c3(N.setitimer, 0, &timer, 0));
        var req: Timespec = .{ .sec = 3, .nsec = 0 };
        var rem: Timespec = .{};
        const before = nowMs();
        E("sig.nanosleep.interrupted", c2(N.nanosleep, &req, &rem));
        B("sig.nanosleep.returned.early", nowMs() - before < 2000);
        B("sig.nanosleep.remaining.set", rem.sec >= 2);
        V("sig.sigalrm.number", @as(*volatile i32, &sig_seen).*);
        var off = [4]i64{ 0, 0, 0, 0 };
        _ = c3(N.setitimer, 0, &off, 0);
    }

    // And a blocking read.
    {
        var p: [2]i32 = .{ -1, -1 };
        _ = c2(N.pipe2, &p, 0);
        var timer = [4]i64{ 0, 0, 0, 60_000 };
        _ = c3(N.setitimer, 0, &timer, 0);
        E("sig.read.interrupted", c3(N.read, p[0], &buf, 1));
        var off = [4]i64{ 0, 0, 0, 0 };
        _ = c3(N.setitimer, 0, &off, 0);
        close(p[0]);
        close(p[1]);
    }
}

fn touchPage() void {
    const ptr: *volatile u8 = @ptrFromInt(probe_addr);
    ptr.* = 1;
}
fn readPage() void {
    const ptr: *volatile u8 = @ptrFromInt(probe_addr);
    std.mem.doNotOptimizeAway(ptr.*);
}
var probe_addr: usize = 0;

/// Memory: map, protect, unmap, move, the break.
fn groupMemory() void {
    const m = c6(N.mmap, 0, 2 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    E("mem.mmap", m);
    if (isErr(m)) return;
    const base: usize = @intCast(m);
    const mem: [*]volatile u8 = @ptrFromInt(base);
    B("mem.mmap.page.aligned", base % page == 0);
    B("mem.mmap.zeroed", mem[0] == 0 and mem[page] == 0 and mem[2 * page - 1] == 0);
    mem[0] = 0x5a;
    mem[2 * page - 1] = 0xa5;
    B("mem.mmap.holds.data", mem[0] == 0x5a and mem[2 * page - 1] == 0xa5);

    probe_addr = base;
    V("mem.mprotect.readonly", c3(N.mprotect, base, page, PROT_READ));
    childEnd("mem.write.readonly", touchPage);
    childEnd("mem.read.readonly", readPage);
    V("mem.mprotect.none", c3(N.mprotect, base, page, PROT_NONE));
    childEnd("mem.read.none", readPage);
    V("mem.mprotect.back", c3(N.mprotect, base, page, PROT_READ | PROT_WRITE));
    B("mem.data.survived.protect", mem[0] == 0x5a);
    V("mem.mprotect.unmapped", c3(N.mprotect, 0x10000, page, PROT_READ));

    // A fixed mapping replaces what is there.
    const fixed = c6(N.mmap, base, page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
    B("mem.mmap.fixed.same.address", fixed == m);
    B("mem.mmap.fixed.fresh", mem[0] == 0);
    B("mem.mmap.fixed.left.neighbour", mem[2 * page - 1] == 0xa5);
    V("mem.mmap.fixed.unaligned", c6(N.mmap, base + 1, page, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0));

    V("mem.munmap.one.page", c2(N.munmap, base, page));
    childEnd("mem.read.unmapped", readPage);
    B("mem.neighbour.still.mapped", mem[2 * page - 1] == 0xa5);
    V("mem.munmap.again", c2(N.munmap, base, page));
    V("mem.munmap.rest", c2(N.munmap, base + page, page));
    V("mem.munmap.len0", c2(N.munmap, base, 0));

    // Growing a mapping keeps what was in it.
    {
        const a = c6(N.mmap, 0, page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        const ap: [*]volatile u8 = @ptrFromInt(@as(usize, @intCast(a)));
        ap[100] = 77;
        const grown = c5(N.mremap, a, page, 4 * page, 1, 0);
        E("mem.mremap.grow", grown);
        if (!isErr(grown)) {
            const gp: [*]volatile u8 = @ptrFromInt(@as(usize, @intCast(grown)));
            B("mem.mremap.kept.data", gp[100] == 77);
            gp[4 * page - 1] = 9;
            B("mem.mremap.new.part.usable", gp[4 * page - 1] == 9);
            const shrunk = c5(N.mremap, grown, 4 * page, page, 0, 0);
            B("mem.mremap.shrink.in.place", shrunk == grown);
            _ = c2(N.munmap, grown, page);
        }
        V("mem.mremap.unmapped", c5(N.mremap, 0x10000, page, 2 * page, 1, 0));
    }

    // The program break.
    {
        const cur = c1(N.brk, 0);
        const want: usize = @as(usize, @intCast(cur)) + 3 * page;
        const got = c1(N.brk, want);
        B("mem.brk.grew", got == @as(isize, @intCast(want)));
        if (got == @as(isize, @intCast(want))) {
            const hp: [*]volatile u8 = @ptrFromInt(@as(usize, @intCast(cur)));
            hp[0] = 1;
            hp[3 * page - 1] = 2;
            B("mem.brk.usable", hp[0] == 1 and hp[3 * page - 1] == 2);
        }
        B("mem.brk.shrank", c1(N.brk, @as(usize, @intCast(cur))) == cur);
        B("mem.brk.refused.keeps.break", c1(N.brk, 8) == cur);
    }

    // A file, mapped.
    {
        unlink("mapped");
        const fd = openAt("mapped", O_CREAT | O_RDWR, 0o644);
        @memset(buf[0..page], 'm');
        _ = c3(N.write, fd, &buf, page);
        const pm = c6(N.mmap, 0, page, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
        E("mem.mmap.file.private", pm);
        if (!isErr(pm)) {
            const pp: [*]volatile u8 = @ptrFromInt(@as(usize, @intCast(pm)));
            B("mem.mmap.file.shows.contents", pp[0] == 'm' and pp[page - 1] == 'm');
            pp[0] = 'P';
            var one: [1]u8 = .{0};
            _ = c4(N.pread64, fd, &one, 1, 0);
            B("mem.mmap.private.write.stays.private", one[0] == 'm');
            _ = c2(N.munmap, pm, page);
        }
        const sm = c6(N.mmap, 0, page, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        E("mem.mmap.file.shared", sm);
        if (!isErr(sm)) {
            const sp: [*]volatile u8 = @ptrFromInt(@as(usize, @intCast(sm)));
            sp[1] = 'S';
            _ = c2(N.munmap, sm, page);
            var two: [2]u8 = .{ 0, 0 };
            _ = c4(N.pread64, fd, &two, 2, 0);
            B("mem.mmap.shared.write.reaches.file", two[1] == 'S');
        }
        V("mem.mmap.file.unaligned.offset", c6(N.mmap, 0, page, PROT_READ, MAP_PRIVATE, fd, 100));
        const ro = openAt("mapped", O_RDONLY, 0);
        V("mem.mmap.shared.write.on.readonly.fd", c6(N.mmap, 0, page, PROT_READ | PROT_WRITE, MAP_SHARED, ro, 0));
        close(ro);
        close(fd);
        unlink("mapped");
    }

    // Lengths and addresses no process can have.
    {
        const huge: usize = 0xFFFF_FFFF_FFFF_F000;
        const a = c6(N.mmap, 0, page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        V("mem.wild.mmap.length", c6(N.mmap, 0, huge, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0));
        V("mem.wild.mmap.hint.and.length", c6(N.mmap, a, huge, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0));
        E("mem.wild.mmap.hint", c6(N.mmap, huge, page, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0));
        V("mem.wild.mmap.fixed.address", c6(N.mmap, huge, page, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0));
        V("mem.wild.munmap.length", c2(N.munmap, a, huge));
        V("mem.wild.mprotect.length", c3(N.mprotect, a, huge, PROT_READ));
        V("mem.wild.mremap.new.length", c5(N.mremap, a, page, huge, 1, 0));
        V("mem.wild.mremap.old.length", c5(N.mremap, a, huge, page, 1, 0));
        B("mem.wild.brk", c1(N.brk, huge) == c1(N.brk, 0));
        const ap: [*]volatile u8 = @ptrFromInt(@as(usize, @intCast(a)));
        ap[0] = 3;
        B("mem.wild.mapping.survived", ap[0] == 3);
        _ = c2(N.munmap, a, page);
    }
    V("mem.mmap.write.and.exec", blk: {
        const wx = c6(N.mmap, 0, page, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (!isErr(wx)) {
            _ = c2(N.munmap, wx, page);
            break :blk 0;
        }
        break :blk wx;
    });
}

/// Clocks and sleeping.
fn groupTime() void {
    var ts: Timespec = .{};
    V("time.realtime", c2(N.clock_gettime, 0, &ts));
    B("time.realtime.after.2023", ts.sec > 1_700_000_000);
    inline for (.{ 1, 2, 3, 4, 5, 6, 7 }) |id| {
        var name: [40]u8 = undefined;
        V(std.fmt.bufPrint(&name, "time.clock.{d}", .{id}) catch "time.clock", c2(N.clock_gettime, id, &ts));
    }
    {
        var a: Timespec = .{};
        var b: Timespec = .{};
        _ = c2(N.clock_gettime, 1, &a);
        _ = c2(N.clock_gettime, 1, &b);
        B("time.monotonic.does.not.go.back", b.sec > a.sec or (b.sec == a.sec and b.nsec >= a.nsec));
    }
    {
        var res: Timespec = .{ .sec = 9, .nsec = 9 };
        V("time.getres.monotonic", c2(N.clock_getres, 1, &res));
        B("time.getres.at.most.10ms", res.sec == 0 and res.nsec > 0 and res.nsec <= 10_000_000);
        V("time.getres.badclock", c2(N.clock_getres, 99, &res));
    }
    {
        const before = nowMs();
        var req: Timespec = .{ .sec = 0, .nsec = 50_000_000 };
        V("time.nanosleep", c2(N.nanosleep, &req, 0));
        const took = nowMs() - before;
        B("time.nanosleep.waited", took >= 45 and took < 3000);
    }
    {
        const before = nowMs();
        var req: Timespec = .{ .sec = 0, .nsec = 30_000_000 };
        V("time.clock_nanosleep", c4(N.clock_nanosleep, 1, 0, &req, 0));
        B("time.clock_nanosleep.waited", nowMs() - before >= 25);
        V("time.clock_nanosleep.badclock", c4(N.clock_nanosleep, 99, 0, &req, 0));
    }
    {
        var tv: [2]i64 = .{ 0, 0 };
        V("time.gettimeofday", c2(N.gettimeofday, &tv, 0));
        B("time.gettimeofday.after.2023", tv[0] > 1_700_000_000 and tv[1] >= 0 and tv[1] < 1_000_000);
    }
    {
        var rl: [2]u64 = .{ 0, 0 };
        V("misc.prlimit64.nofile", c4(N.prlimit64, 0, 7, 0, &rl));
        B("misc.prlimit64.nofile.sane", rl[0] >= 64 and rl[1] >= rl[0]);
        V("misc.prlimit64.stack", c4(N.prlimit64, 0, 3, 0, &rl));
        B("misc.prlimit64.stack.sane", rl[0] >= 64 * 1024);
        V("misc.prlimit64.badresource", c4(N.prlimit64, 0, 999, 0, &rl));
    }
    {
        var rnd: [32]u8 = @splat(0);
        V("misc.getrandom", c3(N.getrandom, &rnd, 32, 0));
        B("misc.getrandom.filled", !std.mem.allEqual(u8, &rnd, 0));
        V("misc.getrandom.badflags", c3(N.getrandom, &rnd, 8, 0x7000));
    }
    {
        var un: [390]u8 = @splat(0);
        V("misc.uname", c1(N.uname, &un));
        B("misc.uname.machine.set", un[4 * 65] != 0);
        const machine = std.mem.sliceTo(un[4 * 65 ..][0..65], 0);
        put("misc.uname.machine", machine);
    }
    {
        var cwd: [8]u8 = undefined;
        _ = c1(N.chdir, "/");
        V("misc.getcwd.root", c2(N.getcwd, &cwd, cwd.len));
        B("misc.getcwd.root.text", cwd[0] == '/' and cwd[1] == 0);
        V("misc.getcwd.too.small", c2(N.getcwd, &cwd, 1));
        _ = c1(N.chdir, work_dir);
    }
    {
        O("misc.umask.set", @intCast(c1(N.umask, 0o077)));
        const fd = openAt("masked", O_CREAT | O_WRONLY, 0o666);
        close(fd);
        O("misc.umask.applied", statx(AT_FDCWD, "masked", 0).mode & 0o7777);
        unlink("masked");
        _ = c1(N.umask, 0o022);
    }
}

/// Sockets over loopback.
fn groupSocket() void {
    const loopback = std.mem.nativeToBig(u32, 0x7f000001);
    const l = c3(N.socket, 2, 1, 0);
    E("sock.socket.tcp", l);
    if (isErr(l)) return;
    var one: u32 = 1;
    V("sock.setsockopt.reuseaddr", c5(N.setsockopt, l, 1, 2, &one, 4));
    {
        var val: u32 = 0;
        var vlen: u32 = 4;
        V("sock.getsockopt.type", c5(N.getsockopt, l, 1, 3, &val, &vlen));
        V("sock.getsockopt.type.value", val);
        V("sock.getsockopt.error", c5(N.getsockopt, l, 1, 4, &val, &vlen));
        V("sock.getsockopt.badopt", c5(N.getsockopt, l, 1, 9999, &val, &vlen));
    }
    V("sock.accept.not.listening", c3(N.accept, l, 0, 0));
    var addr: SockAddrIn = .{ .addr = loopback };
    V("sock.bind.port0", c3(N.bind, l, &addr, 16));
    V("sock.bind.again", c3(N.bind, l, &addr, 16));
    var bound: SockAddrIn = .{};
    var alen: u32 = 16;
    V("sock.getsockname", c3(N.getsockname, l, &bound, &alen));
    B("sock.getsockname.port.assigned", bound.port != 0);
    B("sock.getsockname.address", bound.addr == loopback and bound.family == 2);
    V("sock.getsockname.length", alen);
    V("sock.getpeername.unconnected", c3(N.getpeername, l, &bound, &alen));
    V("sock.listen", c2(N.listen, l, 8));
    {
        const dup = c3(N.socket, 2, 1, 0);
        var same: SockAddrIn = .{ .port = bound.port, .addr = loopback };
        V("sock.bind.port.in.use", c3(N.bind, dup, &same, 16));
        close(dup);
    }

    // A client connects; the server accepts; bytes go both ways.
    const cl = c3(N.socket, 2, 1, 0);
    var to: SockAddrIn = .{ .port = bound.port, .addr = loopback };
    V("sock.connect", c3(N.connect, cl, &to, 16));
    V("sock.connect.again", c3(N.connect, cl, &to, 16));
    var peer: SockAddrIn = .{};
    alen = 16;
    const srv = c4(N.accept4, l, &peer, &alen, 0);
    E("sock.accept4", srv);
    {
        var mine: SockAddrIn = .{};
        var mlen: u32 = 16;
        _ = c3(N.getsockname, cl, &mine, &mlen);
        B("sock.accept.peer.is.client", peer.port == mine.port and peer.addr == loopback);
        var theirs: SockAddrIn = .{};
        mlen = 16;
        V("sock.getpeername", c3(N.getpeername, cl, &theirs, &mlen));
        B("sock.getpeername.is.server", theirs.port == bound.port);
    }
    V("sock.send", c6(N.sendto, cl, "hello", 5, 0, 0, 0));
    @memset(buf[0..8], 0);
    V("sock.recv", c6(N.recvfrom, srv, &buf, 64, 0, 0, 0));
    put("sock.recv.bytes", buf[0..5]);
    V("sock.write.and.read", blk: {
        _ = c3(N.write, srv, "back", 4);
        break :blk c3(N.read, cl, &buf, 64);
    });
    E("sock.recv.dontwait.empty", c6(N.recvfrom, srv, &buf, 64, 0x40, 0, 0));
    {
        var pf: PollFd = .{ .fd = @intCast(srv), .events = POLLIN | POLLOUT };
        var zero: Timespec = .{};
        V("sock.poll.idle", c5(N.ppoll, &pf, 1, &zero, 0, 8));
        X("sock.poll.idle.events", @intCast(pf.revents));
    }
    V("sock.shutdown.write", c2(N.shutdown, cl, 1));
    V("sock.recv.after.peer.shutdown", c6(N.recvfrom, srv, &buf, 64, 0, 0, 0));
    V("sock.send.other.way.still.works", c6(N.sendto, srv, "x", 1, 0, 0, 0));
    V("sock.shutdown.badhow", c2(N.shutdown, cl, 99));
    close(srv);
    close(cl);
    close(l);

    // Nobody listening.
    {
        const c = c3(N.socket, 2, 1, 0);
        var nobody: SockAddrIn = .{ .port = bound.port, .addr = loopback };
        E("sock.connect.refused", c3(N.connect, c, &nobody, 16));
        close(c);
    }

    // Datagrams.
    {
        const a = c3(N.socket, 2, 2, 0);
        E("sock.socket.udp", a);
        var any: SockAddrIn = .{ .addr = loopback };
        V("sock.udp.bind", c3(N.bind, a, &any, 16));
        var where: SockAddrIn = .{};
        var wlen: u32 = 16;
        _ = c3(N.getsockname, a, &where, &wlen);
        const b = c3(N.socket, 2, 2, 0);
        V("sock.udp.sendto", c6(N.sendto, b, "dgram", 5, 0, &where, 16));
        var from: SockAddrIn = .{};
        var flen: u32 = 16;
        V("sock.udp.recvfrom", c6(N.recvfrom, a, &buf, 64, 0, &from, &flen));
        B("sock.udp.recvfrom.source", from.family == 2 and from.addr == loopback and from.port != 0);
        V("sock.udp.recvfrom.length", flen);
        _ = c6(N.sendto, b, "0123456789", 10, 0, &where, 16);
        V("sock.udp.recv.truncates", c6(N.recvfrom, a, &buf, 4, 0, 0, 0));
        E("sock.udp.recv.rest.is.gone", c6(N.recvfrom, a, &buf, 64, 0x40, 0, 0));
        V("sock.udp.listen", c2(N.listen, a, 1));
        V("sock.udp.send.unconnected", c6(N.sendto, b, "x", 1, 0, 0, 0));
        close(a);
        close(b);
    }

    // Other families.
    {
        const v6 = c3(N.socket, 10, 1, 0);
        E("sock.socket.ipv6", v6);
        close(v6);
        var sv: [2]i32 = .{ -1, -1 };
        const pair = c4(N.socketpair, 1, 1, 0, &sv);
        V("sock.socketpair.unix", pair);
        if (pair == 0) {
            _ = c3(N.write, sv[0], "pair", 4);
            V("sock.socketpair.read", c3(N.read, sv[1], &buf, 16));
            close(sv[0]);
            close(sv[1]);
        }
        E("sock.socket.nonblock.cloexec", blk: {
            const s = c3(N.socket, 2, 1 | 0o4000 | 0o2000000, 0);
            if (s >= 0) {
                O("sock.socket.flags.getfl", @intCast(c3(N.fcntl, s, F_GETFL, 0) & O_NONBLOCK));
                V("sock.socket.flags.getfd", c3(N.fcntl, s, F_GETFD, 0));
                close(s);
            }
            break :blk s;
        });
    }
    V("sock.write.on.file.as.socket", blk: {
        const f = openAt("notsock", O_CREAT | O_RDWR, 0o644);
        const r = c2(N.listen, f, 1);
        close(f);
        unlink("notsock");
        break :blk r;
    });
}

// ---------------------------------------------------------------- the run

const work_dir = "/tmp/zconform.d";
var self_path: [*:0]const u8 = "/bin/zconform";

var store: [128 * 1024]u8 = undefined;
var store_len: usize = 0;

fn keep(bytes: []const u8) void {
    const n = @min(bytes.len, store.len - store_len);
    @memcpy(store[store_len..][0..n], bytes[0..n]);
    store_len += n;
}

fn keepLine(name: []const u8, value: []const u8) void {
    var b: [160]u8 = undefined;
    keep(std.fmt.bufPrint(&b, "{s}={s}\n", .{ name, value }) catch return);
}

/// Run one group in a child and collect its lines; a group that hangs is
/// ended after `limit_ms`.
fn runGroup(comptime name: []const u8, comptime f: fn () void, limit_ms: i64) void {
    var p: [2]i32 = .{ -1, -1 };
    if (c2(N.pipe2, &p, 0) != 0) return keepLine("group." ++ name, "no pipe");
    const pid = fork();
    if (pid == 0) {
        close(p[0]);
        out_fd = @intCast(p[1]);
        _ = c1(N.chdir, work_dir);
        f();
        // Which calls returned with the caller's registers changed.
        if (reg_fault_count == 0) {
            put("regs." ++ name, "kept");
        } else {
            var line: [200]u8 = undefined;
            var n: usize = 0;
            for (reg_faults[0..reg_fault_count]) |bad| {
                const piece = std.fmt.bufPrint(line[n..], "{d} ", .{bad}) catch break;
                n += piece.len;
            }
            put("regs." ++ name, std.fmt.bufPrint(buf[0..256], "changed after call number {s}", .{line[0..n]}) catch "changed");
        }
        exitNow(0);
    }
    close(p[1]);
    if (pid < 0) return keepLine("group." ++ name, "no fork");

    const deadline = nowMs() + limit_ms;
    var timed_out = false;
    while (true) {
        const left = deadline - nowMs();
        if (left <= 0) {
            timed_out = true;
            break;
        }
        var pf: PollFd = .{ .fd = p[0], .events = POLLIN };
        var wait: Timespec = .{ .sec = @divTrunc(left, 1000), .nsec = @rem(left, 1000) * 1_000_000 };
        const ready = c5(N.ppoll, &pf, 1, &wait, 0, 8);
        if (ready <= 0) continue;
        var chunk: [2048]u8 = undefined;
        const got = c3(N.read, p[0], &chunk, chunk.len);
        if (got <= 0) break;
        keep(chunk[0..@intCast(got)]);
    }
    close(p[0]);
    if (timed_out) _ = c2(N.kill, pid, SIGKILL);
    const status = reap(pid, 3000);
    if (store_len != 0 and store[store_len - 1] != '\n') keep("\n");
    if (timed_out) return keepLine("group." ++ name, "timeout");
    var b: [32]u8 = undefined;
    const s: u32 = if (status >= 0) @intCast(status) else 0xffff;
    if (status >= 0 and s & 0x7f == 0) {
        keepLine("group." ++ name, std.fmt.bufPrint(&b, "exit {d}", .{(s >> 8) & 0xff}) catch "?");
    } else if (status >= 0) {
        keepLine("group." ++ name, std.fmt.bufPrint(&b, "signal {d}", .{s & 0x7f}) catch "?");
    } else {
        keepLine("group." ++ name, "lost");
    }
}

const golden = @embedFile(if (is_x86) "golden-x86_64.txt" else "golden-aarch64.txt");
const intended = @embedFile("intended.txt");

fn lookup(text: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, line[0..eq], name)) return line[eq + 1 ..];
    }
    return null;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var b: [512]u8 = undefined;
    writeAll(1, std.fmt.bufPrint(&b, fmt, args) catch return);
}

/// Compare what this kernel did with what Linux did. Returns the exit code.
fn compare() usize {
    var total: usize = 0;
    var passed: usize = 0;
    var on_purpose: usize = 0;
    var it = std.mem.splitScalar(u8, golden, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        total += 1;
        const name = line[0..eq];
        const want = line[eq + 1 ..];
        if (lookup(store[0..store_len], name)) |got| {
            if (std.mem.eql(u8, got, want)) {
                passed += 1;
            } else if (lookup(intended, name)) |meant| {
                if (std.mem.eql(u8, got, meant)) {
                    on_purpose += 1;
                    say("[conform] {s}: Linux {s}, here {s} (on purpose)\n", .{ name, want, got });
                } else {
                    say("[conform] {s}: Linux {s}, here {s}\n", .{ name, want, got });
                }
            } else {
                say("[conform] {s}: Linux {s}, here {s}\n", .{ name, want, got });
            }
        } else {
            say("[conform] {s}: Linux {s}, here no answer\n", .{ name, want });
        }
    }
    var extra: usize = 0;
    var mine = std.mem.splitScalar(u8, store[0..store_len], '\n');
    while (mine.next()) |line| {
        if (line.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (lookup(golden, line[0..eq]) == null) {
            extra += 1;
            say("[conform] {s}: not in the Linux record, here {s}\n", .{ line[0..eq], line[eq + 1 ..] });
        }
    }
    if (on_purpose == 0) {
        say("[conform-test] Results: {d}/{d} passed\n", .{ passed, total });
    } else {
        say("[conform-test] Results: {d}/{d} passed, {d} different on purpose\n", .{ passed, total, on_purpose });
    }
    return if (passed + on_purpose == total and extra == 0 and total != 0) 0 else 1;
}

/// The program's entry. Declared here so the standard library's start-up
/// code stays out; the work is in `zc_entry` (assembly, above), which hands
/// the initial stack pointer to `zc_main`.
pub export fn _start() callconv(.naked) noreturn {
    asm volatile (if (is_x86) "jmp zc_entry" else "b zc_entry");
}

/// Entered from `zc_entry` with the stack the kernel built: the argument
/// count, the arguments, a null, the environment, a null. The program has
/// its own entry so that what it tests does not depend on any start-up code
/// but this.
export fn zc_main(sp: [*]usize) callconv(.c) noreturn {
    const argc = sp[0];
    const argv: [*][*:0]const u8 = @ptrCast(sp + 1);
    const envp: [*:null]?[*:0]const u8 = @ptrCast(sp + 2 + argc);
    run(argv[0..argc], envp);
}

fn run(argv: []const [*:0]const u8, envp: [*:null]?[*:0]const u8) noreturn {
    if (argv.len > 0) self_path = argv[0];

    // The second halves of the exec checks: this program, started again.
    if (argv.len >= 3 and std.mem.eql(u8, std.mem.span(argv[1]), "--exit-with")) {
        exitNow(std.fmt.parseInt(u8, std.mem.span(argv[2]), 10) catch 98);
    }
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--exit-if-env")) {
        // 20, plus 1 if the variable arrived, plus how many variables there are.
        var found: usize = 0;
        var count: usize = 0;
        while (envp[count]) |entry| : (count += 1) {
            if (std.mem.eql(u8, std.mem.span(entry), "ZCONFORM=yes")) found = 1;
        }
        exitNow(20 + found + count);
    }
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--exit-fd-state")) {
        // 60 was left open, 61 was close-on-exec: 1 + 2 if they are as expected.
        const open60: usize = @intFromBool(c3(N.fcntl, 60, F_GETFD, 0) >= 0);
        const closed61: usize = @intFromBool(c3(N.fcntl, 61, F_GETFD, 0) == -9);
        exitNow(open60 + 2 * closed61);
    }
    const record = argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--record");

    _ = c3(N.mkdirat, AT_FDCWD, work_dir, 0o755);
    _ = c1(N.chdir, work_dir);
    _ = c1(N.umask, 0o022);

    runGroup("numbers", groupNumbers, 20_000);
    runGroup("file", groupFile, 20_000);
    runGroup("dir", groupDir, 20_000);
    runGroup("pipe", groupPipe, 20_000);
    runGroup("process", groupProcess, 40_000);
    runGroup("signal", groupSignal, 20_000);
    runGroup("memory", groupMemory, 30_000);
    runGroup("time", groupTime, 20_000);
    runGroup("socket", groupSocket, 30_000);

    _ = c1(N.chdir, "/");
    _ = c3(N.unlinkat, AT_FDCWD, work_dir, AT_REMOVEDIR);

    if (record) {
        writeAll(1, store[0..store_len]);
        exitNow(0);
    }
    exitNow(compare());
}
