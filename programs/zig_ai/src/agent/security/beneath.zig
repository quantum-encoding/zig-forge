// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! The tools' files, reached from the sandbox's root one name at a time.
//!
//! A path that was validated has no links in it. A process that a command left behind can put
//! one there before the path is used, so none is followed here: a link in the way is an error.
//! openat2 with RESOLVE_BENEATH would add nothing, as there is no ".." either.

const std = @import("std");
const builtin = @import("builtin");

const linux = builtin.os.tag == .linux;

pub const Error = error{ OutsideRoot, NotFound, NotAFile, IsDirectory, Exists, FileTooLarge, ReadFailed, WriteFailed, OutOfMemory };

pub const Kind = enum { file, directory, link, other };

pub const Info = struct {
    kind: Kind,
    size: u64,
    dev: u64,
    ino: u64,

    pub fn same(a: Info, b: Info) bool {
        return a.dev == b.dev and a.ino == b.ino;
    }

    fn kindOf(mode: u32) Kind {
        return switch (mode & 0o170000) {
            0o100000 => .file,
            0o040000 => .directory,
            0o120000 => .link,
            else => .other,
        };
    }
};

/// What `name` in the open directory `dir` is, a link not followed; with an empty name what
/// the descriptor itself is.
pub fn info(dir: c_int, name: [:0]const u8) ?Info {
    if (linux) {
        var x: std.os.linux.Statx = undefined;
        const flags: u32 = std.c.AT.SYMLINK_NOFOLLOW | std.c.AT.EMPTY_PATH;
        if (std.c.statx(dir, name, flags, .{ .TYPE = true, .SIZE = true, .INO = true }, &x) != 0) return null;
        return .{ .kind = Info.kindOf(x.mode), .size = x.size, .dev = @as(u64, x.dev_major) << 32 | x.dev_minor, .ino = x.ino };
    }
    var s: std.c.Stat = undefined;
    const failed = if (name.len == 0) std.c.fstat(dir, &s) else std.c.fstatat(dir, name, &s, std.c.AT.SYMLINK_NOFOLLOW);
    if (failed != 0) return null;
    return .{ .kind = Info.kindOf(s.mode), .size = @intCast(s.size), .dev = @as(u32, @bitCast(s.dev)), .ino = s.ino };
}

pub fn close(fd: c_int) void {
    _ = std.c.close(fd);
}

/// The last name of a path, and the open directory that it is in.
pub const Place = struct {
    dir: c_int,
    buf: [256]u8,
    len: usize,

    pub fn name(self: *const Place) [:0]const u8 {
        return self.buf[0..self.len :0];
    }

    pub fn deinit(self: *const Place) void {
        close(self.dir);
    }
};

pub const Root = struct {
    path: []const u8,

    /// The names of `path` below the root.
    fn below(self: Root, path: []const u8) Error![]const u8 {
        if (!std.mem.startsWith(u8, path, self.path)) return error.OutsideRoot;
        const rest = path[self.path.len..];
        if (rest.len > 0 and rest[0] != '/' and !std.mem.eql(u8, self.path, "/")) return error.OutsideRoot;
        return std.mem.trim(u8, rest, "/");
    }

    /// Opens a directory; `make` makes what is missing of it.
    fn walk(self: Root, names: []const u8, make: bool) Error!c_int {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (self.path.len >= buf.len) return error.NotFound;
        @memcpy(buf[0..self.path.len], self.path);
        buf[self.path.len] = 0;
        var fd = std.c.open(buf[0..self.path.len :0], directory);
        if (fd < 0) return error.NotFound;
        errdefer close(fd);
        var it = std.mem.tokenizeScalar(u8, names, '/');
        while (it.next()) |n| {
            var part: [256]u8 = undefined;
            const z = try toName(&part, n);
            if (make) _ = std.c.mkdirat(fd, z, 0o755);
            const next = std.c.openat(fd, z, directory);
            if (next < 0) return error.NotFound;
            close(fd);
            fd = next;
        }
        return fd;
    }

    const directory: std.c.O = .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };

    fn toName(buf: *[256]u8, n: []const u8) Error![:0]const u8 {
        if (n.len == 0 or n.len >= buf.len or std.mem.eql(u8, n, ".") or std.mem.eql(u8, n, "..")) return error.NotFound;
        @memcpy(buf[0..n.len], n);
        buf[n.len] = 0;
        return buf[0..n.len :0];
    }

    pub fn openDirectory(self: Root, path: []const u8) Error!c_int {
        return self.walk(try self.below(path), false);
    }

    /// Makes a directory and those above it.
    pub fn makeDirectories(self: Root, path: []const u8) Error!void {
        close(try self.walk(try self.below(path), true));
    }

    /// Where `path` is. The root itself is nowhere.
    pub fn place(self: Root, path: []const u8) Error!Place {
        const names = try self.below(path);
        var p: Place = undefined;
        p.len = (try toName(&p.buf, std.fs.path.basename(names))).len;
        p.dir = try self.walk(std.fs.path.dirname(names) orelse "", false);
        return p;
    }

    pub fn readFile(self: Root, allocator: std.mem.Allocator, path: []const u8, max: usize) Error![]u8 {
        const p = self.place(path) catch |err| {
            // The root has no place, and is no file either.
            return if ((try self.below(path)).len == 0) error.IsDirectory else err;
        };
        defer p.deinit();
        return readAt(allocator, p.dir, p.name(), max);
    }
};

