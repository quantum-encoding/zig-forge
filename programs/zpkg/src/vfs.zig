//! The few filesystem operations zpkg uses. Paths are relative to the system's root, without a
//! leading slash. There is no "replace by rename": see DECISIONS.md section 6. The one link that is
//! replaced lives on a filesystem in memory.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ FileNotFound, PathAlreadyExists, NotDir, IsDir, DirNotEmpty, NoSpaceLeft, ReadOnly, NotPermitted, IoFailed, OutOfMemory };

pub const Handle = u64;
pub const Kind = enum { file, dir, link, other };
pub const Stat = struct { kind: Kind, size: u64 = 0, mode: u16 = 0 };
pub const Entry = struct { name: []const u8, kind: Kind };

pub const Fs = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        mkdir: *const fn (*anyopaque, []const u8) Error!void,
        /// A new file; never an existing one, never through a link.
        createNew: *const fn (*anyopaque, []const u8, u16) Error!Handle,
        /// An existing regular file for writing in place; `FileNotFound` through a link.
        openWrite: *const fn (*anyopaque, []const u8) Error!Handle,
        /// A regular file for reading; `FileNotFound` through a link.
        openRead: *const fn (*anyopaque, []const u8) Error!Handle,
        read: *const fn (*anyopaque, Handle, u64, []u8) Error!usize,
        write: *const fn (*anyopaque, Handle, u64, []const u8) Error!void,
        setLen: *const fn (*anyopaque, Handle, u64) Error!void,
        sync: *const fn (*anyopaque, Handle) Error!void,
        close: *const fn (*anyopaque, Handle) void,
        symlink: *const fn (*anyopaque, target: []const u8, path: []const u8) Error!void,
        readLink: *const fn (*anyopaque, Allocator, []const u8) Error![]const u8,
        /// Point the link at `path` elsewhere. Atomic for readers; need not survive a power cut.
        replaceLink: *const fn (*anyopaque, target: []const u8, path: []const u8) Error!void,
        /// Of the path itself, not what a link points to.
        lstat: *const fn (*anyopaque, []const u8) Error!?Stat,
        list: *const fn (*anyopaque, Allocator, []const u8) Error![]Entry,
        unlink: *const fn (*anyopaque, []const u8) Error!void,
        rmdir: *const fn (*anyopaque, []const u8) Error!void,
        syncDir: *const fn (*anyopaque, []const u8) Error!void,
        /// Flush every name on the filesystem that `folders` are on, or at least those in them.
        syncAll: ?*const fn (*anyopaque, folders: []const []const u8) Error!void = null,
        /// A new directory that only its owner can look into, from the start.
        mkdirOwn: ?*const fn (*anyopaque, []const u8) Error!void = null,
        /// Give `to` the owner and then the mode of `from`.
        ownAs: ?*const fn (*anyopaque, from: Handle, to: Handle) Error!void = null,
    };

    /// Made if it is not there; its parents must be.
    pub fn mkdir(fs: Fs, path: []const u8) Error!void {
        fs.vtable.mkdir(fs.ctx, path) catch |e| {
            if (e != error.PathAlreadyExists) return e;
            const st = try fs.lstat(path) orelse return error.IoFailed;
            if (st.kind != .dir) return error.NotDir;
        };
    }

    pub fn mkdirNew(fs: Fs, path: []const u8) Error!void {
        return fs.vtable.mkdir(fs.ctx, path);
    }

    /// The names in `folders` at least, and in what is below them where the filesystem can do that.
    pub fn syncAll(fs: Fs, folders: []const []const u8) Error!void {
        if (fs.vtable.syncAll) |f| return f(fs.ctx, folders);
        for (folders) |f| try fs.syncDir(f);
    }
    pub fn mkdirOwn(fs: Fs, path: []const u8) Error!void {
        return if (fs.vtable.mkdirOwn) |f| f(fs.ctx, path) else fs.vtable.mkdir(fs.ctx, path);
    }
    pub fn ownAs(fs: Fs, from: Handle, to: Handle) Error!void {
        if (fs.vtable.ownAs) |f| return f(fs.ctx, from, to);
    }

    /// `path` and every directory above it, each flushed into its parent when it is new.
    pub fn mkdirAll(fs: Fs, path: []const u8) Error!void {
        var at: usize = 0;
        while (at < path.len) {
            const end = std.mem.indexOfScalarPos(u8, path, at, '/') orelse path.len;
            const part = path[0..end];
            if (part.len != 0) {
                // A link to a directory will do above the last part, as /run or /etc may be one.
                const there = try fs.lstat(part);
                if (there == null) {
                    try fs.mkdir(part);
                    try fs.syncDir(parentOf(part));
                }
            }
            at = end + 1;
        }
    }

    pub fn createNew(fs: Fs, path: []const u8, mode: u16) Error!Handle {
        return fs.vtable.createNew(fs.ctx, path, mode);
    }
    pub fn openWrite(fs: Fs, path: []const u8) Error!Handle {
        return fs.vtable.openWrite(fs.ctx, path);
    }
    pub fn openRead(fs: Fs, path: []const u8) Error!Handle {
        return fs.vtable.openRead(fs.ctx, path);
    }
    pub fn read(fs: Fs, h: Handle, offset: u64, buf: []u8) Error!usize {
        return fs.vtable.read(fs.ctx, h, offset, buf);
    }
    pub fn write(fs: Fs, h: Handle, offset: u64, bytes: []const u8) Error!void {
        return fs.vtable.write(fs.ctx, h, offset, bytes);
    }
    pub fn setLen(fs: Fs, h: Handle, len: u64) Error!void {
        return fs.vtable.setLen(fs.ctx, h, len);
    }
    pub fn sync(fs: Fs, h: Handle) Error!void {
        return fs.vtable.sync(fs.ctx, h);
    }
    pub fn close(fs: Fs, h: Handle) void {
        fs.vtable.close(fs.ctx, h);
    }
    pub fn symlink(fs: Fs, target: []const u8, path: []const u8) Error!void {
        return fs.vtable.symlink(fs.ctx, target, path);
    }
    pub fn readLink(fs: Fs, a: Allocator, path: []const u8) Error![]const u8 {
        return fs.vtable.readLink(fs.ctx, a, path);
    }
    pub fn replaceLink(fs: Fs, target: []const u8, path: []const u8) Error!void {
        return fs.vtable.replaceLink(fs.ctx, target, path);
    }
    pub fn lstat(fs: Fs, path: []const u8) Error!?Stat {
        return fs.vtable.lstat(fs.ctx, path);
    }
    /// Sorted by name.
    pub fn list(fs: Fs, a: Allocator, path: []const u8) Error![]Entry {
        const entries = try fs.vtable.list(fs.ctx, a, path);
        std.mem.sort(Entry, entries, {}, struct {
            fn lt(_: void, x: Entry, y: Entry) bool {
                return std.mem.order(u8, x.name, y.name) == .lt;
            }
        }.lt);
        return entries;
    }
    pub fn unlink(fs: Fs, path: []const u8) Error!void {
        return fs.vtable.unlink(fs.ctx, path);
    }
    pub fn rmdir(fs: Fs, path: []const u8) Error!void {
        return fs.vtable.rmdir(fs.ctx, path);
    }
    pub fn syncDir(fs: Fs, path: []const u8) Error!void {
        return fs.vtable.syncDir(fs.ctx, path);
    }

    /// A whole file, or null when there is none or it is longer than `max`.
    pub fn readFile(fs: Fs, a: Allocator, path: []const u8, max: usize) Error!?[]u8 {
        const h = fs.openRead(path) catch |e| return if (e == error.FileNotFound) null else e;
        defer fs.close(h);
        const st = try fs.lstat(path) orelse return null;
        if (st.size > max) return null;
        const buf = try a.alloc(u8, @intCast(st.size));
        var n: usize = 0;
        while (n < buf.len) {
            const got = try fs.read(h, n, buf[n..]);
            if (got == 0) break;
            n += got;
        }
        return buf[0..n];
    }

    /// A new file with this content, flushed. The directory's entry for it is the caller's to flush.
    pub fn writeNew(fs: Fs, path: []const u8, mode: u16, bytes: []const u8) Error!void {
        const h = try fs.createNew(path, mode);
        defer fs.close(h);
        try fs.write(h, 0, bytes);
        try fs.sync(h);
    }

    /// Everything below `path` and `path` itself. No link is followed.
    pub fn removeTree(fs: Fs, a: Allocator, path: []const u8, depth: usize) Error!void {
        const st = try fs.lstat(path) orelse return;
        if (st.kind != .dir) return fs.unlink(path);
        if (depth == 0) return error.IoFailed;
        for (try fs.list(a, path)) |e| {
            const child = try std.fmt.allocPrint(a, "{s}/{s}", .{ path, e.name });
            try fs.removeTree(a, child, depth - 1);
        }
        try fs.rmdir(path);
    }
};

