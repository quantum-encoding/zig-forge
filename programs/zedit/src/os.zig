//! The operating system behind `fs.zig`: raw system calls on Linux (so a static binary needs
//! no C library, which is how Zigix runs it), libSystem on macOS.

const std = @import("std");
const builtin = @import("builtin");
const fs_mod = @import("fs.zig");

const linux = std.os.linux;
const c = std.c;
const is_linux = builtin.os.tag == .linux;

const Error = fs_mod.Error;
const Handle = fs_mod.Handle;
const E = if (is_linux) linux.E else c.E;

var dummy: u8 = 0;

pub fn fs() fs_mod.Fs {
    return .{ .ctx = &dummy, .vtable = &.{
        .open = open,
        .read = read,
        .write = write,
        .truncate = truncate,
        .sync = sync,
        .close = close,
        .statHandle = statHandle,
        .stat = stat,
        .readLink = readLink,
        .rename = rename,
        .unlink = unlink,
        .syncDir = syncDir,
        .chmod = chmod,
        .chown = chown,
        .copyAttributes = copyAttributes,
        .lock = lock,
    } };
}

const Path = struct {
    buf: [fs_mod.max_path + 1]u8,

    fn from(p: *Path, s: []const u8) Error![*:0]const u8 {
        if (s.len > fs_mod.max_path) return error.NameTooLong;
        // A NUL would silently name another file.
        if (s.len == 0 or std.mem.indexOfScalar(u8, s, 0) != null) return error.NotFound;
        @memcpy(p.buf[0..s.len], s);
        p.buf[s.len] = 0;
        return p.buf[0..s.len :0];
    }
};

fn toError(e: E) Error {
    return switch (e) {
        .NOENT => error.NotFound,
        .ACCES, .PERM => error.AccessDenied,
        .ROFS => error.ReadOnly,
        .NOSPC, .DQUOT, .FBIG => error.NoSpace,
        .EXIST => error.Exists,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .LOOP => error.Loop,
        .NAMETOOLONG => error.NameTooLong,
        .NOSYS, .OPNOTSUPP, .INVAL => error.Unsupported,
        .BUSY, .TXTBSY, .XDEV => error.Busy,
        .AGAIN => error.Locked,
        else => error.Io,
    };
}

/// The result of a system call (Linux) or C function (elsewhere); null means it was
/// interrupted and should be repeated.
fn check(rc: anytype) Error!?usize {
    if (is_linux) {
        const e = linux.errno(rc);
        if (e == .SUCCESS) return rc;
        if (e == .INTR) return null;
        return toError(e);
    }
    if (rc >= 0) return @intCast(rc);
    const e: E = @fromBackingInt(@intCast(c._errno().*));
    if (e == .INTR) return null;
    return toError(e);
}

fn done(rc: anytype) Error!void {
    _ = try check(rc);
}

fn openRaw(path: [*:0]const u8, flags: if (is_linux) linux.O else c.O, perm: u16) Error!Handle {
    while (true) {
        const rc = if (is_linux) linux.openat(linux.AT.FDCWD, path, flags, perm) else c.open(path, flags, @as(c.mode_t, perm));
        if (try check(rc)) |fd| return @intCast(fd);
    }
}

fn open(_: *anyopaque, path: []const u8, mode: fs_mod.OpenMode, perm: u16) Error!Handle {
    var p: Path = undefined;
    const z = try p.from(path);
    // NONBLOCK: opening a pipe nobody writes to must not hang; it changes nothing for files.
    return openRaw(z, switch (mode) {
        .read => .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true },
        .create_new => .{ .ACCMODE = .RDWR, .CLOEXEC = true, .CREAT = true, .EXCL = true, .NOFOLLOW = true },
        .write_existing => .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true },
        .read_write => .{ .ACCMODE = .RDWR, .CLOEXEC = true, .CREAT = true, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true },
    }, perm);
}

fn read(_: *anyopaque, h: Handle, off: u64, buf: []u8) Error!usize {
    const at = std.math.cast(i64, off) orelse return error.Io;
    while (true) {
        const rc = if (is_linux) linux.pread(h, buf.ptr, buf.len, at) else c.pread(h, buf.ptr, buf.len, at);
        if (try check(rc)) |n| return n;
    }
}

