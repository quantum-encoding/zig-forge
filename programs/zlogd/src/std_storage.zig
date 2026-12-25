//! Storage over a directory, through std.Io: one file per segment, `<16 hex digits>.zlog`.
const std = @import("std");
const builtin = @import("builtin");
const zlog = @import("zlog");
const Error = zlog.storage.Error;
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;

pub const name_len = 21;

/// Where in the log directory the entries of ordinary users are: a log of its own.
pub const user_dir = "user";

pub fn segmentName(id: u64) [name_len]u8 {
    var b: [name_len]u8 = undefined;
    for (b[0..16], 0..) |*c, i| c.* = "0123456789abcdef"[@as(u4, @truncate(id >> @intCast(60 - 4 * i)))];
    b[16..].* = ".zlog".*;
    return b;
}

/// Only the exact spelling `segmentName` produces.
pub fn parseName(name: []const u8) ?u64 {
    if (name.len != name_len or !std.mem.endsWith(u8, name, ".zlog")) return null;
    for (name[0..16]) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return std.fmt.parseInt(u64, name[0..16], 16) catch null;
}

pub fn syncDir(io: Io, dir: Dir) !void {
    // A directory is synced like a file.
    const f: File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try f.sync(io);
}

pub const DirStorage = struct {
    io: Io,
    /// Opened with `.iterate = true`.
    dir: Dir,
    /// 0640: the owner writes, the log group reads.
    mode: std.posix.mode_t = 0o640,
    /// The file used last, kept open.
    file: ?File = null,
    file_id: u64 = 0,
    writable: bool,

    pub fn storage(d: *DirStorage) zlog.Storage {
        return .{ .ctx = d, .vtable = &vtable };
    }

    pub fn close(d: *DirStorage) void {
        if (d.file) |f| f.close(d.io);
        d.file = null;
    }

    const vtable: zlog.Storage.VTable = .{
        .list = list,
        .size = size,
        .read = read,
        .create = create,
        .write = write,
        .truncate = truncate,
        .sync = sync,
        .syncNames = syncNames,
        .remove = remove,
    };

    fn self(ctx: *anyopaque) *DirStorage {
        return @ptrCast(@alignCast(ctx));
    }

    fn map(err: anyerror) Error {
        return switch (err) {
            error.NoSpaceLeft, error.DiskQuota, error.FileTooBig => error.NoSpace,
            error.FileNotFound => error.NotFound,
            else => error.Failed,
        };
    }

    fn open(d: *DirStorage, id: u64) Error!File {
        if (d.file) |f| if (d.file_id == id) return f;
        const f = d.dir.openFile(d.io, &segmentName(id), .{
            .mode = if (d.writable) .read_write else .read_only,
            .follow_symlinks = false,
        }) catch |err| return map(err);
        // Only a regular file is a segment.
        const st = f.stat(d.io) catch |err| {
            f.close(d.io);
            return map(err);
        };
        if (st.kind != .file) {
            f.close(d.io);
            return error.Failed;
        }
        d.close();
        d.file = f;
        d.file_id = id;
        return f;
    }

    fn list(ctx: *anyopaque, out: []u64) Error![]u64 {
        const d = self(ctx);
        var n: usize = 0;
        var it = d.dir.iterate();
        while (it.next(d.io) catch |err| return map(err)) |e| {
            const id = parseName(e.name) orelse continue;
            if (n == out.len) return error.TooManySegments;
            out[n] = id;
            n += 1;
        }
        return out[0..n];
    }

    fn size(ctx: *anyopaque, id: u64) Error!u64 {
        const d = self(ctx);
        return (try d.open(id)).length(d.io) catch |err| return map(err);
    }

    fn read(ctx: *anyopaque, id: u64, offset: u64, buf: []u8) Error!usize {
        const d = self(ctx);
        return (try d.open(id)).readPositionalAll(d.io, buf, offset) catch |err| return map(err);
    }

    fn create(ctx: *anyopaque, id: u64) Error!void {
        const d = self(ctx);
        const f = d.dir.createFile(d.io, &segmentName(id), .{
            .read = true,
            .exclusive = true,
            .permissions = .fromMode(d.mode),
        }) catch |err| return map(err);
        d.close();
        d.file = f;
        d.file_id = id;
    }

    fn write(ctx: *anyopaque, id: u64, offset: u64, bytes: []const u8) Error!void {
        const d = self(ctx);
        (try d.open(id)).writePositionalAll(d.io, bytes, offset) catch |err| return map(err);
    }

    fn truncate(ctx: *anyopaque, id: u64, len: u64) Error!void {
        const d = self(ctx);
        (try d.open(id)).setLength(d.io, len) catch |err| return map(err);
    }

    fn sync(ctx: *anyopaque, id: u64) Error!void {
        const d = self(ctx);
        (try d.open(id)).sync(d.io) catch |err| return map(err);
    }

    fn syncNames(ctx: *anyopaque) Error!void {
        const d = self(ctx);
        syncDir(d.io, d.dir) catch |err| return map(err);
    }

    fn remove(ctx: *anyopaque, id: u64) Error!void {
        const d = self(ctx);
        if (d.file != null and d.file_id == id) d.close();
        d.dir.deleteFile(d.io, &segmentName(id)) catch |err| return map(err);
    }
};
