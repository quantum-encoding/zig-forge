//! The platform layer: every system call the utilities make goes through here.
//!
//! On Linux each function is a raw system call and nothing links
//! libc. macOS has no stable system call interface, so there the same functions
//! call libSystem; those declarations live in `C` and are never analysed on Linux.
//!
//! Paths are slices. They are copied to a stack buffer to add the terminator, so
//! no function here allocates. A path of PATH_MAX bytes or more is ENAMETOOLONG,
//! as the kernel would report. Interrupted reads, writes and waits are retried.

const std = @import("std");
const builtin = @import("builtin");
const errno = @import("errno.zig");
const L = std.os.linux;

pub const Error = errno.Error;
pub const fd_t = i32;
pub const pid_t = i32;
pub const is_linux = builtin.os.tag == .linux;

const C = struct {
    const c = std.c;
    const Timespec = extern struct { sec: i64, nsec: i64 };
    extern "c" fn openat(dir: c_int, path: [*:0]const u8, flags: c_int, ...) c_int;
    extern "c" fn mkfifoat(dir: c_int, path: [*:0]const u8, mode: u16) c_int;
    extern "c" fn mknodat(dir: c_int, path: [*:0]const u8, mode: u16, dev: i32) c_int;
    extern "c" fn renameatx_np(a: c_int, x: [*:0]const u8, b: c_int, y: [*:0]const u8, flags: c_uint) c_int;
    extern "c" fn __getdirentries64(fd: c_int, buf: [*]u8, len: usize, base: *i64) isize;
    extern "c" fn setitimer(which: c_int, new: *const anyopaque, old: ?*anyopaque) c_int;
    extern "c" fn getrlimit(which: c_int, lim: *[2]u64) c_int;
    extern "c" fn setrlimit(which: c_int, lim: *const [2]u64) c_int;
    extern "c" fn setlocale(category: c_int, name: [*:0]const u8) ?[*:0]const u8;
    extern "c" fn strcoll(a: [*:0]const u8, b: [*:0]const u8) c_int;
    extern "c" fn sync() void;
    extern "c" fn getsid(pid: c_int) c_int;
    extern "c" fn getpgid(pid: c_int) c_int;
    extern "c" fn chroot(path: [*:0]const u8) c_int;
    extern "c" fn getgroups(n: c_int, list: ?[*]u32) c_int;
    extern "c" fn setgroups(n: c_int, list: [*]const u32) c_int;
    extern "c" fn umask(mode: u16) u16;
    extern "c" fn getpriority(which: c_int, who: c_uint) c_int;
    extern "c" fn setpriority(which: c_int, who: c_uint, prio: c_int) c_int;
    extern "c" fn wait4(pid: c_int, status: *c_int, options: c_int, ru: ?*anyopaque) c_int;
    extern "c" fn gethostname(buf: [*]u8, len: usize) c_int;
    extern "c" fn fchmodat(dir: c_int, path: [*:0]const u8, mode: u16, flags: c_int) c_int;
    extern "c" fn fchownat(dir: c_int, path: [*:0]const u8, uid: u32, gid: u32, flags: c_int) c_int;
    extern "c" fn utimensat(dir: c_int, path: [*:0]const u8, times: *const [2]Timespec, flags: c_int) c_int;
    extern "c" fn futimens(fd: c_int, times: *const [2]Timespec) c_int;
    extern "c" fn linkat(a: c_int, x: [*:0]const u8, b: c_int, y: [*:0]const u8, flags: c_int) c_int;
    extern "c" fn symlinkat(target: [*:0]const u8, dir: c_int, path: [*:0]const u8) c_int;
    extern "c" fn readlinkat(dir: c_int, path: [*:0]const u8, buf: [*]u8, len: usize) isize;
    extern "c" fn mkdirat(dir: c_int, path: [*:0]const u8, mode: u16) c_int;
    extern "c" fn unlinkat(dir: c_int, path: [*:0]const u8, flags: c_int) c_int;
    extern "c" fn faccessat(dir: c_int, path: [*:0]const u8, mode: c_int, flags: c_int) c_int;
    extern "c" fn getentropy(buf: [*]u8, len: usize) c_int;
    extern "c" fn setreuid(r: u32, e: u32) c_int;
    extern "c" fn setregid(r: u32, e: u32) c_int;
    extern "c" fn setxattr(path: [*:0]const u8, name: [*:0]const u8, value: [*]const u8, len: usize, pos: u32, options: c_int) c_int;
    extern "c" fn getxattr(path: [*:0]const u8, name: [*:0]const u8, value: [*]u8, len: usize, pos: u32, options: c_int) isize;
    extern "c" fn @"statfs$INODE64"(path: [*:0]const u8, buf: *DarwinStatfs) c_int;
    extern "c" fn getmntinfo(list: *[*]DarwinStatfs, flags: c_int) c_int;
    extern "c" fn @"getmntinfo$INODE64"(list: *[*]DarwinStatfs, flags: c_int) c_int;
    extern "c" fn statfs(path: [*:0]const u8, buf: *DarwinStatfs) c_int;
    extern "c" fn fstatfs(fd: c_int, buf: *DarwinStatfs) c_int;
    extern "c" fn @"fstatfs$INODE64"(fd: c_int, buf: *DarwinStatfs) c_int;
    extern "c" fn ioctl(fd: c_int, req: c_ulong, ...) c_int;
    extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
    extern "c" fn fcopyfile(in: c_int, out: c_int, state: ?*anyopaque, flags: u32) c_int;
    extern "c" fn copyfile(a: [*:0]const u8, b: ?[*:0]const u8, state: ?*anyopaque, flags: u32) c_int;
    extern "c" fn listxattr(path: [*:0]const u8, list: [*]u8, len: usize, options: c_int) isize;
    extern "c" fn flistxattr(fd: c_int, list: [*]u8, len: usize, options: c_int) isize;
    extern "c" fn fgetxattr(fd: c_int, name: [*:0]const u8, value: ?[*]u8, len: usize, pos: u32, options: c_int) isize;
    extern "c" fn fsetattrlist(fd: c_int, list: *const AttrList, buf: *const anyopaque, len: usize, options: u32) c_int;
    extern "c" fn fgetattrlist(fd: c_int, list: *const AttrList, buf: *anyopaque, len: usize, options: u32) c_int;
    extern "c" fn fchflags(fd: c_int, flags: u32) c_int;
    const AttrList = extern struct { count: u16 = 5, reserved: u16 = 0, common: u32, vol: u32 = 0, dir: u32 = 0, file: u32 = 0, fork: u32 = 0 };
};

// ── Result handling ─────────────────────────────────────────────────────────

fn lx(r: usize) Error!usize {
    const s: isize = @bitCast(r);
    if (s < 0 and s > -4096) return errno.from(@enumFromInt(@as(u16, @intCast(-s))));
    return r;
}

fn cx(r: anytype) Error!usize {
    if (r < 0) return errno.from(@enumFromInt(std.c._errno().*));
    return @intCast(r);
}

fn u(x: i32) usize {
    return @as(usize, @bitCast(@as(isize, x)));
}

const PathBuf = [4096]u8;

fn z(buf: *PathBuf, path: []const u8) Error![*:0]const u8 {
    if (path.len >= buf.len) return error.ENAMETOOLONG;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.EINVAL;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(buf);
}

// ── Constants ───────────────────────────────────────────────────────────────

/// Directory handle meaning "relative to the current directory".
pub const cwd: fd_t = if (is_linux) -100 else -2;

pub const S = struct {
    pub const IFMT = 0o170000;
    pub const IFSOCK = 0o140000;
    pub const IFLNK = 0o120000;
    pub const IFREG = 0o100000;
    pub const IFBLK = 0o060000;
    pub const IFDIR = 0o040000;
    pub const IFCHR = 0o020000;
    pub const IFIFO = 0o010000;
    pub const ISUID = 0o4000;
    pub const ISGID = 0o2000;
    pub const ISVTX = 0o1000;
};

const arm = builtin.cpu.arch == .aarch64;
const AT_NOFOLLOW: u32 = if (is_linux) 0x100 else 0x20;
const AT_FOLLOW: u32 = if (is_linux) 0x400 else 0x40;
const AT_REMOVEDIR: u32 = if (is_linux) 0x200 else 0x80;
const AT_EACCESS: u32 = if (is_linux) 0x200 else 0x10;
const AT_EMPTY_PATH: u32 = 0x1000;

