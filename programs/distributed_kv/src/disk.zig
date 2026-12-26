//! The log's file, in a directory that one node has for itself.

const std = @import("std");
const builtin = @import("builtin");
const raft = @import("raft.zig");
const wal = @import("wal.zig");
const c = std.c;

const name = "raft.log";

pub const Dir = struct {
    fd: c.fd_t,
    lock: c.fd_t,
    log: c.fd_t = -1,

    /// With `create`, the directory and an empty log are made; there must be none yet. Without, there must be one:
    /// a node that has lost its log may not go on as if it had promised nothing.
    pub fn open(path: [:0]const u8, create: bool, id: raft.NodeId, nodes: []const raft.NodeId, salt: [16]u8) !Dir {
        if (create) _ = c.mkdir(path, 0o700);
        const fd = c.open(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
        if (fd < 0) return error.NoDataDirectory;
        errdefer _ = c.close(fd);
        const lock = c.openat(fd, "lock", .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0o600));
        if (lock < 0) return error.CannotWrite;
        errdefer _ = c.close(lock);
        if (c.flock(lock, c.LOCK.EX | c.LOCK.NB) != 0) return error.InUse;
        var self: Dir = .{ .fd = fd, .lock = lock };
        if (create) try self.make(id, nodes, salt);
        self.log = c.openat(fd, name, .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NOFOLLOW = true });
        if (self.log < 0) return error.NoLog;
        errdefer _ = c.close(self.log);
        // Its name, too, may be in the system's memory only.
        try flushFd(fd);
        return self;
    }

    fn make(self: *Dir, id: raft.NodeId, nodes: []const raft.NodeId, salt: [16]u8) !void {
        const there = c.openat(self.fd, name, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true });
        if (there >= 0) {
            _ = c.close(there);
            return error.LogExists;
        }
        // Under its name it is whole, or not there.
        self.log = c.openat(self.fd, name ++ ".new", .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0o600));
        if (self.log < 0) return error.CannotWrite;
        defer _ = c.close(self.log);
        try wal.Log.create(self.file(), id, nodes, salt);
        if (c.renameat(self.fd, name ++ ".new", self.fd, name) != 0) return error.CannotWrite;
        try flushFd(self.fd);
        // And the name of the directory; not everybody may read the one it is in.
        const above = c.openat(self.fd, "..", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
        if (above < 0) return;
        defer _ = c.close(above);
        try flushFd(above);
    }

    pub fn close(self: *Dir) void {
        _ = c.close(self.log);
        _ = c.close(self.lock);
        _ = c.close(self.fd);
    }

    pub fn file(self: *Dir) wal.File {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write, .sync = sync, .size = size, .cut = cut, .aside = aside } };
    }

    fn of(ctx: *anyopaque) *Dir {
        return @ptrCast(@alignCast(ctx));
    }

    fn read(ctx: *anyopaque, at: u64, into: []u8) !void {
        var done: usize = 0;
        while (done < into.len) {
            const n = c.pread(of(ctx).log, into[done..].ptr, into.len - done, @intCast(at + done));
            if (n < 0 and c.errno(n) == .INTR) continue;
            if (n <= 0) return error.CannotRead;
            done += @intCast(n);
        }
    }

    fn write(ctx: *anyopaque, at: u64, bytes: []const u8) !void {
        return writeAll(of(ctx).log, at, bytes);
    }

    fn sync(ctx: *anyopaque) !void {
        return flushFd(of(ctx).log);
    }

    fn size(ctx: *anyopaque) !u64 {
        const end = c.lseek(of(ctx).log, 0, c.SEEK.END);
        if (end < 0) return error.CannotRead;
        return @intCast(end);
    }

    fn cut(ctx: *anyopaque, to: u64) !void {
        const r = c.ftruncate(of(ctx).log, @intCast(to));
        if (r != 0) return failed(r);
    }

    fn aside(ctx: *anyopaque, from: u64, len: u64) !void {
        const self = of(ctx);
        const unfinished = name ++ ".damaged.new";
        const fd = c.openat(self.fd, unfinished, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return failed(fd);
        defer _ = c.close(fd);
        // A full disk gets its place back.
        errdefer _ = c.unlinkat(self.fd, unfinished, 0);
        var buf: [64 * 1024]u8 = undefined;
        var done: u64 = 0;
        while (done < len) {
            const n: usize = @intCast(@min(buf.len, len - done));
            try read(ctx, from + done, buf[0..n]);
            try writeAll(fd, done, buf[0..n]);
            done += n;
        }
        try flushFd(fd);
        for (0..1000) |i| {
            var text: [40]u8 = undefined;
            const to = try std.fmt.bufPrintSentinel(&text, name ++ ".damaged-{d}", .{i}, 0);
            const there = c.openat(self.fd, to, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true });
            if (there >= 0) {
                _ = c.close(there);
                continue;
            }
            if (c.errno(there) != .NOENT) continue;
            const r = c.renameat(self.fd, unfinished, self.fd, to);
            if (r != 0) return failed(r);
            return flushFd(self.fd);
        }
        return error.TooManyDamagedEnds;
    }
};

fn failed(result: anytype) error{ DiskFull, CannotWrite } {
    return switch (c.errno(result)) {
        .NOSPC, .DQUOT => error.DiskFull,
        else => error.CannotWrite,
    };
}

fn writeAll(fd: c.fd_t, at: u64, bytes: []const u8) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = c.pwrite(fd, bytes[done..].ptr, bytes.len - done, @intCast(at + done));
        if (n < 0 and c.errno(n) == .INTR) continue;
        if (n < 0) return failed(n);
        if (n == 0) return error.CannotWrite;
        done += @intCast(n);
    }
}

/// Once this has failed the system may have dropped the bytes, and a second call may say yes: only writing again helps.
fn flushFd(fd: c.fd_t) !void {
    // On macOS `fsync` leaves the bytes in the drive.
    if (comptime builtin.os.tag.isDarwin()) {
        if (c.fcntl(fd, c.F.FULLFSYNC, @as(c_int, 0)) == 0) return;
    }
    const r = c.fsync(fd);
    if (r != 0) return failed(r);
}