fn write(_: *anyopaque, h: Handle, off: u64, bytes: []const u8) Error!usize {
    const at = std.math.cast(i64, off) orelse return error.NoSpace;
    while (true) {
        const rc = if (is_linux) linux.pwrite(h, bytes.ptr, bytes.len, at) else c.pwrite(h, bytes.ptr, bytes.len, at);
        if (try check(rc)) |n| return n;
    }
}

fn truncate(_: *anyopaque, h: Handle, size: u64) Error!void {
    const n = std.math.cast(i64, size) orelse return error.NoSpace;
    try done(if (is_linux) linux.ftruncate(h, n) else c.ftruncate(h, n));
}

fn sync(_: *anyopaque, h: Handle) Error!void {
    if (!is_linux) {
        // fsync alone leaves the data in the drive's cache on macOS.
        const F_FULLFSYNC = 51;
        if (c.fcntl(h, F_FULLFSYNC, @as(c_int, 0)) == 0) return;
    }
    while (true) {
        if (try check(if (is_linux) linux.fsync(h) else c.fsync(h))) |_| return;
    }
}

fn close(_: *anyopaque, h: Handle) Error!void {
    // Never repeated: after EINTR the descriptor is gone.
    try done(if (is_linux) linux.close(h) else c.close(h));
}

fn kindOf(mode: u32) fs_mod.Kind {
    return switch (mode & 0o170000) {
        0o100000 => .file,
        0o040000 => .dir,
        0o120000 => .link,
        else => .other,
    };
}

fn statAt(dir: Handle, path: [*:0]const u8, flags: u32) Error!fs_mod.Stat {
    if (is_linux) {
        var s: linux.Statx = undefined;
        try done(linux.statx(dir, path, flags, linux.STATX.BASIC_STATS, &s));
        return .{
            .kind = kindOf(s.mode),
            .mode = s.mode & 0o7777,
            .uid = s.uid,
            .gid = s.gid,
            .nlink = s.nlink,
            .size = s.size,
            .mtime_ns = @as(i96, s.mtime.sec) * std.time.ns_per_s + s.mtime.nsec,
            .dev = @as(u64, s.dev_major) << 32 | s.dev_minor,
            .ino = s.ino,
        };
    }
    var s: c.Stat = undefined;
    try done(if (flags & 0x8000_0000 != 0) c.fstat(dir, &s) else c.fstatat(dir, path, &s, 0));
    const t = s.mtime();
    return .{
        .kind = kindOf(s.mode),
        .mode = @intCast(s.mode & 0o7777),
        .uid = s.uid,
        .gid = s.gid,
        .nlink = s.nlink,
        .size = @intCast(@max(s.size, 0)),
        .mtime_ns = @as(i96, t.sec) * std.time.ns_per_s + t.nsec,
        .dev = @as(u32, @bitCast(s.dev)),
        .ino = s.ino,
    };
}

fn statHandle(_: *anyopaque, h: Handle) Error!fs_mod.Stat {
    return statAt(h, "", if (is_linux) linux.AT.EMPTY_PATH else 0x8000_0000);
}

fn stat(_: *anyopaque, path: []const u8) Error!fs_mod.Stat {
    var p: Path = undefined;
    return statAt(if (is_linux) linux.AT.FDCWD else c.AT.FDCWD, try p.from(path), 0);
}

fn readLink(_: *anyopaque, path: []const u8, buf: []u8) Error![]u8 {
    var p: Path = undefined;
    const z = try p.from(path);
    const rc = if (is_linux)
        linux.readlinkat(linux.AT.FDCWD, z, buf.ptr, buf.len)
    else
        c.readlinkat(c.AT.FDCWD, z, buf.ptr, buf.len);
    const n = try check(rc) orelse return error.Io;
    if (n == buf.len) return error.NameTooLong;
    return buf[0..n];
}

fn rename(_: *anyopaque, from: []const u8, to: []const u8) Error!void {
    var a: Path = undefined;
    var b: Path = undefined;
    const x = try a.from(from);
    const y = try b.from(to);
    try done(if (is_linux)
        linux.renameat2(linux.AT.FDCWD, x, linux.AT.FDCWD, y, .{})
    else
        c.renameat(c.AT.FDCWD, x, c.AT.FDCWD, y));
}

