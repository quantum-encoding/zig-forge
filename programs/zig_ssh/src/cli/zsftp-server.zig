//! zsftp-server: the server's end of SFTP on stdin and stdout, with the rights of whoever runs it.
//! An SSH server starts it as the subsystem "sftp", after it has become the user.

const std = @import("std");
const ssh = @import("zig_ssh");
const login = @import("login.zig");
const sftp = ssh.sftp;
const system = ssh.system;
const Io = std.Io;
const File = Io.File;
const Dir = Io.Dir;

const max_handles = 64;
const max_read = 255 << 10;

pub fn main(init: std.process.Init) u8 {
    var alone: Io.Threaded = .init_single_threaded;
    var s: Server = .{ .gpa = init.gpa, .io = if (login.one_thread) alone.io() else init.io, .out = undefined };
    s.out = init.gpa.create([4 + sftp.max_message]u8) catch return 1;
    defer init.gpa.destroy(s.out);
    s.run() catch |e| {
        login.say("zsftp-server: {t}", .{e});
        return 1;
    };
    return 0;
}

const Open = union(enum) {
    free,
    file: struct { file: File, append: bool },
    dir: struct { dir: Dir, it: Dir.Iterator },
};

const Server = struct {
    gpa: std.mem.Allocator,
    io: Io,
    out: *[4 + sftp.max_message]u8,
    greeted: bool = false,
    handles: [max_handles]Open = @splat(.free),
    /// Told apart from handles that were closed.
    generations: [max_handles]u32 = @splat(0),

    fn run(s: *Server) !void {
        var frames: sftp.Frames = .{};
        defer frames.deinit(s.gpa);
        const in = try s.gpa.create([64 << 10]u8);
        defer s.gpa.destroy(in);
        while (true) {
            const n = try system.read(0, in);
            if (n == 0) return;
            var bytes: []const u8 = in[0..n];
            while (try frames.next(s.gpa, &bytes)) |message| {
                if (!s.greeted) {
                    try sftp.readInit(message);
                    s.greeted = true;
                    try system.writeAll(1, try sftp.writeVersion(s.out));
                    continue;
                }
                const r = try sftp.readRequest(message);
                const reply = s.handle(r.id, r.request) catch |e| try sftp.ReplyWriter.status(s.out, r.id, code(e), description(e));
                try system.writeAll(1, reply);
            }
        }
    }

    fn code(e: anyerror) sftp.Status {
        return switch (e) {
            error.EndOfFile => .eof,
            error.FileNotFound, error.NotDir => .no_such_file,
            error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => .permission_denied,
            error.Unsupported => .op_unsupported,
            error.BadHandle, error.BadPathName => .bad_message,
            else => .failure,
        };
    }

    fn description(e: anyerror) []const u8 {
        return switch (e) {
            error.EndOfFile => "End of file",
            error.FileNotFound => "No such file or directory",
            error.NotDir => "Not a directory",
            error.IsDir => "Is a directory",
            error.AccessDenied, error.PermissionDenied => "Permission denied",
            error.ReadOnlyFileSystem => "Read-only file system",
            error.PathAlreadyExists => "File exists",
            error.DirNotEmpty => "Directory not empty",
            error.NoSpaceLeft => "No space left on device",
            error.DiskQuota => "Disk quota exceeded",
            error.Unsupported => "Operation unsupported",
            error.BadHandle => "No such handle",
            error.TooManyHandles => "Too many open files",
            else => "Failure",
        };
    }

    // ---- handles ----

    fn keep(s: *Server, id: u32, what: Open) ![]const u8 {
        for (&s.handles, 0..) |*h, i| if (h.* == .free) {
            h.* = what;
            // An iterator points at nothing of its own place.
            var name: [8]u8 = undefined;
            std.mem.writeInt(u32, name[0..4], @intCast(i), .big);
            std.mem.writeInt(u32, name[4..8], s.generations[i], .big);
            return sftp.ReplyWriter.handle(s.out, id, &name);
        };
        return error.TooManyHandles;
    }

    fn at(s: *Server, name: []const u8) error{BadHandle}!usize {
        if (name.len != 8) return error.BadHandle;
        const i = std.mem.readInt(u32, name[0..4], .big);
        if (i >= max_handles or s.handles[i] == .free or std.mem.readInt(u32, name[4..8], .big) != s.generations[i]) return error.BadHandle;
        return i;
    }

    fn fileOf(s: *Server, name: []const u8) error{BadHandle}!File {
        const i = try s.at(name);
        return if (s.handles[i] == .file) s.handles[i].file.file else error.BadHandle;
    }

    fn descriptor(s: *Server, name: []const u8) error{BadHandle}!system.fd_t {
        return switch (s.handles[try s.at(name)]) {
            .file => |f| f.file.handle,
            .dir => |d| d.dir.handle,
            .free => error.BadHandle,
        };
    }

    // ---- requests ----

    fn handle(s: *Server, id: u32, request: sftp.Request) ![]const u8 {
        const io = s.io;
        const cwd = Dir.cwd();
        switch (request) {
            .open => |o| {
                const path = try named(o.path);
                const f = o.flags;
                if (!f.read and !f.write) return error.BadPathName;
                const mode = (o.attrs.permissions orelse 0o666) & 0o7777;
                const fd = try std.posix.openat(cwd.handle, path, .{
                    .ACCMODE = if (f.read and f.write) .RDWR else if (f.write) .WRONLY else .RDONLY,
                    .CREAT = f.creat,
                    .TRUNC = f.trunc,
                    .EXCL = f.excl,
                    .APPEND = f.append,
                    .CLOEXEC = true,
                }, @intCast(mode));
                const file: File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
                errdefer file.close(io);
                return s.keep(id, .{ .file = .{ .file = file, .append = f.append } });
            },
            .opendir => |p| {
                var dir = try cwd.openDir(io, try named(p), .{ .iterate = true });
                errdefer dir.close(io);
                return s.keep(id, .{ .dir = .{ .dir = dir, .it = dir.iterate() } });
            },
            .close => |h| {
                const i = try s.at(h);
                switch (s.handles[i]) {
                    .file => |f| f.file.close(io),
                    .dir => |d| d.dir.close(io),
                    .free => {},
                }
                s.handles[i] = .free;
                s.generations[i] +%= 1;
            },
            .read => |r| {
                const file = try s.fileOf(r.handle);
                const space = sftp.ReplyWriter.dataSpace(s.out, @min(r.len, max_read));
                if (space.len == 0) return sftp.ReplyWriter.data(s.out, id, 0);
                const n = try file.readPositionalAll(io, space, try offsetOf(r.offset, space.len));
                if (n == 0) return error.EndOfFile;
                return sftp.ReplyWriter.data(s.out, id, n);
            },
            .write => |w| {
                const file = try s.fileOf(w.handle);
                if (s.handles[try s.at(w.handle)].file.append) {
                    try file.writeStreamingAll(io, w.data);
                } else try file.writePositionalAll(io, w.data, try offsetOf(w.offset, w.data.len));
            },
            .fsync => |h| try (try s.fileOf(h)).sync(io),
            .readdir => |h| return s.readdir(id, h),
            .stat, .lstat => |p| {
                var buf: [Dir.max_path_bytes:0]u8 = undefined;
                return sftp.ReplyWriter.attributes(s.out, id, attrsOf(try system.stat(cwd.handle, try sentinel(&buf, try named(p)), request == .stat)));
            },
            .fstat => |h| return sftp.ReplyWriter.attributes(s.out, id, attrsOf(try system.stat(try s.descriptor(h), "", true))),
            .setstat, .lsetstat => |x| try s.set(try named(x.path), x.attrs, request == .setstat),
            .fsetstat => |x| {
                const file = try s.fileOf(x.handle);
                const a = x.attrs;
                if (a.size) |n| try file.setLength(io, n);
                if (a.owner) |o| try file.setOwner(io, o.user, o.group);
                if (a.permissions) |m| try file.setPermissions(io, .fromMode(@intCast(m & 0o7777)));
                if (a.times) |t| try file.setTimestamps(io, .{ .access_timestamp = stamp(t.access), .modify_timestamp = stamp(t.modification) });
            },
            .remove => |p| try cwd.deleteFile(io, try named(p)),
            .rmdir => |p| try cwd.deleteDir(io, try named(p)),
            .mkdir => |x| try cwd.createDir(io, try named(x.path), .fromMode(@intCast((x.attrs.permissions orelse 0o777) & 0o7777))),
            .rename => |x| {
                const from = try named(x.from);
                const to = try named(x.to);
                // Where the system has no such call, a second name does the same for files.
                cwd.renamePreserve(from, cwd, to, io) catch |e| switch (e) {
                    error.OperationUnsupported => {
                        try cwd.hardLink(from, cwd, to, io, .{ .follow_symlinks = false });
                        try cwd.deleteFile(io, from);
                    },
                    else => return e,
                };
            },
            .posix_rename => |x| try cwd.rename(try named(x.from), cwd, try named(x.to), io),
            .hardlink => |x| try cwd.hardLink(try named(x.from), cwd, try named(x.to), io, .{ .follow_symlinks = false }),
            .symlink => |x| try cwd.symLink(io, try named(x.target), try named(x.link), .{}),
            .readlink => |p| {
                var buf: [Dir.max_path_bytes]u8 = undefined;
                const n = try cwd.readLink(io, try named(p), &buf);
                return s.oneName(id, buf[0..n]);
            },
            .realpath => |p| {
                var buf: [Dir.max_path_bytes]u8 = undefined;
                return s.oneName(id, try s.realPath(if (p.len == 0) "." else try named(p), &buf));
            },
            .limits => return sftp.ReplyWriter.limits(s.out, id, .{ .packet = sftp.max_message, .read = max_read, .write = max_read, .handles = max_handles }),
            .unknown => return error.Unsupported,
        }
        return sftp.ReplyWriter.status(s.out, id, .ok, "Success");
    }

    fn oneName(s: *Server, id: u32, name: []const u8) ![]const u8 {
        var names = try sftp.ReplyWriter.nameList(s.out, id);
        try names.add(.{ .name = name, .long = name, .attrs = .{} });
        return names.end();
    }

    /// The last part need not exist.
    fn realPath(s: *Server, path: []const u8, buf: *[Dir.max_path_bytes]u8) ![]const u8 {
        const cwd = Dir.cwd();
        const n = cwd.realPathFile(s.io, path, buf) catch |e| {
            if (e != error.FileNotFound) return e;
            const base = std.fs.path.basename(path);
            if (base.len == 0 or !sftp.isPlainName(base)) return e;
            const parent = try cwd.realPathFile(s.io, std.fs.path.dirname(path) orelse ".", buf);
            const slash = @intFromBool(buf[parent - 1] != '/');
            if (parent + slash + base.len > buf.len) return error.NameTooLong;
            if (slash != 0) buf[parent] = '/';
            @memcpy(buf[parent + slash ..][0..base.len], base);
            return buf[0 .. parent + slash + base.len];
        };
        return buf[0..n];
    }

    fn set(s: *Server, path: []const u8, a: sftp.Attrs, follow: bool) !void {
        const cwd = Dir.cwd();
        if (a.size) |n| {
            if (!follow) return error.Unsupported;
            const file = try cwd.openFile(s.io, path, .{ .mode = .write_only });
            defer file.close(s.io);
            try file.setLength(s.io, n);
        }
        if (a.owner) |o| {
            var buf: [Dir.max_path_bytes:0]u8 = undefined;
            try system.setOwner(cwd.handle, try sentinel(&buf, path), o.user, o.group, follow);
        }
        if (a.permissions) |m| try cwd.setFilePermissions(s.io, path, .fromMode(@intCast(m & 0o7777)), .{ .follow_symlinks = follow });
        if (a.times) |t| try cwd.setTimestamps(s.io, path, .{ .follow_symlinks = follow, .access_timestamp = stamp(t.access), .modify_timestamp = stamp(t.modification) });
    }

    fn readdir(s: *Server, id: u32, h: []const u8) ![]const u8 {
        const i = try s.at(h);
        if (s.handles[i] != .dir) return error.BadHandle;
        const d = &s.handles[i].dir;
        var names = try sftp.ReplyWriter.nameList(s.out, id);
        // Far from the end of the buffer with the longest names there are.
        while (names.names < 100) {
            const entry = try d.it.next(s.io) orelse break;
            var path: [Dir.max_path_bytes:0]u8 = undefined;
            const st = system.stat(d.dir.handle, try sentinel(&path, entry.name), false) catch continue;
            var long: [1024]u8 = undefined;
            try names.add(.{ .name = entry.name, .long = ssh.listing.line(&long, entry.name, attrsOf(st), st.links), .attrs = attrsOf(st) });
        }
        if (names.names == 0) return error.EndOfFile;
        return names.end();
    }
};