pub fn parentOf(path: []const u8) []const u8 {
    return path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse 0];
}

/// A `std.Io.Reader` over an open file.
pub const FileReader = struct {
    fs: Fs,
    handle: Handle,
    pos: u64 = 0,
    interface: std.Io.Reader,

    pub fn init(fs: Fs, handle: Handle, buffer: []u8) FileReader {
        return .{ .fs = fs, .handle = handle, .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *FileReader = @alignCast(@fieldParentPtr("interface", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = self.fs.read(self.handle, self.pos, dest) catch return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        self.pos += n;
        w.advance(n);
        return n;
    }
};

/// A `std.Io.Writer` that appends to an open file.
pub const FileWriter = struct {
    fs: Fs,
    handle: Handle,
    pos: u64 = 0,
    /// Why a write failed, which `std.Io.Writer` cannot say.
    err: ?Error = null,
    interface: std.Io.Writer,

    pub fn init(fs: Fs, handle: Handle, buffer: []u8) FileWriter {
        return .{ .fs = fs, .handle = handle, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn put(self: *FileWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        self.fs.write(self.handle, self.pos, bytes) catch |e| {
            self.err = e;
            return error.WriteFailed;
        };
        self.pos += bytes.len;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *FileWriter = @alignCast(@fieldParentPtr("interface", w));
        try self.put(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try self.put(d);
            n += d.len;
        }
        for (0..splat) |_| {
            try self.put(data[data.len - 1]);
            n += data[data.len - 1].len;
        }
        return n;
    }
};