/// How to open a file. Close-on-exec is always set.
pub const Open = struct {
    mode: enum(u32) { r = 0, w = 1, rw = 2 } = .r,
    create: bool = false,
    excl: bool = false,
    trunc: bool = false,
    append: bool = false,
    nofollow: bool = false,
    directory: bool = false,
    nonblock: bool = false,
    noctty: bool = false,
    sync: bool = false,
    dsync: bool = false,
    /// Bypass the page cache, and leave the access time alone: Linux only.
    direct: bool = false,
    noatime: bool = false,
    /// Permission bits for a created file, before the umask.
    perm: u32 = 0o666,

    fn bits(o: Open) u32 {
        var f: u32 = @intFromEnum(o.mode);
        if (is_linux) {
            f |= 0o2000000;
            if (o.create) f |= 0o100;
            if (o.excl) f |= 0o200;
            if (o.noctty) f |= 0o400;
            if (o.trunc) f |= 0o1000;
            if (o.append) f |= 0o2000;
            if (o.nonblock) f |= 0o4000;
            if (o.directory) f |= if (arm) 0o40000 else 0o200000;
            if (o.nofollow) f |= if (arm) 0o100000 else 0o400000;
            if (o.sync) f |= 0o4010000;
            if (o.dsync) f |= 0o10000;
            if (o.direct) f |= if (arm) 0o200000 else 0o40000;
            if (o.noatime) f |= 0o1000000;
            // Without this flag a kernel may refuse files past 2 GiB.
            f |= if (arm) 0o400000 else 0o100000;
        } else {
            f |= 0x1000000;
            if (o.create) f |= 0x200;
            if (o.excl) f |= 0x800;
            if (o.noctty) f |= 0x20000;
            if (o.trunc) f |= 0x400;
            if (o.append) f |= 0x8;
            if (o.nonblock) f |= 0x4;
            if (o.directory) f |= 0x100000;
            if (o.nofollow) f |= 0x100;
            if (o.sync) f |= 0x80;
            if (o.dsync) f |= 0x400000;
        }
        return f;
    }

    /// The flags that can change while a file is open.
    fn later(o: Open) u32 {
        const x: Open = .{ .append = o.append, .nonblock = o.nonblock, .sync = o.sync, .dsync = o.dsync, .direct = o.direct, .noatime = o.noatime };
        return x.bits() & ~(Open{}).bits();
    }
};

// ── Files ───────────────────────────────────────────────────────────────────

pub fn open(path: []const u8, o: Open) Error!fd_t {
    return openAt(cwd, path, o);
}

/// Never gives a standard descriptor, even when one of them is closed.
pub fn openAt(dir: fd_t, path: []const u8, o: Open) Error!fd_t {
    return aboveStandard(try openLowest(dir, path, o));
}

fn openLowest(dir: fd_t, path: []const u8, o: Open) Error!fd_t {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    while (true) {
        const r = if (is_linux)
            lx(L.syscall4(.openat, u(dir), @intFromPtr(p), o.bits(), o.perm))
        else
            cx(C.openat(dir, p, @bitCast(o.bits()), @as(c_uint, o.perm)));
        return @intCast(r catch |e| if (e == error.EINTR) continue else return e);
    }
}

pub fn close(fd: fd_t) void {
    closeChecked(fd) catch {};
}

// ── Closed standard streams ─────────────────────────────────────────────────
//
// The kernel gives a new file the lowest free descriptor. If a program is started
// with standard output closed, that is 1, and everything meant for standard output
// would go into the first file the program opens.

/// Standard descriptors that were closed and are only kept from being given away.
var held: [3]bool = @splat(false);

fn isHeld(fd: fd_t) bool {
    return fd >= 0 and fd < 3 and held[@intCast(fd)];
}

/// Move a new descriptor out of the way of the standard ones. If that fails it is
/// closed.
pub fn aboveStandard(fd: fd_t) Error!fd_t {
    if (fd > 2) return fd;
    defer closeRaw(fd) catch {};
    const dup_cloexec: u32 = if (is_linux) 1030 else 67;
    return @intCast(try if (is_linux) lx(L.syscall3(.fcntl, u(fd), dup_cloexec, 3)) else cx(std.c.fcntl(fd, dup_cloexec, @as(c_int, 3))));
}

/// Take the places of closed standard streams, for this program and those it starts.
/// /dev/null is opened the wrong way round for each, so that using one still fails
/// with EBADF. The calls here that would not notice, or would change /dev/null itself,
/// treat it as closed.
pub fn holdStandard() void {
    for (0..3) |i| {
        const fd: fd_t = @intCast(i);
        if (isOpen(fd)) continue;
        const got = openLowest(cwd, "/dev/null", .{ .mode = if (fd == 0) .w else .r }) catch return;
        if (got != fd) return closeRaw(got) catch {};
        // Programs started from here inherit it.
        _ = (if (is_linux) lx(L.syscall3(.fcntl, u(fd), 2, 0)) else cx(std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, 0)))) catch {};
        held[i] = true;
    }
}

/// Close and report a delayed write error, as network file systems give.
pub fn closeChecked(fd: fd_t) Error!void {
    if (isHeld(fd)) return error.EBADF;
    return closeRaw(fd);
}

fn closeRaw(fd: fd_t) Error!void {
    _ = (if (is_linux) lx(L.syscall1(.close, u(fd))) else cx(std.c.close(fd))) catch |e|
        if (e != error.EINTR) return e;
}

pub fn read(fd: fd_t, buf: []u8) Error!usize {
    while (true) {
        const r = if (is_linux)
            lx(L.syscall3(.read, u(fd), @intFromPtr(buf.ptr), @min(buf.len, 0x7ffff000)))
        else
            cx(std.c.read(fd, buf.ptr, @min(buf.len, 0x7ffff000)));
        return r catch |e| if (e == error.EINTR) continue else return e;
    }
}

/// Read until `buf` is full or the input ends.
pub fn readFull(fd: fd_t, buf: []u8) Error!usize {
    var n: usize = 0;
    while (n < buf.len) {
        const r = try read(fd, buf[n..]);
        if (r == 0) break;
        n += r;
    }
    return n;
}

pub fn write(fd: fd_t, buf: []const u8) Error!usize {
    while (true) {
        const r = if (is_linux)
            lx(L.syscall3(.write, u(fd), @intFromPtr(buf.ptr), @min(buf.len, 0x7ffff000)))
        else
            cx(std.c.write(fd, buf.ptr, @min(buf.len, 0x7ffff000)));
        return r catch |e| if (e == error.EINTR) continue else return e;
    }
}

/// Write everything, continuing after short writes.
pub fn writeAll(fd: fd_t, buf: []const u8) Error!void {
    var n: usize = 0;
    while (n < buf.len) {
        const r = try write(fd, buf[n..]);
        if (r == 0) return error.ENOSPC;
        n += r;
    }
}

pub const Whence = enum(u32) { set = 0, cur = 1, end = 2, data = 3, hole = 4 };

pub fn seek(fd: fd_t, off: i64, whence: Whence) Error!u64 {
    if (isHeld(fd)) return error.EBADF;
    if (is_linux) return lx(L.syscall3(.lseek, u(fd), @bitCast(off), @intFromEnum(whence)));
    // Darwin numbers SEEK_HOLE 3 and SEEK_DATA 4.
    const w: c_int = switch (whence) {
        .data => 4,
        .hole => 3,
        else => |x| @intCast(@intFromEnum(x)),
    };
    return cx(std.c.lseek(fd, off, w));
}

pub fn truncate(fd: fd_t, len: u64) Error!void {
    if (isHeld(fd)) return error.EBADF;
    const n = std.math.cast(i64, len) orelse return error.EFBIG;
    _ = try if (is_linux) lx(L.syscall2(.ftruncate, u(fd), len)) else cx(std.c.ftruncate(fd, n));
}

pub fn fsync(fd: fd_t) Error!void {
    if (isHeld(fd)) return error.EBADF;
    _ = try if (is_linux) lx(L.syscall1(.fsync, u(fd))) else cx(std.c.fsync(fd));
}

/// Like `fsync`, and past the drive's own memory, where macOS's fsync stops.
pub fn flushDrive(fd: fd_t) Error!void {
    if (isHeld(fd)) return error.EBADF;
    if (!is_linux) {
        // Only a refusal of the call itself allows the lesser one. After a write
        // error that one could succeed, as the error has been reported once.
        if (cx(C.fcntl(fd, 51, @as(c_int, 0)))) |_| return else |e| switch (e) {
            error.EOPNOTSUPP, error.EINVAL, error.ENOTTY, error.ENOSYS => {},
            else => return e,
        }
    }
    return fsync(fd);
}

/// Make names given or taken away in a directory survive a loss of power. Where the
/// system has no way to do that, it is said once, and is no error.
pub fn flushDir(path: []const u8) Error!void {
    return flushDirAs(path, path);
}

/// `flushDir` for a directory that still has a temporary name; `shown` is the one to come.
pub fn flushDirAs(path: []const u8, shown: []const u8) Error!void {
    const fd = try open(path, .{ .directory = true });
    defer close(fd);
    // Some file systems have no such call for directories, or give a wrong reason.
    flushDrive(fd) catch |e| switch (e) {
        error.EINVAL, error.EOPNOTSUPP, error.EBADF, error.ENOSYS => {
            if (is_linux) if (syncfs(fd)) |_| return else |x| if (x != error.ENOSYS) return x;
            @import("core.zig").unflushed(shown);
        },
        else => return e,
    };
}

/// Have the contents on their way to the disk, without the promise that `fsync` gives.
/// Where several files are synced after this, the first of them does most for all.
pub fn startWriting(fd: fd_t) void {
    if (isHeld(fd) or !is_linux) return;
    // Wait for what is under way, write, and wait for that: by then all has its place.
    _ = L.syscall4(.sync_file_range, u(fd), 0, 0, 7);
}

pub fn fdatasync(fd: fd_t) Error!void {
    if (isHeld(fd)) return error.EBADF;
    _ = try if (is_linux) lx(L.syscall1(.fdatasync, u(fd))) else cx(std.c.fsync(fd));
}