fn unlink(_: *anyopaque, path: []const u8) Error!void {
    var p: Path = undefined;
    const z = try p.from(path);
    try done(if (is_linux) linux.unlinkat(linux.AT.FDCWD, z, 0) else c.unlinkat(c.AT.FDCWD, z, 0));
}

fn syncDir(ctx: *anyopaque, path: []const u8) Error!void {
    var p: Path = undefined;
    const h = try openRaw(try p.from(path), .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true }, 0);
    defer close(ctx, h) catch {};
    try sync(ctx, h);
}

fn chmod(_: *anyopaque, h: Handle, mode: u16) Error!void {
    try done(if (is_linux) linux.fchmod(h, mode) else c.fchmod(h, mode));
}

fn chown(_: *anyopaque, h: Handle, uid: u32, gid: u32) Error!void {
    try done(if (is_linux) linux.fchown(h, uid, gid) else c.fchown(h, uid, gid));
}

fn copyAttributes(ctx: *anyopaque, path: []const u8, to: Handle) Error!void {
    var p: Path = undefined;
    const z = try p.from(path);
    if (!is_linux) {
        const mac = struct {
            extern "c" fn fcopyfile(from: c_int, to: c_int, state: ?*anyopaque, flags: u32) c_int;
        };
        const from = try openRaw(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        defer close(ctx, from) catch {};
        const acl_and_xattr = 1 << 0 | 1 << 2;
        return done(mac.fcopyfile(from, to, null, acl_and_xattr));
    }
    var names: [1 << 14]u8 = undefined;
    const n = (check(linux.listxattr(z, &names, names.len)) catch |e| switch (e) {
        error.Unsupported => return,
        else => return e,
    }) orelse return error.Io;
    var it = std.mem.splitScalar(u8, names[0..n], 0);
    while (it.next()) |name| {
        // The rest (security labels, capabilities) belong to the system, which sets them.
        if (!std.mem.startsWith(u8, name, "user.") and !std.mem.eql(u8, name, "system.posix_acl_access")) continue;
        var value: [1 << 16]u8 = undefined;
        const nz: [*:0]const u8 = names[@intFromPtr(name.ptr) - @intFromPtr(&names) ..][0..name.len :0];
        const len = try check(linux.lgetxattr(z, nz, &value, value.len)) orelse return error.Io;
        try done(linux.fsetxattr(to, nz, &value, len, 0));
    }
}

fn lock(_: *anyopaque, h: Handle) Error!void {
    const exclusive_now = 2 | 4;
    const mac = struct {
        extern "c" fn flock(fd: c_int, operation: c_int) c_int;
    };
    _ = check(if (is_linux) linux.flock(h, exclusive_now) else mac.flock(h, exclusive_now)) catch |e| switch (e) {
        // Without locks two editors could share a journal; one still works.
        error.Unsupported => return,
        else => return e,
    };
}

// ---- beyond `Fs` ----

pub fn mkdir(path: []const u8, mode: u16) Error!void {
    var p: Path = undefined;
    const z = try p.from(path);
    try done(if (is_linux) linux.mkdirat(linux.AT.FDCWD, z, mode) else c.mkdir(z, mode));
}

/// Make `path` and the directories above it, private to the user.
pub fn mkdirAll(path: []const u8) Error!void {
    var at: usize = 1;
    while (at <= path.len) : (at += 1) {
        if (at < path.len and path[at] != '/') continue;
        mkdir(path[0..at], 0o700) catch |e| switch (e) {
            error.Exists => {},
            else => {
                // Above a home directory even asking may be refused.
                const s = stat(&dummy, path[0..at]) catch return e;
                if (s.kind != .dir) return error.NotDir;
            },
        };
    }
}

pub fn seed() u64 {
    var b: [8]u8 = undefined;
    if (is_linux) {
        if (linux.getrandom(&b, b.len, 0) != b.len) {
            var ts: linux.timespec = undefined;
            _ = linux.clock_gettime(.MONOTONIC, &ts);
            return @as(u64, @bitCast(@as(i64, ts.nsec))) *% 0x9E3779B97F4A7C15 ^ @as(u32, @bitCast(linux.getpid()));
        }
    } else c.arc4random_buf(&b, b.len);
    return @bitCast(b);
}

/// Write to a terminal or pipe; gives up on an error.
pub fn writeAll(fd: Handle, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = check(if (is_linux) linux.write(fd, rest.ptr, rest.len) else c.write(fd, rest.ptr, rest.len)) catch return;
        rest = rest[n orelse 0 ..];
    }
}

