//! What saving and recovery ask of a file system. The program passes in the operating
//! system's (`os.zig`); the tests pass in one that crashes and fails on command.

const std = @import("std");

pub const Error = error{
    NotFound,
    AccessDenied,
    ReadOnly,
    NoSpace,
    Exists,
    NotDir,
    IsDir,
    Loop,
    NameTooLong,
    Unsupported,
    Busy,
    Locked,
    Io,
};

pub fn describe(e: Error) []const u8 {
    return switch (e) {
        error.NotFound => "no such file or directory",
        error.AccessDenied => "permission denied",
        error.ReadOnly => "read-only file system",
        error.NoSpace => "no space left",
        error.Exists => "file exists",
        error.NotDir => "not a directory",
        error.IsDir => "is a directory",
        error.Loop => "too many symbolic links",
        error.NameTooLong => "name too long",
        error.Unsupported => "not supported here",
        error.Busy => "file is in use",
        error.Locked => "locked by another program",
        error.Io => "input/output error",
    };
}

pub const Handle = i32;

pub const Kind = enum { file, dir, link, other };

pub const Stat = struct {
    kind: Kind,
    /// Permission bits, set-id and sticky included.
    mode: u16,
    uid: u32,
    gid: u32,
    nlink: u32,
    size: u64,
    mtime_ns: i96,
    dev: u64,
    ino: u64,

    pub fn identity(s: Stat) Identity {
        return .{ .size = s.size, .mtime_ns = s.mtime_ns, .dev = s.dev, .ino = s.ino };
    }
};

/// Tells whether a file is still the one last read or written, unchanged.
pub const Identity = struct {
    size: u64,
    mtime_ns: i96,
    dev: u64,
    ino: u64,

    pub fn eql(a: Identity, b: Identity) bool {
        return a.size == b.size and a.mtime_ns == b.mtime_ns and a.dev == b.dev and a.ino == b.ino;
    }
};

pub const OpenMode = enum {
    /// Follows symbolic links.
    read,
    /// Must not exist; not even a dangling link by that name.
    create_new,
    /// Must exist and not be a link. Not truncated.
    write_existing,
    /// Read and write, made if missing; not through a link.
    read_write,
};