/// Take the lock on an open file that other programs ask for with the same call; it
/// goes when the file is closed. EAGAIN when `wait` is not set and another has it.
pub fn lock(fd: fd_t, wait_for_it: bool) Error!void {
    if (isHeld(fd)) return error.EBADF;
    const how: u32 = if (wait_for_it) 2 else 2 | 4;
    while (true) {
        const r = if (is_linux) lx(L.syscall2(.flock, u(fd), how)) else cx(std.c.flock(fd, @intCast(how)));
        _ = r catch |e| if (e == error.EINTR) continue else return e;
        return;
    }
}

/// How many files this process may have open.
pub fn openLimit() u64 {
    var l: [2]u64 = undefined;
    _ = (if (is_linux) lx(L.syscall4(.prlimit64, 0, 7, 0, @intFromPtr(&l))) else cx(C.getrlimit(8, &l))) catch return 256;
    return l[0];
}

/// Flush the file system holding `fd`; elsewhere flushes everything.
pub fn syncfs(fd: fd_t) Error!void {
    if (isHeld(fd)) return error.EBADF;
    if (is_linux) _ = try lx(L.syscall1(.syncfs, u(fd))) else C.sync();
}

pub fn syncAll() void {
    if (is_linux) _ = L.syscall0(.sync) else C.sync();
}

/// Copy up to `len` bytes inside the kernel. Any error means "use read and write";
/// file offsets of both descriptors advance by the returned count.
pub fn copyRange(in: fd_t, out: fd_t, len: usize) Error!usize {
    if (!is_linux) return error.ENOSYS;
    return lx(L.syscall6(.copy_file_range, u(in), 0, u(out), 0, len, 0));
}

/// Make `out` share the blocks of `in` (FICLONE).
pub fn cloneFile(in: fd_t, out: fd_t) Error!void {
    if (!is_linux) return error.EOPNOTSUPP;
    _ = try lx(L.syscall3(.ioctl, u(out), 0x40049409, u(in)));
}

/// Tell the kernel the file will be read from start to end. Only a hint.
pub fn adviseSequential(fd: fd_t) void {
    if (is_linux) _ = L.syscall4(.fadvise64, u(fd), 0, 0, 2);
}

/// Tell the kernel that cached pages of `len` bytes at `off` (0: to the end) are no
/// longer needed. Only a hint.
pub fn dropCache(fd: fd_t, off: u64, len: u64) void {
    if (is_linux) _ = L.syscall4(.fadvise64, u(fd), off, len, 4);
}

// ── Metadata ────────────────────────────────────────────────────────────────

pub const Time = struct {
    sec: i64 = 0,
    nsec: u32 = 0,

    pub fn order(a: Time, b: Time) std.math.Order {
        const s = std.math.order(a.sec, b.sec);
        return if (s == .eq) std.math.order(a.nsec, b.nsec) else s;
    }
};

/// File metadata, the same on every platform.
pub const Stat = struct {
    dev_major: u32,
    dev_minor: u32,
    ino: u64,
    mode: u32,
    nlink: u64,
    uid: u32,
    gid: u32,
    rdev_major: u32,
    rdev_minor: u32,
    size: u64,
    /// 512-byte units, whatever the file system's block size.
    blocks: u64,
    blksize: u32,
    atime: Time,
    mtime: Time,
    ctime: Time,
    btime: ?Time,

    pub fn kind(s: Stat) u32 {
        return s.mode & S.IFMT;
    }
    pub fn isDir(s: Stat) bool {
        return s.kind() == S.IFDIR;
    }
    pub fn isReg(s: Stat) bool {
        return s.kind() == S.IFREG;
    }
    pub fn isLink(s: Stat) bool {
        return s.kind() == S.IFLNK;
    }
    pub fn isDevice(s: Stat) bool {
        return s.kind() == S.IFCHR or s.kind() == S.IFBLK;
    }
    /// Permission bits including set-id and sticky.
    pub fn perm(s: Stat) u32 {
        return s.mode & 0o7777;
    }
    pub fn dev(s: Stat) u64 {
        return @as(u64, s.dev_major) << 32 | s.dev_minor;
    }
    pub fn same(a: Stat, b: Stat) bool {
        return a.ino == b.ino and a.dev() == b.dev();
    }
};

const StatxTime = extern struct { sec: i64, nsec: u32, pad: i32 };
const Statx = extern struct {
    mask: u32,
    blksize: u32,
    attributes: u64,
    nlink: u32,
    uid: u32,
    gid: u32,
    mode: u16,
    pad0: u16,
    ino: u64,
    size: u64,
    blocks: u64,
    attributes_mask: u64,
    atime: StatxTime,
    btime: StatxTime,
    ctime: StatxTime,
    mtime: StatxTime,
    rdev_major: u32,
    rdev_minor: u32,
    dev_major: u32,
    dev_minor: u32,
    spare: [14]u64,
    comptime {
        std.debug.assert(@sizeOf(Statx) == 256);
        std.debug.assert(@offsetOf(Statx, "rdev_major") == 128);
    }
};

pub const Follow = enum { follow, nofollow };

pub fn stat(path: []const u8) Error!Stat {
    return statAt(cwd, path, .follow);
}

pub fn lstat(path: []const u8) Error!Stat {
    return statAt(cwd, path, .nofollow);
}

pub fn statAt(dir: fd_t, path: []const u8, f: Follow) Error!Stat {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    const flags: u32 = if (f == .nofollow) AT_NOFOLLOW else 0;
    if (is_linux) return statxRaw(dir, p, flags);
    var s: std.c.Stat = undefined;
    _ = try cx(std.c.fstatat(dir, p, &s, flags));
    return fromC(s);
}

pub fn fstat(fd: fd_t) Error!Stat {
    if (isHeld(fd)) return error.EBADF;
    if (is_linux) return statxRaw(fd, "", AT_EMPTY_PATH);
    var s: std.c.Stat = undefined;
    _ = try cx(std.c.fstat(fd, &s));
    return fromC(s);
}

fn statxRaw(dir: fd_t, p: [*:0]const u8, flags: u32) Error!Stat {
    var x: Statx = undefined;
    // STATX_BASIC_STATS | STATX_BTIME
    _ = try lx(L.syscall5(.statx, u(dir), @intFromPtr(p), flags, 0xfff, @intFromPtr(&x)));
    return .{
        .dev_major = x.dev_major,
        .dev_minor = x.dev_minor,
        .ino = x.ino,
        .mode = x.mode,
        .nlink = x.nlink,
        .uid = x.uid,
        .gid = x.gid,
        .rdev_major = x.rdev_major,
        .rdev_minor = x.rdev_minor,
        .size = x.size,
        .blocks = x.blocks,
        .blksize = x.blksize,
        .atime = .{ .sec = x.atime.sec, .nsec = x.atime.nsec },
        .mtime = .{ .sec = x.mtime.sec, .nsec = x.mtime.nsec },
        .ctime = .{ .sec = x.ctime.sec, .nsec = x.ctime.nsec },
        .btime = if (x.mask & 0x800 != 0) .{ .sec = x.btime.sec, .nsec = x.btime.nsec } else null,
    };
}

fn fromC(s: std.c.Stat) Stat {
    const T = struct {
        fn t(x: anytype) Time {
            return .{ .sec = x.sec, .nsec = @intCast(x.nsec) };
        }
    };
    const dv: u32 = @bitCast(s.dev);
    const rd: u32 = @bitCast(s.rdev);
    return .{
        .dev_major = dv >> 24,
        .dev_minor = dv & 0xffffff,
        .ino = s.ino,
        .mode = s.mode,
        .nlink = s.nlink,
        .uid = s.uid,
        .gid = s.gid,
        .rdev_major = rd >> 24,
        .rdev_minor = rd & 0xffffff,
        .size = @intCast(s.size),
        .blocks = @intCast(s.blocks),
        .blksize = @intCast(s.blksize),
        .atime = T.t(s.atimespec),
        .mtime = T.t(s.mtimespec),
        .ctime = T.t(s.ctimespec),
        .btime = T.t(s.birthtimespec),
    };
}

pub fn chmodAt(dir: fd_t, path: []const u8, mode: u32) Error!void {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    _ = try if (is_linux)
        lx(L.syscall3(.fchmodat, u(dir), @intFromPtr(p), mode))
    else
        cx(C.fchmodat(dir, p, @intCast(mode), 0));
}

/// Change the mode of `path` itself: a symbolic link there is EOPNOTSUPP on Linux,
/// never followed. A kernel offering no way to do that safely gives ENOSYS.
pub fn chmodNoFollowAt(dir: fd_t, path: []const u8, mode: u32) Error!void {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    if (!is_linux) {
        _ = try cx(C.fchmodat(dir, p, @intCast(mode), AT_NOFOLLOW));
        return;
    }
    const T = struct {
        var no_fchmodat2 = false;
    };
    if (!T.no_fchmodat2) {
        // fchmodat2, Linux 6.6.
        if (lx(L.syscall4(@enumFromInt(452), u(dir), @intFromPtr(p), mode, AT_NOFOLLOW))) |_| return else |e| {
            // Sandboxes older than the call answer EPERM, but so does the kernel to
            // anyone but the owner: then only the file itself is worth another try.
            if (e == error.EPERM) return chmodByHandle(dir, path, mode, false) catch |x| if (x == error.EOPNOTSUPP) x else e;
            if (e != error.ENOSYS) return e;
            T.no_fchmodat2 = true;
        }
    }
    return chmodByHandle(dir, path, mode, true);
}

