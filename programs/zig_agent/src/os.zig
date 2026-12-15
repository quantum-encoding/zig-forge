//! Every operating-system call the runtime and its tools make, in one place.
//! Darwin goes through libSystem (`std.c`); Linux uses raw syscalls so the
//! static `-none` builds carry no libc. Nothing here reads the environment.
//! Errors carry the errno so tool messages can say `<text> (os error N)`.

const std = @import("std");
const builtin = @import("builtin");

pub const is_darwin = builtin.os.tag.isDarwin();
pub const is_linux = builtin.os.tag == .linux;
const c = std.c;
const linux = std.os.linux;

pub const fd_t = std.posix.fd_t;
pub const pid_t = std.posix.pid_t;
pub const pollfd = std.posix.pollfd;
pub const POLL = std.posix.POLL;
pub const O = std.posix.O;
pub const AT_FDCWD: fd_t = if (is_linux) linux.AT.FDCWD else c.AT.FDCWD;

pub const Error = error{
    NOENT,  ACCES,  PERM,     EXIST,       NOTDIR, ISDIR,  LOOP,  NAMETOOLONG,
    INVAL,  NOSPC,  ROFS,     NOTEMPTY,    XDEV,   BADF,   AGAIN, INTR,
    MFILE,  NFILE,  NOMEM,    PIPE,        CONNREFUSED,    CONNRESET,
    NOEXEC, TXTBSY, FAULT,    SRCH,        CHILD,  IO,     NXIO,  NODEV,
    ADDRINUSE,      Other,
};

const Named = struct { err: Error, e: std.posix.E, text: []const u8 };
const table = [_]Named{
    .{ .err = error.NOENT, .e = .NOENT, .text = "No such file or directory" },
    .{ .err = error.ACCES, .e = .ACCES, .text = "Permission denied" },
    .{ .err = error.PERM, .e = .PERM, .text = "Operation not permitted" },
    .{ .err = error.EXIST, .e = .EXIST, .text = "File exists" },
    .{ .err = error.NOTDIR, .e = .NOTDIR, .text = "Not a directory" },
    .{ .err = error.ISDIR, .e = .ISDIR, .text = "Is a directory" },
    .{ .err = error.LOOP, .e = .LOOP, .text = "Too many levels of symbolic links" },
    .{ .err = error.NAMETOOLONG, .e = .NAMETOOLONG, .text = "File name too long" },
    .{ .err = error.INVAL, .e = .INVAL, .text = "Invalid argument" },
    .{ .err = error.NOSPC, .e = .NOSPC, .text = "No space left on device" },
    .{ .err = error.ROFS, .e = .ROFS, .text = "Read-only file system" },
    .{ .err = error.NOTEMPTY, .e = .NOTEMPTY, .text = "Directory not empty" },
    .{ .err = error.XDEV, .e = .XDEV, .text = "Cross-device link" },
    .{ .err = error.BADF, .e = .BADF, .text = "Bad file descriptor" },
    .{ .err = error.AGAIN, .e = .AGAIN, .text = "Resource temporarily unavailable" },
    .{ .err = error.INTR, .e = .INTR, .text = "Interrupted system call" },
    .{ .err = error.MFILE, .e = .MFILE, .text = "Too many open files" },
    .{ .err = error.NFILE, .e = .NFILE, .text = "Too many open files in system" },
    .{ .err = error.NOMEM, .e = .NOMEM, .text = "Cannot allocate memory" },
    .{ .err = error.PIPE, .e = .PIPE, .text = "Broken pipe" },
    .{ .err = error.CONNREFUSED, .e = .CONNREFUSED, .text = "Connection refused" },
    .{ .err = error.CONNRESET, .e = .CONNRESET, .text = "Connection reset by peer" },
    .{ .err = error.NOEXEC, .e = .NOEXEC, .text = "Exec format error" },
    .{ .err = error.TXTBSY, .e = .TXTBSY, .text = "Text file busy" },
    .{ .err = error.FAULT, .e = .FAULT, .text = "Bad address" },
    .{ .err = error.SRCH, .e = .SRCH, .text = "No such process" },
    .{ .err = error.CHILD, .e = .CHILD, .text = "No child processes" },
    .{ .err = error.IO, .e = .IO, .text = "Input/output error" },
    .{ .err = error.NXIO, .e = .NXIO, .text = "Device not configured" },
    .{ .err = error.NODEV, .e = .NODEV, .text = "Operation not supported by device" },
    .{ .err = error.ADDRINUSE, .e = .ADDRINUSE, .text = "Address already in use" },
};

