//! A torrent's files below one directory. Every path is opened one name at a time and no
//! symbolic link is followed, so nothing outside the directory is read or written.

const std = @import("std");
const bt = @import("zig_bittorrent");
const Io = std.Io;
const Dir = Io.Dir;
const Metainfo = bt.Metainfo;

pub const Error = error{
    /// Missing, or not a regular file, or in the way.
    WrongFile,
    FileMissing,
    /// Shorter than the torrent says.
    FileTooShort,
    NoSpaceLeft,
    NotPermitted,
    IoFailed,
};

fn mapped(e: anyerror) Error {
    return switch (e) {
        error.FileNotFound => error.FileMissing,
        error.NotDir, error.IsDir, error.SymLinkLoop, error.PathAlreadyExists => error.WrongFile,
        error.NoSpaceLeft, error.DiskQuota, error.FileTooBig => error.NoSpaceLeft,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.NotPermitted,
        else => error.IoFailed,
    };
}

pub const Store = struct {
    io: Io,
    dir: Dir,
    m: *const Metainfo,
    /// What `Metainfo.top` is called on the disk, for a download that is not complete.
    top: []const u8,
    writable: bool,
    slots: [slot_count]Slot = @splat(.{}),
    clock: u64 = 0,

    const slot_count = 32;
    const Slot = struct { file: ?Io.File = null, index: u32 = 0, used: u64 = 0 };

    pub fn init(io: Io, dir: Dir, m: *const Metainfo, top: []const u8, writable: bool) Store {
        return .{ .io = io, .dir = dir, .m = m, .top = top, .writable = writable };
    }

    pub fn deinit(s: *Store) void {
        for (&s.slots) |*slot| if (slot.file) |f| f.close(s.io);
        s.* = undefined;
    }

    /// The directory of a file, to be closed by the caller, and the file's name in it.
    fn parent(s: *Store, joined: []const u8, make: bool) Error!struct { Dir, []const u8 } {
        const slash = std.mem.indexOfScalar(u8, joined, '/') orelse return .{ s.dir.openDir(s.io, ".", .{}) catch |e| return mapped(e), s.top };
        const rest = joined[slash + 1 ..];
        var at = try s.enter(s.dir, s.top, make);
        var it = std.mem.splitScalar(u8, rest, '/');
        var name = it.next().?;
        while (it.next()) |following| {
            const above = at;
            defer above.close(s.io);
            at = try s.enter(above, name, make);
            name = following;
        }
        return .{ at, name };
    }

    fn enter(s: *Store, at: Dir, name: []const u8, make: bool) Error!Dir {
        const options: Dir.OpenOptions = .{ .follow_symlinks = false };
        return at.openDir(s.io, name, options) catch |e| {
            if (e != error.FileNotFound or !make) return mapped(e);
            at.createDir(s.io, name, .fromMode(0o755)) catch |e2| if (e2 != error.PathAlreadyExists) return mapped(e2);
            return at.openDir(s.io, name, options) catch |e2| return mapped(e2);
        };
    }

    fn open(s: *Store, index: u32) Error!Io.File {
        s.clock += 1;
        var oldest: usize = 0;
        for (&s.slots, 0..) |*slot, i| {
            if (slot.file != null and slot.index == index) {
                slot.used = s.clock;
                return slot.file.?;
            }
            if (slot.used < s.slots[oldest].used) oldest = i;
        }
        const f = &s.m.files[index];
        const dir, const name = try s.parent(f.path, false);
        defer dir.close(s.io);
        // Looked at first: opening a FIFO would wait for its other end.
        const before = dir.statFile(s.io, name, .{ .follow_symlinks = false }) catch |e| return mapped(e);
        if (before.kind != .file) return error.WrongFile;
        const file = dir.openFile(s.io, name, .{
            .mode = if (s.writable) .read_write else .read_only,
            .follow_symlinks = false,
        }) catch |e| return mapped(e);
        const slot = &s.slots[oldest];
        if (slot.file) |old| old.close(s.io);
        slot.* = .{ .file = file, .index = index, .used = s.clock };
        return file;
    }

    /// Create what is missing, with its whole length, and give everything its length. Tells
    /// whether some file was there before.
    pub fn prepare(s: *Store) Error!bool {
        var found = false;
        for (s.m.files) |*f| {
            if (f.padding) continue;
            const dir, const name = try s.parent(f.path, true);
            defer dir.close(s.io);
            const file = dir.createFile(s.io, name, .{
                .read = true,
                .exclusive = true,
                .permissions = .fromMode(if (f.executable) 0o755 else 0o644),
            }) catch |e| switch (e) {
                error.PathAlreadyExists => blk: {
                    found = true;
                    const st = dir.statFile(s.io, name, .{ .follow_symlinks = false }) catch |e2| return mapped(e2);
                    if (st.kind != .file) return error.WrongFile;
                    if (st.size == f.length) continue;
                    break :blk dir.openFile(s.io, name, .{ .mode = .read_write, .follow_symlinks = false }) catch |e2| return mapped(e2);
                },
                else => return mapped(e),
            };
            defer file.close(s.io);
            file.setLength(s.io, f.length) catch |e| return mapped(e);
        }
        return found;
    }

    /// Fill `out` from `begin` on in `piece`; padding is zeros.
    pub fn read(s: *Store, piece: u32, begin: u32, out: []u8) Error!void {
        const base = s.m.pieceStart(piece) + begin;
        @memset(out, 0);
        var it = s.m.extents(piece, begin, @intCast(out.len));
        while (it.next()) |x| {
            const f = &s.m.files[x.file];
            if (f.padding) continue;
            const at: usize = @intCast(f.offset + x.offset - base);
            const file = try s.open(x.file);
            const n = file.readPositionalAll(s.io, out[at..][0..x.length], x.offset) catch |e| return mapped(e);
            if (n != x.length) return error.FileTooShort;
        }
    }

    /// Store a piece that has been checked.
    pub fn write(s: *Store, piece: u32, data: []const u8) Error!void {
        const base = s.m.pieceStart(piece);
        var it = s.m.extents(piece, 0, @intCast(data.len));
        while (it.next()) |x| {
            const f = &s.m.files[x.file];
            if (f.padding) continue;
            const at: usize = @intCast(f.offset + x.offset - base);
            const file = try s.open(x.file);
            file.writePositionalAll(s.io, data[at..][0..x.length], x.offset) catch |e| return mapped(e);
        }
    }

    /// Everything on the disk, not only in the system's memory.
    pub fn sync(s: *Store) Error!void {
        for (s.m.files, 0..) |*f, i| {
            if (f.padding) continue;
            const file = try s.open(@intCast(i));
            file.sync(s.io) catch |e| return mapped(e);
        }
    }

    /// Whether what is stored for `piece` is right; missing files are not an error.
    pub fn check(s: *Store, piece: u32, buffer: []u8) Error!Metainfo.Check {
        const data = buffer[0..s.m.pieceLength(piece)];
        s.read(piece, 0, data) catch |e| switch (e) {
            error.FileMissing, error.FileTooShort, error.WrongFile => return .bad,
            else => return e,
        };
        return s.m.check(piece, data);
    }

    /// Every file has exactly its length. The pieces tell nothing of empty files and of what
    /// comes after the end.
    pub fn lengthsRight(s: *Store) Error!bool {
        for (s.m.files) |*f| {
            if (f.padding) continue;
            const dir, const name = s.parent(f.path, false) catch |e| switch (e) {
                error.FileMissing, error.WrongFile => return false,
                else => return e,
            };
            defer dir.close(s.io);
            const st = dir.statFile(s.io, name, .{ .follow_symlinks = false }) catch |e| switch (mapped(e)) {
                error.FileMissing, error.WrongFile => return false,
                else => |x| return x,
            };
            if (st.kind != .file or st.size != f.length) return false;
        }
        return true;
    }
};