/// chmodNoFollowAt for kernels without fchmodat2: hold the file, look at what was
/// opened, and change it through the handle. `proc` allows the way through /proc for
/// what cannot be opened.
pub fn chmodByHandle(dir: fd_t, path: []const u8, mode: u32, proc: bool) Error!void {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    const nofollow: u32 = if (arm) 0o100000 else 0o400000;
    const O_PATH = 0o10000000;
    // An O_PATH handle needs no permission on the file and does not wake a device.
    const fd: fd_t = @intCast(lx(L.syscall4(.openat, u(dir), @intFromPtr(p), O_PATH | 0o2000000 | nofollow, 0)) catch |e| {
        // Kernels that do not know O_PATH refuse to open a link at all.
        const is_link = e == error.ELOOP and if (statAt(dir, path, .nofollow)) |s| s.isLink() else |_| false;
        return if (is_link) error.EOPNOTSUPP else e;
    });
    defer close(fd);
    const st = try fstat(fd);
    if (st.isLink()) return error.EOPNOTSUPP;
    if (st.isReg() or st.isDir()) if (openAt(dir, path, .{ .nofollow = true, .nonblock = true, .noctty = true })) |f| {
        defer close(f);
        if (!(try fstat(f)).same(st)) return error.ESTALE;
        return fchmod(f, mode);
    } else |_| {};
    if (!proc) return error.EPERM;
    // What cannot be opened for reading is reached through /proc, where Linux goes
    // to the open file whatever its name leads to by then.
    var nb: [32]u8 = undefined;
    const link = std.fmt.bufPrint(&nb, "/proc/self/fd/{d}", .{fd}) catch unreachable;
    return chmodAt(cwd, link, mode) catch |e| if (e == error.ENOENT or e == error.ENOTDIR) error.ENOSYS else e;
}

pub fn fchmod(fd: fd_t, mode: u32) Error!void {
    if (isHeld(fd)) return error.EBADF;
    _ = try if (is_linux) lx(L.syscall2(.fchmod, u(fd), mode)) else cx(std.c.fchmod(fd, @intCast(mode)));
}

/// Value for a uid or gid that is to stay as it is.
pub const keep: u32 = std.math.maxInt(u32);

pub fn chownAt(dir: fd_t, path: []const u8, uid: u32, gid: u32, f: Follow) Error!void {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    const fl: u32 = if (f == .nofollow) AT_NOFOLLOW else 0;
    _ = try if (is_linux)
        lx(L.syscall5(.fchownat, u(dir), @intFromPtr(p), uid, gid, fl))
    else
        cx(C.fchownat(dir, p, uid, gid, @bitCast(fl)));
}

pub fn fchown(fd: fd_t, uid: u32, gid: u32) Error!void {
    if (isHeld(fd)) return error.EBADF;
    _ = try if (is_linux) lx(L.syscall3(.fchown, u(fd), uid, gid)) else cx(std.c.fchown(fd, uid, gid));
}

/// A new timestamp: a given time, the current time, or no change.
pub const SetTime = union(enum) { at: Time, now, omit };

const KTimespec = extern struct { sec: i64, nsec: i64 };

fn setTimes(a: SetTime, m: SetTime) [2]KTimespec {
    const S2 = struct {
        fn one(t: SetTime) KTimespec {
            return switch (t) {
                .at => |x| .{ .sec = x.sec, .nsec = x.nsec },
                .now => .{ .sec = 0, .nsec = if (is_linux) 0x3fffffff else -1 },
                .omit => .{ .sec = 0, .nsec = if (is_linux) 0x3ffffffe else -2 },
            };
        }
    };
    return .{ S2.one(a), S2.one(m) };
}

pub fn utimensAt(dir: fd_t, path: []const u8, a: SetTime, m: SetTime, f: Follow) Error!void {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    const t = setTimes(a, m);
    const fl: u32 = if (f == .nofollow) AT_NOFOLLOW else 0;
    _ = try if (is_linux)
        lx(L.syscall4(.utimensat, u(dir), @intFromPtr(p), @intFromPtr(&t), fl))
    else
        cx(C.utimensat(dir, p, @ptrCast(&t), @bitCast(fl)));
}

pub fn futimens(fd: fd_t, a: SetTime, m: SetTime) Error!void {
    if (isHeld(fd)) return error.EBADF;
    const t = setTimes(a, m);
    _ = try if (is_linux)
        lx(L.syscall4(.utimensat, u(fd), 0, @intFromPtr(&t), 0))
    else
        cx(C.futimens(fd, @ptrCast(&t)));
}

/// What is known about a file system. Counts are in blocks of `frsize` bytes.
pub const FsInfo = struct {
    type: u64,
    /// The type's name where the system gives one.
    type_name: [16]u8 = @splat(0),
    bsize: u64,
    frsize: u64,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]u32,
    namelen: u64,
};

/// struct statfs of 64-bit Linux, the same on both processors here.
const LinuxStatfs = extern struct {
    type: u64,
    bsize: u64,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]u32,
    namelen: u64,
    frsize: u64,
    flags: u64,
    spare: [4]u64,
    comptime {
        std.debug.assert(@sizeOf(LinuxStatfs) == 120);
    }
};
pub const DarwinStatfs = extern struct {
    bsize: u32,
    iosize: i32,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]u32,
    owner: u32,
    type: u32,
    flags: u32,
    subtype: u32,
    type_name: [16]u8,
    on: [1024]u8,
    from: [1024]u8,
    flags_ext: u32,
    reserved: [7]u32,
    comptime {
        std.debug.assert(@sizeOf(DarwinStatfs) == 2168);
    }
};

pub fn fsInfo(path: []const u8) Error!FsInfo {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    if (is_linux) {
        var s: LinuxStatfs = undefined;
        _ = try lx(L.syscall2(.statfs, @intFromPtr(p), @intFromPtr(&s)));
        return .{
            .type = s.type,
            .bsize = s.bsize,
            .frsize = if (s.frsize == 0) s.bsize else s.frsize,
            .blocks = s.blocks,
            .bfree = s.bfree,
            .bavail = s.bavail,
            .files = s.files,
            .ffree = s.ffree,
            .fsid = s.fsid,
            .namelen = s.namelen,
        };
    }
    var s: DarwinStatfs = undefined;
    // On Intel the plain name is an old structure with short inode numbers.
    _ = try cx(if (arm) C.statfs(p, &s) else C.@"statfs$INODE64"(p, &s));
    return .{
        .type = s.type,
        .type_name = s.type_name,
        .bsize = @intCast(@max(s.iosize, 0)),
        .frsize = s.bsize,
        .blocks = s.blocks,
        .bfree = s.bfree,
        .bavail = s.bavail,
        .files = s.files,
        .ffree = s.ffree,
        .fsid = s.fsid,
        .namelen = 255,
    };
}

/// macOS: the type of the file system an open file is on, as in `FsInfo`.
pub fn darwinFsType(fd: fd_t) Error![16]u8 {
    if (isHeld(fd)) return error.EBADF;
    if (is_linux) return error.ENOSYS;
    var s: DarwinStatfs = undefined;
    _ = try cx(if (arm) C.fstatfs(fd, &s) else C.@"fstatfs$INODE64"(fd, &s));
    return s.type_name;
}

/// The mounted file systems, where a call lists them: macOS. Linux has a file.
pub fn mounted() Error![]const DarwinStatfs {
    if (is_linux) return error.ENOSYS;
    var list: [*]DarwinStatfs = undefined;
    // 2: what is known already, without asking file systems that may not answer.
    const n = if (arm) C.getmntinfo(&list, 2) else C.@"getmntinfo$INODE64"(&list, 2);
    return list[0..if (n > 0) @intCast(n) else return error.EIO];
}

/// Read or set an extended attribute.
pub fn getAttr(path: []const u8, name: [*:0]const u8, buf: []u8, f: Follow) Error![]u8 {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    const n = try if (is_linux)
        lx(L.syscall4(if (f == .follow) .getxattr else .lgetxattr, @intFromPtr(p), @intFromPtr(name), @intFromPtr(buf.ptr), buf.len))
    else
        cx(C.getxattr(p, name, buf.ptr, buf.len, 0, if (f == .follow) 0 else 1));
    return buf[0..n];
}

pub fn setAttr(path: []const u8, name: [*:0]const u8, value: []const u8, f: Follow) Error!void {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    _ = try if (is_linux)
        lx(L.syscall5(if (f == .follow) .setxattr else .lsetxattr, @intFromPtr(p), @intFromPtr(name), @intFromPtr(value.ptr), value.len, 0))
    else
        cx(C.setxattr(p, name, value.ptr, value.len, 0, if (f == .follow) 0 else 1));
}

/// The names of a file's extended attributes, each ending in a zero byte.
pub fn listAttrs(fd: fd_t, buf: []u8) Error![]u8 {
    if (isHeld(fd)) return error.EBADF;
    const n = try if (is_linux) lx(L.syscall3(.flistxattr, u(fd), @intFromPtr(buf.ptr), buf.len)) else cx(C.flistxattr(fd, buf.ptr, buf.len, 0));
    return buf[0..n];
}