fn fromE(e: std.posix.E) Error {
    inline for (table) |t| if (t.e == e) return t.err;
    return error.Other;
}

/// `<strerror> (os error <n>)`, the way Rust's io::Error prints.
pub fn describe(buf: []u8, err: anyerror) []const u8 {
    inline for (table) |t| if (err == t.err) {
        return std.fmt.bufPrint(buf, "{s} (os error {d})", .{ t.text, @intFromEnum(t.e) }) catch t.text;
    };
    return std.fmt.bufPrint(buf, "{s}", .{@errorName(err)}) catch "error";
}

inline fn lcheck(rc: usize) Error!usize {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return rc;
    return fromE(e);
}
inline fn ccheck(rc: anytype) Error!usize {
    if (rc == -1) return fromE(@enumFromInt(c._errno().*));
    return @intCast(rc);
}

// ---------------------------------------------------------------- time, random

pub fn monotonicNs() u64 {
    var ts: std.posix.timespec = undefined;
    if (is_linux) {
        _ = linux.clock_gettime(.MONOTONIC, &ts);
    } else {
        _ = c.clock_gettime(.MONOTONIC, &ts);
    }
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn wallNs() u64 {
    var ts: std.posix.timespec = undefined;
    if (is_linux) {
        _ = linux.clock_gettime(.REALTIME, &ts);
    } else {
        _ = c.clock_gettime(.REALTIME, &ts);
    }
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn randomBytes(buf: []u8) void {
    if (is_linux) {
        var off: usize = 0;
        while (off < buf.len) {
            const rc = linux.getrandom(buf[off..].ptr, buf.len - off, 0);
            const n = lcheck(rc) catch continue;
            off += n;
        }
    } else {
        c.arc4random_buf(buf.ptr, buf.len);
    }
}

pub fn sleepMs(ms: u64) void {
    var ts: std.posix.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    if (is_linux) {
        _ = linux.nanosleep(&ts, null);
    } else {
        _ = c.nanosleep(&ts, null);
    }
}

pub fn getpid() i32 {
    return if (is_linux) linux.getpid() else c.getpid();
}

// ---------------------------------------------------------------- descriptors

pub fn close(fd: fd_t) void {
    if (is_linux) _ = linux.close(fd) else _ = c.close(fd);
}

pub fn read(fd: fd_t, buf: []u8) Error!usize {
    while (true) {
        const r = if (is_linux) lcheck(linux.read(fd, buf.ptr, buf.len)) else ccheck(c.read(fd, buf.ptr, buf.len));
        return r catch |e| {
            if (e == error.INTR) continue;
            return e;
        };
    }
}

pub fn write(fd: fd_t, buf: []const u8) Error!usize {
    while (true) {
        const r = if (is_linux) lcheck(linux.write(fd, buf.ptr, buf.len)) else ccheck(c.write(fd, buf.ptr, buf.len));
        return r catch |e| {
            if (e == error.INTR) continue;
            return e;
        };
    }
}

pub fn writeAll(fd: fd_t, buf: []const u8) Error!void {
    var off: usize = 0;
    while (off < buf.len) off += try write(fd, buf[off..]);
}

pub fn fsync(fd: fd_t) Error!void {
    _ = if (is_linux) try lcheck(linux.fsync(fd)) else try ccheck(c.fsync(fd));
}

/// A pipe with both ends close-on-exec.
pub fn pipe() Error![2]fd_t {
    var fds: [2]fd_t = undefined;
    if (is_linux) {
        _ = try lcheck(linux.pipe2(&fds, .{ .CLOEXEC = true }));
    } else {
        _ = try ccheck(c.pipe(&fds));
        for (fds) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    }
    return fds;
}

/// Wait until a descriptor is ready or `timeout_ms` passes (-1: no limit).
/// Returns the count of ready descriptors.
pub fn poll(fds: []pollfd, timeout_ms: i32) Error!usize {
    while (true) {
        const r = if (is_linux)
            lcheck(linux.poll(fds.ptr, @intCast(fds.len), timeout_ms))
        else
            ccheck(c.poll(fds.ptr, @intCast(fds.len), timeout_ms));
        return r catch |e| {
            if (e == error.INTR) continue;
            return e;
        };
    }
}

/// Bytes waiting on `fd` within `timeout_ms`.
pub fn readable(fd: fd_t, timeout_ms: i32) bool {
    var p = [_]pollfd{.{ .fd = fd, .events = POLL.IN, .revents = 0 }};
    const n = poll(&p, timeout_ms) catch return false;
    return n > 0;
}

// ---------------------------------------------------------------- files

pub const Kind = enum { file, dir, symlink, other };
pub const Stat = struct { kind: Kind, size: u64, mode: u32, ino: u64, dev: u64 };

pub fn fstatat(dirfd: fd_t, path: [*:0]const u8, follow: bool) Error!Stat {
    if (is_linux) {
        var sx: linux.Statx = undefined;
        const flags: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
        _ = try lcheck(linux.statx(dirfd, path, flags, .{ .TYPE = true, .MODE = true, .SIZE = true, .INO = true }, &sx));
        const fmt = sx.mode & linux.S.IFMT;
        return .{
            .kind = if (fmt == linux.S.IFREG) .file else if (fmt == linux.S.IFDIR) .dir else if (fmt == linux.S.IFLNK) .symlink else .other,
            .size = sx.size,
            .mode = sx.mode,
            .ino = sx.ino,
            .dev = (@as(u64, sx.dev_major) << 32) | sx.dev_minor,
        };
    } else {
        var st: c.Stat = undefined;
        const flags: u32 = if (follow) 0 else @intCast(c.AT.SYMLINK_NOFOLLOW);
        _ = try ccheck(c.fstatat(dirfd, path, &st, @bitCast(flags)));
        const fmt = @as(u32, st.mode) & c.S.IFMT;
        return .{
            .kind = if (fmt == c.S.IFREG) .file else if (fmt == c.S.IFDIR) .dir else if (fmt == c.S.IFLNK) .symlink else .other,
            .size = @intCast(st.size),
            .mode = st.mode,
            .ino = @intCast(st.ino),
            .dev = @intCast(@as(u32, @bitCast(st.dev))),
        };
    }
}

pub fn fstat(fd: fd_t) Error!Stat {
    if (is_linux) {
        var sx: linux.Statx = undefined;
        _ = try lcheck(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .SIZE = true, .INO = true }, &sx));
        const fmt = sx.mode & linux.S.IFMT;
        return .{
            .kind = if (fmt == linux.S.IFREG) .file else if (fmt == linux.S.IFDIR) .dir else if (fmt == linux.S.IFLNK) .symlink else .other,
            .size = sx.size,
            .mode = sx.mode,
            .ino = sx.ino,
            .dev = (@as(u64, sx.dev_major) << 32) | sx.dev_minor,
        };
    } else {
        var st: c.Stat = undefined;
        _ = try ccheck(c.fstat(fd, &st));
        const fmt = @as(u32, st.mode) & c.S.IFMT;
        return .{
            .kind = if (fmt == c.S.IFREG) .file else if (fmt == c.S.IFDIR) .dir else if (fmt == c.S.IFLNK) .symlink else .other,
            .size = @intCast(st.size),
            .mode = st.mode,
            .ino = @intCast(st.ino),
            .dev = @intCast(@as(u32, @bitCast(st.dev))),
        };
    }
}

