//! `vfs.Fs` on a real system, through std.Io.

const std = @import("std");
const builtin = @import("builtin");
const vfs = @import("zpkg").vfs;
const Io = std.Io;
const File = Io.File;
const Error = vfs.Error;
const Allocator = std.mem.Allocator;

pub const OsFs = struct {
    io: Io,
    /// What paths are relative to.
    root: Io.Dir,

    pub fn fs(self: *OsFs) vfs.Fs {
        return .{ .ctx = self, .vtable = &.{
            .mkdir = mkdir,
            .createNew = createNew,
            .openWrite = openWrite,
            .openRead = openRead,
            .read = read,
            .write = write,
            .setLen = setLen,
            .sync = sync,
            .close = close,
            .symlink = symlink,
            .readLink = readLink,
            .replaceLink = replaceLink,
            .lstat = lstat,
            .list = list,
            .unlink = unlink,
            .rmdir = rmdir,
            .syncDir = syncDir,
            .syncAll = if (builtin.os.tag == .linux) syncAll else null,
            .mkdirOwn = mkdirOwn,
            .ownAs = ownAs,
        } };
    }

    fn of(ctx: *anyopaque) *OsFs {
        return @ptrCast(@alignCast(ctx));
    }
    fn file(h: vfs.Handle) File {
        return .{ .handle = @intCast(h), .flags = .{ .nonblocking = false } };
    }
    fn orDot(path: []const u8) []const u8 {
        return if (path.len == 0) "." else path;
    }

    fn mapped(e: anyerror) Error {
        return switch (e) {
            error.FileNotFound => error.FileNotFound,
            error.PathAlreadyExists => error.PathAlreadyExists,
            error.NotDir, error.SymLinkLoop => error.NotDir,
            error.AccessDenied, error.PermissionDenied => error.NotPermitted,
            error.IsDir => error.IsDir,
            error.DirNotEmpty => error.DirNotEmpty,
            error.NoSpaceLeft, error.DiskQuota => error.NoSpaceLeft,
            error.ReadOnlyFileSystem => error.ReadOnly,
            error.OutOfMemory => error.OutOfMemory,
            else => error.IoFailed,
        };
    }

    fn mkdir(ctx: *anyopaque, path: []const u8) Error!void {
        const s = of(ctx);
        s.root.createDir(s.io, path, .fromMode(0o755)) catch |e| return mapped(e);
        // Whatever the umask took away: programs are for every user.
        const d = s.root.openDir(s.io, path, .{ .iterate = true, .follow_symlinks = false }) catch |e| return mapped(e);
        defer d.close(s.io);
        d.setPermissions(s.io, .fromMode(0o755)) catch |e| return mapped(e);
    }

    fn mkdirOwn(ctx: *anyopaque, path: []const u8) Error!void {
        const s = of(ctx);
        s.root.createDir(s.io, path, .fromMode(0o700)) catch |e| return mapped(e);
    }

    fn ownAs(ctx: *anyopaque, from: vfs.Handle, to: vfs.Handle) Error!void {
        const io = of(ctx).io;
        const st = file(from).stat(io) catch |e| return mapped(e);
        const uid, const gid = try ownerOf(@intCast(from));
        file(to).setOwner(io, uid, gid) catch |e| return mapped(e);
        file(to).setPermissions(io, .fromMode(st.permissions.toMode() & 0o777)) catch |e| return mapped(e);
    }

    /// std's `File.Stat` leaves the owner out.
    fn ownerOf(fd: std.posix.fd_t) Error!struct { u32, u32 } {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var st: linux.Statx = undefined;
            if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .UID = true, .GID = true }, &st)) != .SUCCESS) return error.IoFailed;
            return .{ st.uid, st.gid };
        }
        var st: std.c.Stat = undefined;
        if (std.c.fstat(fd, &st) != 0) return error.IoFailed;
        return .{ st.uid, st.gid };
    }

    fn createNew(ctx: *anyopaque, path: []const u8, mode: u16) Error!vfs.Handle {
        const s = of(ctx);
        const f = s.root.createFile(s.io, path, .{ .read = true, .exclusive = true, .permissions = .fromMode(mode) }) catch |e| return mapped(e);
        // Whatever the umask took away.
        f.setPermissions(s.io, .fromMode(mode)) catch |e| {
            f.close(s.io);
            return mapped(e);
        };
        return @intCast(f.handle);
    }

    fn open(s: *OsFs, path: []const u8, mode: Io.Dir.OpenFileOptions.Mode) Error!vfs.Handle {
        // Looked at first: opening a FIFO would wait.
        const st = try lstat(s, path) orelse return error.FileNotFound;
        if (st.kind != .file) return error.FileNotFound;
        const f = s.root.openFile(s.io, path, .{ .mode = mode, .follow_symlinks = false }) catch |e| return mapped(e);
        return @intCast(f.handle);
    }
    fn openWrite(ctx: *anyopaque, path: []const u8) Error!vfs.Handle {
        return open(of(ctx), path, .read_write);
    }
    fn openRead(ctx: *anyopaque, path: []const u8) Error!vfs.Handle {
        return open(of(ctx), path, .read_only);
    }
    fn read(ctx: *anyopaque, h: vfs.Handle, offset: u64, buf: []u8) Error!usize {
        return file(h).readPositional(of(ctx).io, &.{buf}, offset) catch |e| mapped(e);
    }
    fn write(ctx: *anyopaque, h: vfs.Handle, offset: u64, bytes: []const u8) Error!void {
        file(h).writePositionalAll(of(ctx).io, bytes, offset) catch |e| return mapped(e);
    }
    fn setLen(ctx: *anyopaque, h: vfs.Handle, len: u64) Error!void {
        file(h).setLength(of(ctx).io, len) catch |e| return mapped(e);
    }
    fn sync(ctx: *anyopaque, h: vfs.Handle) Error!void {
        file(h).sync(of(ctx).io) catch |e| return mapped(e);
    }
    fn close(ctx: *anyopaque, h: vfs.Handle) void {
        file(h).close(of(ctx).io);
    }
    fn symlink(ctx: *anyopaque, target: []const u8, path: []const u8) Error!void {
        const s = of(ctx);
        s.root.symLink(s.io, target, path, .{}) catch |e| return mapped(e);
    }
    fn readLink(ctx: *anyopaque, a: Allocator, path: []const u8) Error![]const u8 {
        const s = of(ctx);
        var buf: [4096]u8 = undefined;
        const n = s.root.readLink(s.io, path, &buf) catch |e| return mapped(e);
        return a.dupe(u8, buf[0..n]);
    }
    fn replaceLink(ctx: *anyopaque, target: []const u8, path: []const u8) Error!void {
        const s = of(ctx);
        var buf: [512]u8 = undefined;
        const tmp = std.fmt.bufPrint(&buf, "{s}.new", .{path}) catch return error.IoFailed;
        unlink(ctx, tmp) catch |e| if (e != error.FileNotFound) return e;
        try symlink(ctx, target, tmp);
        s.root.rename(tmp, s.root, path, s.io) catch |e| return mapped(e);
    }
    fn lstat(ctx: *anyopaque, path: []const u8) Error!?vfs.Stat {
        const s = of(ctx);
        const st = s.root.statFile(s.io, orDot(path), .{ .follow_symlinks = false }) catch |e| return switch (e) {
            error.FileNotFound, error.NotDir => null,
            else => mapped(e),
        };
        return .{ .kind = kindOf(st.kind), .size = st.size, .mode = @intCast(st.permissions.toMode() & 0o7777) };
    }
    fn kindOf(k: File.Kind) vfs.Kind {
        return switch (k) {
            .file => .file,
            .directory => .dir,
            .sym_link => .link,
            else => .other,
        };
    }
    fn list(ctx: *anyopaque, a: Allocator, path: []const u8) Error![]vfs.Entry {
        const s = of(ctx);
        var d = s.root.openDir(s.io, orDot(path), .{ .iterate = true }) catch |e| return mapped(e);
        defer d.close(s.io);
        var out: std.ArrayList(vfs.Entry) = .empty;
        var it = d.iterate();
        while (it.next(s.io) catch |e| return mapped(e)) |entry| {
            const name = try a.dupe(u8, entry.name);
            var kind = kindOf(entry.kind);
            if (entry.kind == .unknown) {
                const st = d.statFile(s.io, name, .{ .follow_symlinks = false }) catch |e| return mapped(e);
                kind = kindOf(st.kind);
            }
            try out.append(a, .{ .name = name, .kind = kind });
        }
        return out.items;
    }
    fn unlink(ctx: *anyopaque, path: []const u8) Error!void {
        const s = of(ctx);
        s.root.deleteFile(s.io, path) catch |e| return mapped(e);
    }
    fn rmdir(ctx: *anyopaque, path: []const u8) Error!void {
        const s = of(ctx);
        s.root.deleteDir(s.io, path) catch |e| return mapped(e);
    }
    fn syncDir(ctx: *anyopaque, path: []const u8) Error!void {
        const s = of(ctx);
        const d = s.root.openFile(s.io, orDot(path), .{ .allow_directory = true }) catch |e| return mapped(e);
        defer d.close(s.io);
        d.sync(s.io) catch |e| return mapped(e);
    }

    fn syncAll(ctx: *anyopaque, folders: []const []const u8) Error!void {
        const s = of(ctx);
        const d = s.root.openFile(s.io, orDot(folders[0]), .{ .allow_directory = true }) catch |e| return mapped(e);
        defer d.close(s.io);
        return switch (std.os.linux.errno(std.os.linux.syncfs(d.handle))) {
            .SUCCESS => {},
            .NOSPC, .DQUOT => error.NoSpaceLeft,
            .ROFS => error.ReadOnly,
            .NOSYS => for (folders) |f| try syncDir(ctx, f),
            else => error.IoFailed,
        };
    }
};