/// Part of the value of an attribute, from `pos` on, which only a resource fork may
/// have other than 0: macOS only.
pub fn readAttr(fd: fd_t, name: [*:0]const u8, buf: []u8, pos: u32) Error!usize {
    if (isHeld(fd)) return error.EBADF;
    if (is_linux) return error.ENOSYS;
    return cx(C.fgetxattr(fd, name, buf.ptr, buf.len, pos, 0));
}

/// macOS: the access control list of a file as the system stores it, empty without one.
pub fn darwinRules(fd: fd_t, buf: *align(4) [16384]u8) Error![]const u8 {
    if (isHeld(fd)) return error.EBADF;
    if (is_linux) return error.ENOSYS;
    _ = cx(C.fgetattrlist(fd, &.{ .common = 0x00400000 }, buf, buf.len, 0)) catch |e| switch (e) {
        error.EINVAL, error.EOPNOTSUPP => return "",
        else => return e,
    };
    // The length of all, then where the list starts, counted from here, and its length.
    const at = std.mem.readInt(i32, buf[4..8], .little);
    const len = std.mem.readInt(u32, buf[8..12], .little);
    if (len == 0) return "";
    const from = std.math.cast(usize, 4 + @as(i64, at)) orelse return error.EIO;
    if (from > buf.len or buf.len - from < len) return error.EIO;
    return buf[from..][0..len];
}

/// How long the value of an attribute is: macOS only.
pub fn attrSize(fd: fd_t, name: [*:0]const u8) Error!usize {
    if (isHeld(fd)) return error.EBADF;
    if (is_linux) return error.ENOSYS;
    return cx(C.fgetxattr(fd, name, null, 0, 0, 0));
}

/// Like `listAttrs`, by path, of a link itself.
pub fn listAttrsOf(path: []const u8, buf: []u8) Error![]u8 {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    const n = try if (is_linux) lx(L.syscall3(.llistxattr, @intFromPtr(p), @intFromPtr(buf.ptr), buf.len)) else cx(C.listxattr(p, buf.ptr, buf.len, 1));
    return buf[0..n];
}

/// macOS: the flags of a file, or of a link itself, as chflags sets them.
pub fn darwinFlags(path: []const u8) Error!u32 {
    if (is_linux) return error.ENOSYS;
    var b: PathBuf = undefined;
    var s: std.c.Stat = undefined;
    _ = try cx(std.c.fstatat(cwd, try z(&b, path), &s, AT_NOFOLLOW));
    return s.flags;
}

/// macOS: whether the access rules let the user delete or rename a file.
pub fn darwinMayDelete(path: []const u8) bool {
    if (is_linux) return true;
    var b: PathBuf = undefined;
    _ = cx(std.c.access(z(&b, path) catch return false, 1 << 12)) catch return false;
    return true;
}

/// macOS: whether the access rules of a folder let the user remove files from it.
pub fn darwinMayDeleteIn(path: []const u8) bool {
    if (is_linux) return true;
    var b: PathBuf = undefined;
    _ = cx(std.c.access(z(&b, path) catch return false, 1 << 14)) catch return false;
    return true;
}

/// macOS: whether a file, or a link itself, has an access control list.
pub fn darwinHasRules(path: []const u8) Error!bool {
    if (is_linux) return error.ENOSYS;
    var b: PathBuf = undefined;
    // Only a report of what would be copied is asked for.
    return try cx(C.copyfile(try z(&b, path), null, null, 1 << 16 | 1 << 18 | 1)) & 1 != 0;
}

/// Attributes by handle: Linux only. `darwinAttrs` does the work on macOS.
pub fn getAttrFd(fd: fd_t, name: [*:0]const u8, buf: []u8) Error![]u8 {
    if (isHeld(fd)) return error.EBADF;
    if (!is_linux) return error.ENOSYS;
    return buf[0..try lx(L.syscall4(.fgetxattr, u(fd), @intFromPtr(name), @intFromPtr(buf.ptr), buf.len))];
}

pub fn setAttrFd(fd: fd_t, name: [*:0]const u8, value: []const u8) Error!void {
    if (isHeld(fd)) return error.EBADF;
    if (!is_linux) return error.ENOSYS;
    _ = try lx(L.syscall5(.fsetxattr, u(fd), @intFromPtr(name), @intFromPtr(value.ptr), value.len, 0));
}

pub fn dropAttrFd(fd: fd_t, name: [*:0]const u8) Error!void {
    if (isHeld(fd)) return error.EBADF;
    if (!is_linux) return error.ENOSYS;
    _ = try lx(L.syscall2(.fremovexattr, u(fd), @intFromPtr(name)));
}

var nothing: [65536]u8 = undefined;

/// macOS: copy extended attributes, or with `rules` the access control list, the
/// flags a user may set and with `date` the creation date. False when `out` cannot have them.
pub fn darwinAttrs(in: fd_t, out: fd_t, rules: bool, date: bool) Error!bool {
    if (is_linux) return error.ENOSYS;
    if (isHeld(in) or isHeld(out)) return error.EBADF;
    if (!rules) {
        _ = cx(C.fcopyfile(in, out, null, 4)) catch |e| switch (e) {
            error.EOPNOTSUPP => return false,
            // On exFAT, for a file beside which something else has the name under
            // which its attributes would be.
            error.ENODATA => if (listAttrs(in, &nothing)) |_| return e else |x| return if (x == error.ENODATA) true else e,
            else => return e,
        };
        // Not every attribute that is left out makes the call above fail.
        var list: [65536]u8 = undefined;
        var it = std.mem.splitScalar(u8, try listAttrs(in, &list), 0);
        while (it.next()) |n| {
            if (n.len == 0) continue;
            const name: [*:0]const u8 = @ptrCast(n.ptr);
            // The system keeps these itself: the first two stay behind, and it may
            // write the third anew.
            const T = std.mem.eql;
            if (T(u8, n, "com.apple.provenance") or T(u8, n, "com.apple.macl")) continue;
            if (T(u8, n, "com.apple.quarantine")) {
                _ = try cx(C.fgetxattr(out, name, null, 0, 0, 0));
            } else if (!try sameAttr(in, out, name, T(u8, n, "com.apple.ResourceFork"))) return error.EIO;
        }
        return true;
    }
    var s: std.c.Stat = undefined;
    _ = try cx(std.c.fstat(in, &s));
    const born: C.Timespec = .{ .sec = s.birthtimespec.sec, .nsec = s.birthtimespec.nsec };
    if (date) _ = C.fsetattrlist(out, &.{ .common = 0x200 }, &born, @sizeOf(C.Timespec), 0);
    // "Do not dump" and "hidden". The lock would stop the copy from being put in place.
    if (s.flags & 0x8001 != 0) _ = C.fchflags(out, s.flags & 0x8001);
    _ = cx(C.fcopyfile(in, out, null, 1)) catch |e| if (e == error.EOPNOTSUPP) return false else return e;
    return true;
}

/// Compare one attribute. Only a resource fork can be read in parts, and it can be
/// as long as a file.
fn sameAttr(a: fd_t, b: fd_t, name: [*:0]const u8, in_parts: bool) Error!bool {
    const len = try cx(C.fgetxattr(a, name, null, 0, 0, 0));
    if ((cx(C.fgetxattr(b, name, null, 0, 0, 0)) catch return false) != len) return false;
    const part = if (in_parts) @min(len, 1 << 20) else len;
    if (len == 0) return true;
    const x = std.heap.page_allocator.alloc(u8, part * 2) catch return error.ENOMEM;
    defer std.heap.page_allocator.free(x);
    var at: usize = 0;
    while (at < len) {
        const pos = std.math.cast(u32, at) orelse return error.EFBIG;
        const n = try cx(C.fgetxattr(a, name, x.ptr, part, pos, 0));
        const m = try cx(C.fgetxattr(b, name, x[part..].ptr, part, pos, 0));
        if (n == 0 or !std.mem.eql(u8, x[0..n], x[part..][0..m])) return false;
        at += n;
    }
    return true;
}

/// Extended attributes of a symbolic link, which only macOS lets users have.
pub fn linkAttrs(a: []const u8, b: []const u8) Error!void {
    if (is_linux) return;
    var ab: PathBuf = undefined;
    var bb: PathBuf = undefined;
    _ = try cx(C.copyfile(try z(&ab, a), try z(&bb, b), null, 4 | 3 << 18));
}

pub const Access = struct { r: bool = false, w: bool = false, x: bool = false };

/// Whether the effective user may do this. With no field set: whether it exists.
pub fn access(dir: fd_t, path: []const u8, a: Access) Error!void {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    const m: u32 = @as(u32, if (a.r) 4 else 0) | @as(u32, if (a.w) 2 else 0) | @as(u32, if (a.x) 1 else 0);
    if (!is_linux) {
        _ = try cx(C.faccessat(dir, p, @bitCast(m), AT_EACCESS));
        return;
    }
    _ = lx(L.syscall4(.faccessat2, u(dir), @intFromPtr(p), m, AT_EACCESS)) catch |e| {
        if (e != error.ENOSYS) return e;
        // Older kernels only check the real user, which is the same unless set-id.
        _ = try lx(L.syscall3(.faccessat, u(dir), @intFromPtr(p), m));
    };
}

// ── Names ───────────────────────────────────────────────────────────────────

pub fn mkdirAt(dir: fd_t, path: []const u8, mode: u32) Error!void {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    _ = try if (is_linux)
        lx(L.syscall3(.mkdirat, u(dir), @intFromPtr(p), mode))
    else
        cx(C.mkdirat(dir, p, @intCast(mode)));
}