pub fn openat(dirfd: fd_t, path: [*:0]const u8, flags: O, mode: u32) Error!fd_t {
    if (is_linux) {
        return @intCast(try lcheck(linux.openat(dirfd, path, flags, mode)));
    } else {
        return @intCast(try ccheck(c.openat(dirfd, path, flags, @as(c_uint, mode))));
    }
}

pub fn mkdirat(dirfd: fd_t, path: [*:0]const u8, mode: u32) Error!void {
    if (is_linux) {
        _ = try lcheck(linux.mkdirat(dirfd, path, mode));
    } else {
        _ = try ccheck(c.mkdirat(dirfd, path, @intCast(mode)));
    }
}

pub fn renameat(olddir: fd_t, old: [*:0]const u8, newdir: fd_t, new: [*:0]const u8) Error!void {
    if (is_linux) {
        _ = try lcheck(linux.renameat(olddir, old, newdir, new));
    } else {
        _ = try ccheck(c.renameat(olddir, old, newdir, new));
    }
}

pub fn unlinkat(dirfd: fd_t, path: [*:0]const u8, dir: bool) Error!void {
    if (is_linux) {
        _ = try lcheck(linux.unlinkat(dirfd, path, if (dir) linux.AT.REMOVEDIR else 0));
    } else {
        _ = try ccheck(c.unlinkat(dirfd, path, if (dir) c.AT.REMOVEDIR else 0));
    }
}