/// Opens a regular file to read. Anything else, a pipe or a device, is refused, and nobody
/// waits for it.
pub fn openToRead(dir: c_int, name: [:0]const u8) Error!c_int {
    const fd = std.c.openat(dir, name, .{ .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true });
    if (fd < 0) return error.NotFound;
    errdefer close(fd);
    try regular(fd);
    return fd;
}

/// Opens a regular file to write, and makes it where there is none. The content stays: see
/// `empty`.
pub fn openToWrite(dir: c_int, name: [:0]const u8, only_new: bool) Error!c_int {
    const fd = std.c.openat(dir, name, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = only_new,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, @as(std.c.mode_t, 0o666));
    if (fd < 0) {
        const there = info(dir, name) orelse return error.WriteFailed;
        if (only_new) return error.Exists;
        return switch (there.kind) {
            .directory => error.IsDirectory,
            .other => error.NotAFile,
            else => error.WriteFailed,
        };
    }
    errdefer close(fd);
    try regular(fd);
    return fd;
}

fn regular(fd: c_int) Error!void {
    const i = info(fd, "") orelse return error.NotFound;
    if (i.kind == .directory) return error.IsDirectory;
    if (i.kind != .file) return error.NotAFile;
}

pub fn empty(fd: c_int) Error!void {
    if (std.c.ftruncate(fd, 0) != 0) return error.WriteFailed;
}

pub fn readAt(allocator: std.mem.Allocator, dir: c_int, name: [:0]const u8, max: usize) Error![]u8 {
    const fd = try openToRead(dir, name);
    defer close(fd);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) return out.toOwnedSlice(allocator);
        const got = buf[0..@intCast(n)];
        if (out.items.len + got.len > max) return error.FileTooLarge;
        try out.appendSlice(allocator, got);
    }
}

pub fn writeAll(fd: c_int, bytes: []const u8) Error!void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return error.WriteFailed;
        rest = rest[@intCast(n)..];
    }
}

/// Copies what is left of one file to another and gives the number of bytes.
pub fn copy(from: c_int, to: c_int) Error!usize {
    var total: usize = 0;
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = std.c.read(from, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) return total;
        try writeAll(to, buf[0..@intCast(n)]);
        total += @intCast(n);
    }
}

/// The names in a directory.
pub const Names = struct {
    stream: *std.c.DIR,
    /// The directory itself.
    fd: c_int,

    // On an Intel Mac the plain symbol gives a stream of the old, shorter entries.
    const fdopendir = @extern(*const fn (c_int) callconv(.c) ?*std.c.DIR, .{
        .name = if (builtin.os.tag.isDarwin() and builtin.cpu.arch == .x86_64) "fdopendir$INODE64" else "fdopendir",
    });

    /// Takes `fd` over.
    pub fn init(fd: c_int) Error!Names {
        const stream = fdopendir(fd) orelse {
            close(fd);
            return error.NotFound;
        };
        return .{ .stream = stream, .fd = fd };
    }

    pub fn of(root: Root, path: []const u8) Error!Names {
        return init(try root.openDirectory(path));
    }

    /// Opens a directory in another one.
    pub fn at(dir: c_int, name: [:0]const u8) Error!Names {
        const fd = std.c.openat(dir, name, Root.directory);
        return if (fd < 0) error.NotFound else init(fd);
    }

    pub fn deinit(self: Names) void {
        _ = std.c.closedir(self.stream);
    }

    /// The name is good until the next call.
    pub fn next(self: Names) ?[:0]const u8 {
        while (std.c.readdir(self.stream)) |entry| {
            const n = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
            if (!std.mem.eql(u8, n, ".") and !std.mem.eql(u8, n, "..")) return n;
        }
        return null;
    }
};

/// Why a file wasn't read or written, for the model.
pub fn message(err: Error) []const u8 {
    return switch (err) {
        error.OutsideRoot => "Path is outside the sandbox",
        error.NotFound => "File not found or cannot be opened",
        error.NotAFile => "Not a file",
        error.IsDirectory => "This is a directory, not a file",
        error.Exists => "File exists",
        error.FileTooLarge => "File too large",
        error.ReadFailed => "Read error",
        error.WriteFailed => "Failed to write the file",
        error.OutOfMemory => "Out of memory",
    };
}

test "only below the root" {
    const r = Root{ .path = "/usr" };
    try std.testing.expectEqualStrings("bin/x", try r.below("/usr/bin/x"));
    try std.testing.expectEqualStrings("", try r.below("/usr"));
    try std.testing.expectError(error.OutsideRoot, r.below("/usr2/x"));
    try std.testing.expectError(error.OutsideRoot, r.below("/etc"));
    try std.testing.expectError(error.NotFound, r.openDirectory("/usr/../etc"));
    try std.testing.expectError(error.NotFound, r.openDirectory("/usr/bin/."));
    try std.testing.expectEqualStrings("etc/x", try (Root{ .path = "/" }).below("/etc/x"));
    try std.testing.expectError(error.IsDirectory, r.readFile(std.testing.allocator, "/usr", 10));
}