pub fn unlinkAt(dir: fd_t, path: []const u8) Error!void {
    return removeAt(dir, path, 0);
}

pub fn rmdirAt(dir: fd_t, path: []const u8) Error!void {
    return removeAt(dir, path, AT_REMOVEDIR);
}

fn removeAt(dir: fd_t, path: []const u8, flags: u32) Error!void {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    _ = try if (is_linux)
        lx(L.syscall3(.unlinkat, u(dir), @intFromPtr(p), flags))
    else
        cx(C.unlinkat(dir, p, @bitCast(flags)));
}

pub const Rename = enum { replace, noreplace, exchange };

/// `noreplace` and `exchange` give ENOSYS or EINVAL where the kernel or the file
/// system lacks them; the caller decides whether a non-atomic check is acceptable.
pub fn renameAt(ad: fd_t, a: []const u8, bd: fd_t, b: []const u8, how: Rename) Error!void {
    var ab: PathBuf = undefined;
    var bb: PathBuf = undefined;
    const ap = try z(&ab, a);
    const bp = try z(&bb, b);
    if (is_linux) {
        if (how == .replace) {
            _ = lx(L.syscall4(.renameat, u(ad), @intFromPtr(ap), u(bd), @intFromPtr(bp))) catch |e| {
                if (e != error.ENOSYS) return e;
                _ = try lx(L.syscall5(.renameat2, u(ad), @intFromPtr(ap), u(bd), @intFromPtr(bp), 0));
            };
            return;
        }
        const fl: usize = if (how == .noreplace) 1 else 2;
        _ = try lx(L.syscall5(.renameat2, u(ad), @intFromPtr(ap), u(bd), @intFromPtr(bp), fl));
    } else {
        const fl: c_uint = switch (how) {
            .replace => 0,
            .exchange => 2,
            .noreplace => 4,
        };
        _ = cx(C.renameatx_np(ad, ap, bd, bp, fl)) catch |e|
            return if (how != .replace and e == error.EOPNOTSUPP) error.ENOSYS else e;
    }
}

/// Hard link. `f` says whether a symbolic link at `a` is followed.
pub fn linkAt(ad: fd_t, a: []const u8, bd: fd_t, b: []const u8, f: Follow) Error!void {
    var ab: PathBuf = undefined;
    var bb: PathBuf = undefined;
    const ap = try z(&ab, a);
    const bp = try z(&bb, b);
    const fl: u32 = if (f == .follow) AT_FOLLOW else 0;
    _ = try if (is_linux)
        lx(L.syscall5(.linkat, u(ad), @intFromPtr(ap), u(bd), @intFromPtr(bp), fl))
    else
        cx(C.linkat(ad, ap, bd, bp, @bitCast(fl)));
}

pub fn symlinkAt(target: []const u8, dir: fd_t, path: []const u8) Error!void {
    var ab: PathBuf = undefined;
    var bb: PathBuf = undefined;
    const t = try z(&ab, target);
    const p = try z(&bb, path);
    _ = try if (is_linux)
        lx(L.syscall3(.symlinkat, @intFromPtr(t), u(dir), @intFromPtr(p)))
    else
        cx(C.symlinkat(t, dir, p));
}

pub fn readlinkAt(dir: fd_t, path: []const u8, buf: []u8) Error![]u8 {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    const n = try if (is_linux)
        lx(L.syscall4(.readlinkat, u(dir), @intFromPtr(p), @intFromPtr(buf.ptr), buf.len))
    else
        cx(C.readlinkat(dir, p, buf.ptr, buf.len));
    return buf[0..n];
}

/// Make a FIFO, device or socket node; `mode` includes the file type.
pub fn mknodAt(dir: fd_t, path: []const u8, mode: u32, major: u32, minor: u32) Error!void {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    // The systems have 12 and 20, or 8 and 24 bits for the two. More would be cut off
    // and name another device.
    if (major > @as(u32, if (is_linux) 0xfff else 0xff) or minor > @as(u32, if (is_linux) 0xfffff else 0xffffff)) return error.EINVAL;
    if (is_linux) {
        const d: u64 = (@as(u64, major & 0xfffff000) << 32) | (@as(u64, major & 0xfff) << 8) |
            (@as(u64, minor & 0xffffff00) << 12) | (minor & 0xff);
        _ = try lx(L.syscall4(.mknodat, u(dir), @intFromPtr(p), mode, d));
    } else if (mode & S.IFMT == S.IFIFO) {
        _ = try cx(C.mkfifoat(dir, p, @intCast(mode & 0o7777)));
    } else {
        const d: u32 = (major << 24) | (minor & 0xffffff);
        _ = try cx(C.mknodat(dir, p, @intCast(mode), @bitCast(d)));
    }
}

pub fn getcwd(buf: []u8) Error![]u8 {
    if (is_linux) {
        const n = try lx(L.syscall2(.getcwd, @intFromPtr(buf.ptr), buf.len));
        // A directory outside the current root is reported as "(unreachable)...".
        if (n < 2 or buf[0] != '/') return error.ENOENT;
        return buf[0 .. n - 1];
    }
    const p = std.c.getcwd(buf.ptr, buf.len) orelse
        return errno.from(@enumFromInt(std.c._errno().*));
    return std.mem.sliceTo(buf, 0)[0..std.mem.len(@as([*:0]u8, @ptrCast(p)))];
}

pub fn chdir(path: []const u8) Error!void {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    _ = try if (is_linux) lx(L.syscall1(.chdir, @intFromPtr(p))) else cx(std.c.chdir(p));
}

pub fn fchdir(fd: fd_t) Error!void {
    _ = try if (is_linux) lx(L.syscall1(.fchdir, u(fd))) else cx(std.c.fchdir(fd));
}

pub fn chroot(path: []const u8) Error!void {
    var b: PathBuf = undefined;
    const p = try z(&b, path);
    _ = try if (is_linux) lx(L.syscall1(.chroot, @intFromPtr(p))) else cx(C.chroot(p));
}

pub fn umask(mode: u32) u32 {
    return if (is_linux) @intCast(L.syscall1(.umask, mode)) else C.umask(@intCast(mode));
}

/// The current umask. There is no call that only reads it, so it is set and restored.
pub fn getUmask() u32 {
    const m = umask(0o077);
    _ = umask(m);
    return m;
}

// ── Directories ─────────────────────────────────────────────────────────────

pub const Kind = enum { unknown, fifo, char, dir, block, file, link, socket };

/// Reads a directory. Owns `fd`; `.` and `..` are returned like other names.
pub const Dir = struct {
    fd: fd_t,
    pos: usize = 0,
    end: usize = 0,
    base: i64 = 0,
    buf: [8192]u8 align(8) = undefined,

    pub const Entry = struct { name: []const u8, ino: u64, kind: Kind };

    pub fn open(dir: fd_t, path: []const u8, f: Follow) Error!Dir {
        return .{ .fd = try openAt(dir, path, .{ .directory = true, .nofollow = f == .nofollow, .nonblock = true }) };
    }

    pub fn deinit(d: *Dir) void {
        sysClose(d.fd);
    }

    /// The next entry, valid until the following call; null at the end.
    pub fn next(d: *Dir) Error!?Entry {
        while (true) {
            if (d.pos >= d.end) {
                d.end = try if (is_linux)
                    lx(L.syscall3(.getdents64, u(d.fd), @intFromPtr(&d.buf), d.buf.len))
                else
                    cx(C.__getdirentries64(d.fd, &d.buf, d.buf.len, &d.base));
                d.pos = 0;
                if (d.end == 0) return null;
            }
            const e = d.buf[d.pos..];
            const ino = std.mem.readInt(u64, e[0..8], .little);
            const reclen = std.mem.readInt(u16, e[16..18], .little);
            if (reclen < 20 or reclen > d.end - d.pos) return error.EIO;
            d.pos += reclen;
            const tpos: usize = if (is_linux) 18 else 20;
            const name = std.mem.sliceTo(e[tpos + 1 .. reclen], 0);
            // Darwin marks deleted entries with inode 0; Linux may use 0 legitimately.
            if (!is_linux and ino == 0) continue;
            return .{ .name = name, .ino = ino, .kind = switch (e[tpos]) {
                1 => .fifo,
                2 => .char,
                4 => .dir,
                6 => .block,
                8 => .file,
                10 => .link,
                12 => .socket,
                else => .unknown,
            } };
        }
    }

    /// Like `next` but without `.` and `..`.
    pub fn nextChild(d: *Dir) Error!?Entry {
        while (try d.next()) |e| {
            if (!std.mem.eql(u8, e.name, ".") and !std.mem.eql(u8, e.name, "..")) return e;
        }
        return null;
    }
};
const sysClose = close;

// ── Processes ───────────────────────────────────────────────────────────────

pub fn fork() Error!pid_t {
    if (!is_linux) return @intCast(try cx(std.c.fork()));
    const r = if (@hasField(L.SYS, "fork")) L.syscall0(.fork) else L.syscall5(.clone, 17, 0, 0, 0, 0);
    return @intCast(try lx(r));
}

pub const Argv = [*:null]const ?[*:0]const u8;