pub const Fs = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        open: *const fn (*anyopaque, path: []const u8, mode: OpenMode, perm: u16) Error!Handle,
        read: *const fn (*anyopaque, Handle, off: u64, buf: []u8) Error!usize,
        write: *const fn (*anyopaque, Handle, off: u64, bytes: []const u8) Error!usize,
        truncate: *const fn (*anyopaque, Handle, size: u64) Error!void,
        sync: *const fn (*anyopaque, Handle) Error!void,
        close: *const fn (*anyopaque, Handle) Error!void,
        statHandle: *const fn (*anyopaque, Handle) Error!Stat,
        /// Follows symbolic links.
        stat: *const fn (*anyopaque, path: []const u8) Error!Stat,
        /// The target of a symbolic link; `NotFound`, or `Unsupported` when it is not a link.
        readLink: *const fn (*anyopaque, path: []const u8, buf: []u8) Error![]u8,
        rename: *const fn (*anyopaque, from: []const u8, to: []const u8) Error!void,
        unlink: *const fn (*anyopaque, path: []const u8) Error!void,
        /// Make the names in a directory durable.
        syncDir: *const fn (*anyopaque, path: []const u8) Error!void,
        chmod: *const fn (*anyopaque, Handle, mode: u16) Error!void,
        chown: *const fn (*anyopaque, Handle, uid: u32, gid: u32) Error!void,
        /// Copy access control lists and user attributes from the file at `path`.
        copyAttributes: *const fn (*anyopaque, path: []const u8, to: Handle) Error!void,
        /// Take the file for this process until it is closed; `Locked` when another has it.
        lock: *const fn (*anyopaque, Handle) Error!void,
    };

    pub fn open(f: Fs, path: []const u8, mode: OpenMode, perm: u16) Error!Handle {
        return f.vtable.open(f.ctx, path, mode, perm);
    }
    pub fn read(f: Fs, h: Handle, off: u64, buf: []u8) Error!usize {
        return f.vtable.read(f.ctx, h, off, buf);
    }
    pub fn writeAll(f: Fs, h: Handle, off: u64, bytes: []const u8) Error!void {
        var done: usize = 0;
        while (done < bytes.len) {
            const n = try f.vtable.write(f.ctx, h, off + done, bytes[done..]);
            if (n == 0) return error.Io;
            done += n;
        }
    }
    pub fn truncate(f: Fs, h: Handle, size: u64) Error!void {
        return f.vtable.truncate(f.ctx, h, size);
    }
    pub fn sync(f: Fs, h: Handle) Error!void {
        return f.vtable.sync(f.ctx, h);
    }
    pub fn close(f: Fs, h: Handle) Error!void {
        return f.vtable.close(f.ctx, h);
    }
    pub fn statHandle(f: Fs, h: Handle) Error!Stat {
        return f.vtable.statHandle(f.ctx, h);
    }
    pub fn stat(f: Fs, path: []const u8) Error!Stat {
        return f.vtable.stat(f.ctx, path);
    }
    pub fn readLink(f: Fs, path: []const u8, buf: []u8) Error![]u8 {
        return f.vtable.readLink(f.ctx, path, buf);
    }
    pub fn rename(f: Fs, from: []const u8, to: []const u8) Error!void {
        return f.vtable.rename(f.ctx, from, to);
    }
    pub fn unlink(f: Fs, path: []const u8) Error!void {
        return f.vtable.unlink(f.ctx, path);
    }
    pub fn syncDir(f: Fs, path: []const u8) Error!void {
        return f.vtable.syncDir(f.ctx, path);
    }
    pub fn chmod(f: Fs, h: Handle, mode: u16) Error!void {
        return f.vtable.chmod(f.ctx, h, mode);
    }
    pub fn chown(f: Fs, h: Handle, uid: u32, gid: u32) Error!void {
        return f.vtable.chown(f.ctx, h, uid, gid);
    }
    pub fn copyAttributes(f: Fs, path: []const u8, to: Handle) Error!void {
        return f.vtable.copyAttributes(f.ctx, path, to);
    }
    pub fn lock(f: Fs, h: Handle) Error!void {
        return f.vtable.lock(f.ctx, h);
    }

    /// The whole of an open file, at most `max` bytes.
    pub fn readAll(f: Fs, gpa: std.mem.Allocator, h: Handle, max: usize) (Error || error{ OutOfMemory, TooLarge })![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(gpa);
        while (true) {
            try out.ensureUnusedCapacity(gpa, 1 << 16);
            const n = try f.read(h, out.items.len, out.unusedCapacitySlice());
            if (n == 0) break;
            out.items.len += n;
            if (out.items.len > max) return error.TooLarge;
        }
        return out.toOwnedSlice(gpa);
    }
};

pub const max_path = 4096;

pub fn dirName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return ".";
    return if (slash == 0) "/" else path[0..slash];
}

pub fn baseName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

/// `name` in the directory `dir`, written into `buf`.
pub fn join(buf: []u8, dir: []const u8, name: []const u8) Error![]u8 {
    const sep = if (dir.len == 0 or dir[dir.len - 1] == '/') "" else "/";
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ dir, sep, name }) catch error.NameTooLong;
}

/// Follow symbolic links from `path` to the name of the file itself, which need not exist.
/// Links in the directories before it are left to the system.
pub fn resolve(f: Fs, path: []const u8, buf: *[max_path]u8) Error![]u8 {
    if (path.len > buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    var len = path.len;
    var link: [max_path]u8 = undefined;
    for (0..40) |_| {
        const target = f.readLink(buf[0..len], &link) catch |e| switch (e) {
            error.NotFound, error.Unsupported => return buf[0..len],
            else => return e,
        };
        if (target.len == 0) return error.NotFound;
        if (target[0] == '/') {
            @memcpy(buf[0..target.len], target);
            len = target.len;
        } else {
            const dir = if (std.mem.lastIndexOfScalar(u8, buf[0..len], '/')) |s| s + 1 else 0;
            if (dir + target.len > buf.len) return error.NameTooLong;
            @memcpy(buf[dir..][0..target.len], target);
            len = dir + target.len;
        }
    }
    return error.Loop;
}