pub fn readlinkat(dirfd: fd_t, path: [*:0]const u8, buf: []u8) Error![]u8 {
    const n = if (is_linux)
        try lcheck(linux.readlinkat(dirfd, path, buf.ptr, buf.len))
    else
        try ccheck(c.readlinkat(dirfd, path, buf.ptr, buf.len));
    return buf[0..n];
}

pub fn fchmod(fd: fd_t, mode: u32) Error!void {
    if (is_linux) {
        _ = try lcheck(linux.fchmod(fd, mode));
    } else {
        _ = try ccheck(c.fchmod(fd, @intCast(mode)));
    }
}

/// The working directory of this process (host use only).
pub fn getcwd(buf: []u8) Error![]u8 {
    if (is_linux) {
        const n = try lcheck(linux.getcwd(buf.ptr, buf.len));
        return buf[0 .. n - 1];
    } else {
        const p = c.getcwd(buf.ptr, buf.len) orelse return fromE(@enumFromInt(c._errno().*));
        return std.mem.sliceTo(@as([*:0]u8, @ptrCast(p)), 0);
    }
}

pub const DirEntry = struct { name: []const u8, kind: Kind };

/// Every entry of a directory except `.` and `..`, names owned by `gpa`.
/// The kind comes from lstat of the entry (a symlink is a symlink).
pub fn listDir(gpa: std.mem.Allocator, path: [:0]const u8) (Error || error{OutOfMemory})![]DirEntry {
    const fd = try openat(AT_FDCWD, path, .{ .DIRECTORY = true, .CLOEXEC = true, .ACCMODE = .RDONLY }, 0);
    defer close(fd);
    var out: std.ArrayList(DirEntry) = .empty;
    errdefer {
        for (out.items) |e| gpa.free(e.name);
        out.deinit(gpa);
    }
    if (is_linux) {
        var buf: [8192]u8 align(8) = undefined;
        while (true) {
            const n = try lcheck(linux.getdents64(fd, &buf, buf.len));
            if (n == 0) break;
            var off: usize = 0;
            while (off < n) {
                const reclen = std.mem.readInt(u16, buf[off + 16 ..][0..2], builtin.cpu.arch.endian());
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(buf[off + 19 ..].ptr)), 0);
                off += reclen;
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                try appendEntry(gpa, &out, fd, name);
            }
        }
    } else {
        const dir = c.fdopendir(try dup(fd)) orelse return fromE(@enumFromInt(c._errno().*));
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |ent| {
            const name_ptr: [*]const u8 = @ptrCast(&ent.name);
            const name = name_ptr[0..ent.namlen];
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            try appendEntry(gpa, &out, fd, name);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn appendEntry(gpa: std.mem.Allocator, out: *std.ArrayList(DirEntry), dirfd: fd_t, name: []const u8) !void {
    const z = try gpa.dupeSentinel(u8, name, 0);
    defer gpa.free(z);
    const kind: Kind = if (fstatat(dirfd, z, false)) |st| st.kind else |_| .other;
    try out.append(gpa, .{ .name = try gpa.dupe(u8, name), .kind = kind });
}

fn dup(fd: fd_t) Error!fd_t {
    if (is_linux) return @intCast(try lcheck(linux.dup(fd)));
    return @intCast(try ccheck(c.dup(fd)));
}

pub fn freeEntries(gpa: std.mem.Allocator, entries: []DirEntry) void {
    for (entries) |e| gpa.free(e.name);
    gpa.free(entries);
}

/// Whole-file read with a byte bound; `error.FBIG` past it. Returns the
/// on-disk size too.
pub fn readFile(gpa: std.mem.Allocator, path: [:0]const u8, limit: usize) ![]u8 {
    const fd = try openat(AT_FDCWD, path, .{ .CLOEXEC = true, .ACCMODE = .RDONLY }, 0);
    defer close(fd);
    return readFd(gpa, fd, limit);
}

pub fn readFd(gpa: std.mem.Allocator, fd: fd_t, limit: usize) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = try read(fd, &buf);
        if (n == 0) break;
        if (list.items.len + n > limit) return error.FileTooBig;
        try list.appendSlice(gpa, buf[0..n]);
    }
    return list.toOwnedSlice(gpa);
}

pub fn writeFile(path: [:0]const u8, data: []const u8, append: bool) Error!void {
    const fd = try openat(AT_FDCWD, path, .{ .CLOEXEC = true, .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = !append, .APPEND = append }, 0o644);
    defer close(fd);
    try writeAll(fd, data);
}

// ---------------------------------------------------------------- processes