/// Replace this process. Returns only the reason it failed.
pub fn execve(path: []const u8, argv: Argv, envp: Argv) Error {
    var b: PathBuf = undefined;
    const p = z(&b, path) catch |e| return e;
    const r = if (is_linux)
        lx(L.syscall3(.execve, @intFromPtr(p), @intFromPtr(argv), @intFromPtr(envp)))
    else
        cx(std.c.execve(p, argv, envp));
    if (r) |_| return error.EUNKNOWN else |e| return e;
}

pub const Exit = union(enum) {
    exited: u8,
    signaled: u8,
    stopped: u8,

    fn decode(s: u32) Exit {
        if (s & 0x7f == 0) return .{ .exited = @truncate(s >> 8) };
        if (s & 0xff == 0x7f) return .{ .stopped = @truncate(s >> 8) };
        return .{ .signaled = @truncate(s & 0x7f) };
    }
};

pub const Waited = struct { pid: pid_t, exit: Exit };
pub const Wait = struct { nohang: bool = false, untraced: bool = false };

/// Wait for a child; null only with `nohang` when none has changed state.
/// With `eintr` a signal ends the wait with EINTR instead of restarting it.
pub fn wait(pid: pid_t, w: Wait, eintr: bool) Error!?Waited {
    var st: i32 = 0;
    const fl: u32 = @as(u32, if (w.nohang) 1 else 0) | @as(u32, if (w.untraced) 2 else 0);
    while (true) {
        const r = (if (is_linux)
            lx(L.syscall4(.wait4, u(pid), @intFromPtr(&st), fl, 0))
        else
            cx(C.wait4(pid, &st, @bitCast(fl), null))) catch |e| {
            if (e == error.EINTR and !eintr) continue;
            return e;
        };
        if (r == 0) return null;
        return .{ .pid = @intCast(r), .exit = .decode(@bitCast(st)) };
    }
}

pub fn exit(status: u8) noreturn {
    if (is_linux) {
        _ = L.syscall1(.exit_group, status);
        unreachable;
    }
    std.c._exit(status);
}

/// Deliver SIGALRM once after `t`; zero cancels. Resolution is a microsecond,
/// rounded up so that a tiny delay is not taken for "cancel".
pub fn alarm(t: Time) Error!void {
    const us: i64 = @divTrunc(@as(i64, t.nsec) + 999, 1000);
    // Kernels refuse absurd values; a century is as good as for ever.
    const sec = @min(t.sec, 100 * 366 * 86400);
    const v = [4]i64{ 0, 0, sec + @divTrunc(us, 1000000), @mod(us, 1000000) };
    if (is_linux) {
        _ = try lx(L.syscall3(.setitimer, 0, @intFromPtr(&v), 0));
    } else {
        const T = extern struct { sec: i64, usec: i32 };
        const x = [2]T{ .{ .sec = 0, .usec = 0 }, .{ .sec = v[2], .usec = @intCast(v[3]) } };
        _ = try cx(C.setitimer(0, &x, null));
    }
}

/// Forbid core dumps by this process and its children.
pub fn noCoreDumps() void {
    const l = [2]u64{ 0, 0 };
    if (is_linux) _ = L.syscall4(.prlimit64, 0, 4, @intFromPtr(&l), 0) else _ = C.setrlimit(4, &l);
}

pub fn kill(pid: pid_t, sig: u32) Error!void {
    _ = try if (is_linux)
        lx(L.syscall2(.kill, u(pid), sig))
    else
        cx(std.c.kill(pid, @enumFromInt(sig)));
}

pub fn getpid() pid_t {
    return if (is_linux) @intCast(L.syscall0(.getpid)) else std.c.getpid();
}

pub fn getppid() pid_t {
    return if (is_linux) @intCast(L.syscall0(.getppid)) else std.c.getppid();
}

pub fn getsid(pid: pid_t) Error!pid_t {
    return @intCast(try if (is_linux) lx(L.syscall1(.getsid, u(pid))) else cx(C.getsid(pid)));
}

pub fn setpgid(pid: pid_t, pg: pid_t) Error!void {
    _ = try if (is_linux) lx(L.syscall2(.setpgid, u(pid), u(pg))) else cx(std.c.setpgid(pid, pg));
}

pub fn dup2(a: fd_t, b: fd_t) Error!void {
    if (isHeld(a)) return error.EBADF;
    if (a == b) return;
    _ = try if (is_linux) lx(L.syscall3(.dup3, u(a), u(b), 0)) else cx(std.c.dup2(a, b));
    if (b >= 0 and b < 3) held[@intCast(b)] = false;
}

/// A pipe, read end first, both ends close-on-exec and above the standard descriptors.
pub fn pipe() Error![2]fd_t {
    var p: [2]fd_t = undefined;
    if (is_linux) {
        _ = try lx(L.syscall2(.pipe2, @intFromPtr(&p), 0o2000000));
    } else {
        _ = try cx(std.c.pipe(&p));
        for (p) |fd| _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, 1));
    }
    const read_end = aboveStandard(p[0]) catch |e| {
        closeRaw(p[1]) catch {};
        return e;
    };
    errdefer closeRaw(read_end) catch {};
    return .{ read_end, try aboveStandard(p[1]) };
}

/// What `poll` waits for on one descriptor, and what it found.
pub const Poll = extern struct {
    fd: fd_t,
    want: Events = .{},
    got: Events = .{},

    pub const Events = packed struct(u16) {
        in: bool = false,
        pri: bool = false,
        out: bool = false,
        /// Never asked for but always reported: an error, such as a pipe that nobody
        /// reads any more; the other end is closed; the descriptor is not open.
        err: bool = false,
        hup: bool = false,
        invalid: bool = false,
        _: u1 = 0,
        /// Urgent input. Asking an output for it is how to learn on macOS as well that
        /// nobody reads it any more; asking for nothing reports nothing there.
        band: bool = false,
        _2: u8 = 0,
    };
};

/// Wait until something can be done with one of the descriptors, for at most `ms`
/// milliseconds, or for ever when that is null. Returns how many have news, which is
/// none when the time is up. A signal ends the wait with EINTR.
pub fn poll(fds: []Poll, ms: ?u32) Error!usize {
    for (fds) |*f| f.got = .{};
    if (is_linux) {
        const t: KTimespec = .{ .sec = (ms orelse 0) / 1000, .nsec = @as(u32, (ms orelse 0) % 1000) * 1000000 };
        return lx(L.syscall5(.ppoll, @intFromPtr(fds.ptr), fds.len, if (ms == null) 0 else @intFromPtr(&t), 0, 8));
    }
    return cx(std.c.poll(@ptrCast(fds.ptr), @intCast(fds.len), if (ms) |m| std.math.cast(c_int, m) orelse std.math.maxInt(c_int) else -1));
}

/// Whether `fd` is open.
pub fn isOpen(fd: fd_t) bool {
    if (isHeld(fd)) return false;
    _ = (if (is_linux) lx(L.syscall3(.fcntl, u(fd), 1, 0)) else cx(std.c.fcntl(fd, std.c.F.GETFD))) catch return false;
    return true;
}

/// The open flags of `fd` say it appends.
pub fn isAppend(fd: fd_t) bool {
    const f = (if (is_linux) lx(L.syscall3(.fcntl, u(fd), 3, 0)) else cx(std.c.fcntl(fd, std.c.F.GETFL))) catch return false;
    return f & @as(usize, if (is_linux) 0o2000 else 8) != 0;
}

/// Turn on (or off) flags of an open file: append, nonblock, sync, dsync, direct and
/// noatime. The others in `o` are ignored. Kernels ignore some of these too.
pub fn setFlags(fd: fd_t, o: Open, on: bool) Error!void {
    if (isHeld(fd)) return error.EBADF;
    const old: u32 = @intCast(try if (is_linux) lx(L.syscall3(.fcntl, u(fd), 3, 0)) else cx(std.c.fcntl(fd, std.c.F.GETFL)));
    const new = if (on) old | o.later() else old & ~o.later();
    if (new == old) return;
    _ = try if (is_linux) lx(L.syscall3(.fcntl, u(fd), 4, new)) else cx(std.c.fcntl(fd, std.c.F.SETFL, @as(c_int, @bitCast(new))));
}

pub fn getPriority() Error!i32 {
    if (is_linux) return 20 - @as(i32, @intCast(try lx(L.syscall2(.getpriority, 0, 0))));
    std.c._errno().* = 0;
    return C.getpriority(0, 0);
}

pub fn setPriority(p: i32) Error!void {
    _ = try if (is_linux) lx(L.syscall3(.setpriority, 0, 0, u(p))) else cx(C.setpriority(0, 0, p));
}

// ── Identity ────────────────────────────────────────────────────────────────

pub fn getuid() u32 {
    return if (is_linux) @intCast(L.syscall0(.getuid)) else std.c.getuid();
}
pub fn geteuid() u32 {
    return if (is_linux) @intCast(L.syscall0(.geteuid)) else std.c.geteuid();
}
pub fn getgid() u32 {
    return if (is_linux) @intCast(L.syscall0(.getgid)) else std.c.getgid();
}
pub fn getegid() u32 {
    return if (is_linux) @intCast(L.syscall0(.getegid)) else std.c.getegid();
}