pub fn monotonicMs() u64 {
    var ts: std.posix.timespec = undefined;
    _ = if (is_linux) linux.clock_gettime(.MONOTONIC, &ts) else c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

var terminal: ?if (is_linux) linux.termios else c.termios = null;

/// Keep the terminal's settings, for `restoreTerminal` after a panic.
pub fn rememberTerminal() void {
    var t: if (is_linux) linux.termios else c.termios = undefined;
    const ok = if (is_linux) linux.errno(linux.ioctl(0, linux.T.CGETS, @intFromPtr(&t))) == .SUCCESS else c.tcgetattr(0, &t) == 0;
    if (ok) terminal = t;
}

pub fn restoreTerminal() void {
    const t = terminal orelse return;
    _ = if (is_linux) linux.ioctl(0, linux.T.CSETS, @intFromPtr(&t)) else c.tcsetattr(0, .NOW, &t);
}

pub fn isTerminal(fd: Handle) bool {
    if (is_linux) {
        var t: linux.termios = undefined;
        return linux.errno(linux.ioctl(fd, linux.T.CGETS, @intFromPtr(&t))) == .SUCCESS;
    }
    return c.isatty(fd) == 1;
}

/// Permissions a new file gets here.
pub fn newFileMode() u16 {
    if (is_linux) {
        const old = linux.syscall1(.umask, 0o077);
        _ = linux.syscall1(.umask, old);
        return 0o666 & ~@as(u16, @intCast(old & 0o777));
    }
    const old = c.umask(0o077);
    _ = c.umask(old);
    return 0o666 & ~@as(u16, @intCast(old & 0o777));
}

/// The current directory, for making paths absolute.
pub fn cwd(buf: []u8) Error![]u8 {
    if (is_linux) {
        const n = try check(linux.getcwd(buf.ptr, buf.len)) orelse return error.Io;
        // The count includes the NUL.
        return buf[0 .. n - 1];
    }
    const p = c.getcwd(buf.ptr, buf.len) orelse return error.Io;
    return std.mem.span(@as([*:0]u8, @ptrCast(p))); // zig-lens-ignore: NAKED-POINTER-CAST getcwd ends its answer with NUL
}

/// Names in a directory that start with `prefix`, at most `max` of them, allocated.
pub fn list(a: std.mem.Allocator, path: []const u8, prefix: []const u8, max: usize) (Error || error{OutOfMemory})![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var p: Path = undefined;
    const z = try p.from(path);
    if (is_linux) {
        const h = try openRaw(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true }, 0);
        defer close(&dummy, h) catch {};
        var buf: [1 << 14]u8 align(8) = undefined;
        while (out.items.len < max) {
            const n = try check(linux.getdents64(h, &buf, buf.len)) orelse continue;
            if (n == 0) break;
            var at: usize = 0;
            while (at + 19 <= n) {
                // u64 inode, i64 offset, u16 record length, u8 type, name
                const len = std.mem.readInt(u16, buf[at + 16 ..][0..2], .native);
                if (len < 20 or at + len > n) return error.Io;
                const name = std.mem.sliceTo(buf[at + 19 .. at + len], 0);
                if (std.mem.startsWith(u8, name, prefix) and out.items.len < max) try out.append(a, try a.dupe(u8, name));
                at += len;
            }
        }
        return out.items;
    }
    const d = c.opendir(z) orelse return error.NotFound;
    defer _ = c.closedir(d);
    while (out.items.len < max) {
        const e = c.readdir(d) orelse break;
        const name = std.mem.sliceTo(&e.name, 0);
        if (std.mem.startsWith(u8, name, prefix)) try out.append(a, try a.dupe(u8, name));
    }
    return out.items;
}