pub const SpawnOptions = struct {
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: ?[*:0]const u8 = null,
    stdin: fd_t,
    stdout: fd_t,
    stderr: fd_t,
    /// Put the child in a process group of its own (`setpgid(0, 0)`).
    new_group: bool = true,
};

/// fork + execve. The child only makes async-signal-safe calls before exec;
/// an exec failure comes back through a close-on-exec pipe as the errno.
pub fn spawn(opts: SpawnOptions) Error!pid_t {
    const errp = try pipe();
    const pid: pid_t = if (is_linux) blk: {
        const rc = linux.fork();
        break :blk @intCast(@as(isize, @bitCast(try lcheck(rc))));
    } else blk: {
        const rc = c.fork();
        if (rc < 0) return fromE(@enumFromInt(c._errno().*));
        break :blk rc;
    };
    if (pid == 0) {
        close(errp[0]);
        childExec(opts, errp[1]);
    }
    close(errp[1]);
    var code: [4]u8 = undefined;
    var got: usize = 0;
    while (got < 4) {
        const n = read(errp[0], code[got..]) catch break;
        if (n == 0) break;
        got += n;
    }
    close(errp[0]);
    if (got == 4) {
        const e: u32 = std.mem.readInt(u32, &code, .little);
        _ = waitpid(pid, false) catch {};
        return fromE(@enumFromInt(@as(u16, @intCast(e))));
    }
    return pid;
}

fn childExec(opts: SpawnOptions, errfd: fd_t) noreturn {
    if (opts.new_group) {
        if (is_linux) _ = linux.setpgid(0, 0) else _ = c.setpgid(0, 0);
    }
    if (opts.cwd) |d| {
        const rc = if (is_linux) lcheck(linux.chdir(d)) else ccheck(c.chdir(d));
        _ = rc catch |e| childFail(errfd, e);
    }
    const fds = [_]fd_t{ opts.stdin, opts.stdout, opts.stderr };
    for (fds, 0..) |fd, i| {
        const target: fd_t = @intCast(i);
        if (fd == target) {
            // Clear close-on-exec on a descriptor that is already in place.
            if (is_linux) _ = linux.fcntl(fd, linux.F.SETFD, 0) else _ = c.fcntl(fd, c.F.SETFD, @as(c_int, 0));
            continue;
        }
        const rc = if (is_linux) lcheck(linux.dup3(fd, target, 0)) else ccheck(c.dup2(fd, target));
        _ = rc catch |e| childFail(errfd, e);
    }
    const rc = if (is_linux) lcheck(linux.execve(opts.argv[0].?, opts.argv, opts.envp)) else ccheck(c.execve(opts.argv[0].?, opts.argv, opts.envp));
    _ = rc catch |e| childFail(errfd, e);
    childFail(errfd, error.Other);
}

/// fork without exec: returns 0 in the child, which starts in `cwd` with the
/// three descriptors in place, in a process group of its own, and must leave
/// through `exitNow`.
pub fn forkChild(cwd: [*:0]const u8, stdin: fd_t, stdout: fd_t, stderr: fd_t) Error!pid_t {
    const pid: pid_t = if (is_linux) blk: {
        const rc = linux.fork();
        break :blk @intCast(@as(isize, @bitCast(try lcheck(rc))));
    } else blk: {
        const rc = c.fork();
        if (rc < 0) return fromE(@enumFromInt(c._errno().*));
        break :blk rc;
    };
    if (pid != 0) return pid;
    if (is_linux) _ = linux.setpgid(0, 0) else _ = c.setpgid(0, 0);
    const rc = if (is_linux) lcheck(linux.chdir(cwd)) else ccheck(c.chdir(cwd));
    _ = rc catch exitNow(126);
    const fds = [_]fd_t{ stdin, stdout, stderr };
    for (fds, 0..) |fd, i| {
        const target: fd_t = @intCast(i);
        if (fd == target) continue;
        const r = if (is_linux) lcheck(linux.dup3(fd, target, 0)) else ccheck(c.dup2(fd, target));
        _ = r catch exitNow(126);
    }
    return 0;
}

fn childFail(errfd: fd_t, e: Error) noreturn {
    var n: u32 = 255;
    inline for (table) |t| if (e == t.err) {
        n = @intFromEnum(t.e);
    };
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, n, .little);
    _ = write(errfd, &b) catch {};
    exitNow(127);
}

pub fn exitNow(code: u8) noreturn {
    if (is_linux) linux.exit_group(code) else c._exit(code);
}