/// Supplementary groups of this process. 65536 is the kernel's own limit; a list
/// that does not fit `buf` is EINVAL.
pub fn getgroups(buf: []u32) Error![]u32 {
    const n = try if (is_linux)
        lx(L.syscall2(.getgroups, buf.len, @intFromPtr(buf.ptr)))
    else
        cx(C.getgroups(@intCast(buf.len), buf.ptr));
    return buf[0..n];
}

pub fn setgroups(list: []const u32) Error!void {
    _ = try if (is_linux)
        lx(L.syscall2(.setgroups, list.len, @intFromPtr(list.ptr)))
    else
        cx(C.setgroups(@intCast(list.len), list.ptr));
}

/// Set real, effective and saved ids. A caller dropping privilege must do groups,
/// then gid, then uid, and treat any error as fatal.
pub fn setgid(gid: u32) Error!void {
    _ = try if (is_linux) lx(L.syscall3(.setresgid, gid, gid, gid)) else cx(C.setregid(gid, gid));
}
pub fn setuid(uid: u32) Error!void {
    _ = try if (is_linux) lx(L.syscall3(.setresuid, uid, uid, uid)) else cx(C.setreuid(uid, uid));
}

// ── Time, system, terminal ──────────────────────────────────────────────────

pub const Clock = enum { real, mono };

pub fn now(clock: Clock) Time {
    var t: KTimespec = undefined;
    if (is_linux) {
        _ = L.syscall2(.clock_gettime, @intFromEnum(clock), @intFromPtr(&t));
    } else {
        var x: std.c.timespec = undefined;
        _ = std.c.clock_gettime(if (clock == .real) .REALTIME else .MONOTONIC, &x);
        t = .{ .sec = x.sec, .nsec = x.nsec };
    }
    return .{ .sec = t.sec, .nsec = @intCast(t.nsec) };
}

pub fn setClock(t: Time) Error!void {
    if (!is_linux) return error.EPERM;
    const k: KTimespec = .{ .sec = t.sec, .nsec = t.nsec };
    _ = try lx(L.syscall2(.clock_settime, 0, @intFromPtr(&k)));
}

/// Sleep. False when a signal cut it short; `t` then holds what is left.
pub fn sleep(t: *Time) bool {
    var rem: KTimespec = .{ .sec = 0, .nsec = 0 };
    const req: KTimespec = .{ .sec = t.sec, .nsec = t.nsec };
    _ = (if (is_linux)
        lx(L.syscall2(.nanosleep, @intFromPtr(&req), @intFromPtr(&rem)))
    else
        cx(std.c.nanosleep(@ptrCast(&req), @ptrCast(&rem)))) catch {
        t.* = .{ .sec = rem.sec, .nsec = @intCast(rem.nsec) };
        return false;
    };
    return true;
}

/// Fill `buf` from the kernel's random source, or say that it cannot.
pub fn random(buf: []u8) Error!void {
    var n: usize = 0;
    while (n < buf.len) {
        const part = buf[n..][0..@min(256, buf.len - n)];
        if (is_linux) {
            n += lx(L.syscall3(.getrandom, @intFromPtr(part.ptr), part.len, 0)) catch |e|
                if (e == error.EINTR) continue else return e;
        } else {
            _ = try cx(C.getentropy(part.ptr, part.len));
            n += part.len;
        }
    }
}

pub const Uname = struct {
    raw: [6][width]u8 = @splat(@splat(0)),

    /// Linux writes fields of 65 bytes; the version of a macOS kernel is longer.
    const width = if (is_linux) 65 else 256;

    fn get(s: *const Uname, i: usize) []const u8 {
        return std.mem.sliceTo(&s.raw[i], 0);
    }
    pub fn sysname(s: *const Uname) []const u8 {
        return s.get(0);
    }
    pub fn nodename(s: *const Uname) []const u8 {
        return s.get(1);
    }
    pub fn release(s: *const Uname) []const u8 {
        return s.get(2);
    }
    pub fn version(s: *const Uname) []const u8 {
        return s.get(3);
    }
    pub fn machine(s: *const Uname) []const u8 {
        return s.get(4);
    }
};

pub fn uname() Error!Uname {
    var r: Uname = .{};
    if (is_linux) {
        _ = try lx(L.syscall1(.uname, @intFromPtr(&r.raw)));
    } else {
        const x = std.posix.uname();
        inline for (.{ "sysname", "nodename", "release", "version", "machine" }, 0..) |f, i| {
            const s = std.mem.sliceTo(&@field(x, f), 0);
            const n = @min(s.len, Uname.width - 1);
            @memcpy(r.raw[i][0..n], s[0..n]);
        }
    }
    return r;
}

/// Size of a memory page, which the kernel passes as AT_PAGESZ (6).
pub fn pageSize() u32 {
    if (!is_linux) return if (arm) 16384 else 4096;
    const n = L.getauxval(6);
    return if (n == 0) 4096 else @intCast(n);
}

/// Number of processors this process may use.
pub fn cpuCount() u32 {
    if (is_linux) {
        var set: [128]u64 = @splat(0);
        const n = lx(L.syscall3(.sched_getaffinity, 0, @sizeOf(@TypeOf(set)), @intFromPtr(&set))) catch return 1;
        var t: u32 = 0;
        for (set[0 .. n / 8]) |w| t += @popCount(w);
        return @max(t, 1);
    }
    var v: c_int = 1;
    var len: usize = @sizeOf(c_int);
    if (std.c.sysctlbyname("hw.logicalcpu", &v, &len, null, 0) != 0) return 1;
    return @intCast(@max(v, 1));
}

pub const Size = struct { cols: u16, rows: u16 };

/// Terminal size, or null when `fd` is not a terminal.
pub fn winsize(fd: fd_t) ?Size {
    var w: [4]u16 = @splat(0);
    const req: usize = if (is_linux) 0x5413 else 0x40087468;
    _ = (if (is_linux)
        lx(L.syscall3(.ioctl, u(fd), req, @intFromPtr(&w)))
    else
        cx(C.ioctl(fd, req, &w))) catch return null;
    return .{ .rows = w[0], .cols = w[1] };
}

pub fn isatty(fd: fd_t) bool {
    if (!is_linux) return std.c.isatty(fd) == 1;
    var t: [64]u32 = undefined;
    _ = lx(L.syscall3(.ioctl, u(fd), 0x5401, @intFromPtr(&t))) catch return false;
    return true;
}

/// Order of two names for people: the user's locale on macOS, which has the tables
/// in its system library, and byte order on Linux, as in the C locale.
pub fn collate(a: []const u8, b: []const u8) std.math.Order {
    if (is_linux) return std.mem.order(u8, a, b);
    const T = struct {
        var ready = false;
    };
    if (!T.ready) _ = C.setlocale(0, "");
    T.ready = true;
    var x: PathBuf = undefined;
    var y: PathBuf = undefined;
    const p = z(&x, a) catch return std.mem.order(u8, a, b);
    const q = z(&y, b) catch return std.mem.order(u8, a, b);
    const r = C.strcoll(p, q);
    return if (r == 0) std.mem.order(u8, a, b) else std.math.order(r, 0);
}

// ── Signals ─────────────────────────────────────────────────────────────────

pub const Handler = *const fn (c_int) callconv(.c) void;
pub const Action = union(enum) { default, ignore, call: Handler };

const Ksig = extern struct { handler: usize, flags: usize, restorer: usize, mask: u64 };

fn restore() callconv(.naked) noreturn {
    switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("syscall"
            :
            : [n] "{rax}" (@as(usize, 15)),
        ),
        .aarch64 => asm volatile ("svc #0"
            :
            : [n] "{x8}" (@as(usize, 139)),
        ),
        else => @compileError("no signal return for this processor"),
    }
}

/// Install a handler. Interrupted system calls are not restarted by the kernel, so
/// `wait(.., true)` and `sleep` notice; the read and write wrappers retry.
pub fn onSignal(sig: u32, a: Action) Error!void {
    const h: usize = switch (a) {
        .default => 0,
        .ignore => 1,
        .call => |f| @intFromPtr(f),
    };
    if (is_linux) {
        const k: Ksig = .{ .handler = h, .flags = 0x04000000, .restorer = @intFromPtr(&restore), .mask = 0 };
        _ = try lx(L.syscall4(.rt_sigaction, sig, @intFromPtr(&k), 0, 8));
        return;
    }
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = @ptrFromInt(h) },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    _ = try cx(std.c.sigaction(@enumFromInt(sig), &act, null));
}

/// Whether the signal was ignored when this program started.
pub fn isIgnored(sig: u32) bool {
    if (is_linux) {
        var k: Ksig = undefined;
        _ = lx(L.syscall4(.rt_sigaction, sig, 0, @intFromPtr(&k), 8)) catch return false;
        return k.handler == 1;
    }
    var old: std.posix.Sigaction = undefined;
    _ = cx(std.c.sigaction(@enumFromInt(sig), null, &old)) catch return false;
    return @intFromPtr(old.handler.handler) == 1;
}

/// Block or unblock one signal.
pub fn maskSignal(sig: u32, block: bool) void {
    if (is_linux) {
        const m: u64 = @as(u64, 1) << @intCast(sig - 1);
        _ = L.syscall4(.rt_sigprocmask, if (block) 0 else 1, @intFromPtr(&m), 0, 8);
    } else {
        var m: u32 = @as(u32, 1) << @intCast(sig - 1);
        _ = std.c.sigprocmask(if (block) 1 else 2, @ptrCast(&m), null);
    }
}