fn named(path: []const u8) error{ FileNotFound, BadPathName }![]const u8 {
    if (path.len == 0) return error.FileNotFound;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.BadPathName;
    return path;
}

fn sentinel(buf: *[Dir.max_path_bytes:0]u8, path: []const u8) error{NameTooLong}![:0]const u8 {
    if (path.len > buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

fn offsetOf(offset: u64, len: usize) error{BadPathName}!u64 {
    const last = std.math.add(u64, offset, len) catch return error.BadPathName;
    return if (last > std.math.maxInt(i64)) error.BadPathName else offset;
}

fn stamp(t: u32) File.SetTimestamp {
    return .{ .new = .{ .nanoseconds = @as(i96, t) * std.time.ns_per_s } };
}

fn attrsOf(s: system.FileStat) sftp.Attrs {
    return .{
        .size = s.size,
        .owner = .{ .user = s.user, .group = s.group },
        .permissions = s.mode,
        .times = .{ .access = seconds(s.accessed), .modification = seconds(s.modified) },
    };
}

fn seconds(t: i64) u32 {
    return @intCast(std.math.clamp(t, 0, std.math.maxInt(u32)));
}

test "chown by name: one's own file to oneself, and one that is not there" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "" });
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const path = buf[0..try tmp.dir.realPathFile(io, "f", &buf)];
    const before = try system.stat(tmp.dir.handle, "f", true);
    var s: Server = .{ .gpa = std.testing.allocator, .io = io, .out = undefined };
    const owner: sftp.Attrs = .{ .owner = .{ .user = before.user, .group = before.group } };
    for ([_]bool{ true, false }) |follow| {
        try s.set(path, owner, follow);
        try std.testing.expectError(error.FileNotFound, s.set("/nothing/here", owner, follow));
    }
    const after = try system.stat(tmp.dir.handle, "f", true);
    try std.testing.expectEqual(before, after);
}