/// Exit status: `exited` with a code, or `signaled` (Rust reports -1).
pub const Status = union(enum) { exited: u8, signaled: u32 };

/// Reap `pid`. With `nohang`, null while it still runs.
pub fn waitpid(pid: pid_t, nohang: bool) Error!?Status {
    var status: u32 = 0;
    while (true) {
        const r = if (is_linux) blk: {
            // the raw syscall: wait4's status pointer type differs between std versions
            var st: u32 = 0;
            const rc = lcheck(linux.syscall4(.wait4, @bitCast(@as(isize, pid)), @intFromPtr(&st), if (nohang) linux.W.NOHANG else 0, 0));
            status = st;
            break :blk rc;
        } else blk: {
            var st: c_int = 0;
            const rc = ccheck(c.waitpid(pid, &st, if (nohang) c.W.NOHANG else 0));
            status = @bitCast(st);
            break :blk rc;
        };
        const got = r catch |e| {
            if (e == error.INTR) continue;
            return e;
        };
        if (got == 0) return null;
        break;
    }
    const W = std.posix.W;
    if (W.IFEXITED(status)) return .{ .exited = W.EXITSTATUS(status) };
    if (W.IFSIGNALED(status)) return .{ .signaled = @intCast(@intFromEnum(W.TERMSIG(status))) };
    return .{ .signaled = 0 };
}

/// SIGKILL a whole process group (best effort).
pub fn killGroup(pgid: pid_t) void {
    if (is_linux) _ = linux.kill(-pgid, linux.SIG.KILL) else _ = c.kill(-pgid, c.SIG.KILL);
}

pub fn killPid(pid: pid_t) void {
    if (is_linux) _ = linux.kill(pid, linux.SIG.KILL) else _ = c.kill(pid, c.SIG.KILL);
}

// ---------------------------------------------------------------- sockets (harness only)

pub const Listener = struct { fd: fd_t, port: u16 };

/// A TCP listener on 127.0.0.1 with an OS-assigned port.
pub fn listenLoopback() Error!Listener {
    const AF_INET = 2;
    const SOCK_STREAM: u32 = if (is_linux) linux.SOCK.STREAM | linux.SOCK.CLOEXEC else c.SOCK.STREAM;
    const fd: fd_t = if (is_linux)
        @intCast(try lcheck(linux.socket(AF_INET, SOCK_STREAM, 0)))
    else
        @intCast(try ccheck(c.socket(AF_INET, SOCK_STREAM, 0)));
    errdefer close(fd);
    if (is_darwin) _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    var addr = std.mem.zeroes(SockaddrIn);
    if (is_darwin) addr.len = @sizeOf(SockaddrIn);
    addr.family = AF_INET;
    addr.port = 0;
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001);
    if (is_linux) {
        _ = try lcheck(linux.bind(fd, @ptrCast(&addr), @sizeOf(SockaddrIn)));
        _ = try lcheck(linux.listen(fd, 64));
    } else {
        _ = try ccheck(c.bind(fd, @ptrCast(&addr), @sizeOf(SockaddrIn)));
        _ = try ccheck(c.listen(fd, 64));
    }
    var got = std.mem.zeroes(SockaddrIn);
    var len: u32 = @sizeOf(SockaddrIn);
    if (is_linux) {
        _ = try lcheck(linux.getsockname(fd, @ptrCast(&got), &len));
    } else {
        _ = try ccheck(c.getsockname(fd, @ptrCast(&got), @ptrCast(&len)));
    }
    return .{ .fd = fd, .port = std.mem.bigToNative(u16, got.port) };
}

const SockaddrIn = if (is_darwin) extern struct {
    len: u8,
    family: u8,
    port: u16,
    addr: u32,
    zero: [8]u8,
} else extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8,
};

pub fn accept(fd: fd_t) Error!fd_t {
    if (is_linux) return @intCast(try lcheck(linux.accept4(fd, null, null, linux.SOCK.CLOEXEC)));
    const s: fd_t = @intCast(try ccheck(c.accept(fd, null, null)));
    _ = c.fcntl(s, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    return s;
}

pub fn shutdownBoth(fd: fd_t) void {
    if (is_linux) _ = linux.shutdown(fd, linux.SHUT.RDWR) else _ = c.shutdown(fd, c.SHUT.RDWR);
}

test "describe names the errno like Rust" {
    var buf: [128]u8 = undefined;
    const t = describe(&buf, error.NOENT);
    try std.testing.expectEqualStrings("No such file or directory (os error 2)", t);
}
