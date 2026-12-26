//! Makes files from an archive, below one directory and nowhere else.
//!
//! Every directory on the way is opened relative to the one before it and without following
//! a link, and everything is made relative to such a handle. So it does not matter what is in
//! the directory already, or what someone puts there meanwhile. Symbolic links of the archive
//! are made at the very end. Files are only ever created, never opened to be written over.
//!
//! For systems with POSIX's files. Works on `std.Io`, unlike the rest of the library.

const std = @import("std");
const names = @import("names.zig");
const tar = @import("tar.zig");
const cpio = @import("cpio.zig");
const zip = @import("zip.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

pub const Options = struct {
    /// What to do where there is something already, or where an archive has a name twice.
    /// Directories are always shared, and never replaced by anything else.
    existing: enum { refuse, replace } = .refuse,
    /// Devices, pipes, sockets and what has no type of its own. None of them is ever made.
    special: enum { refuse, skip } = .refuse,
    /// Which symbolic links to make: those that do not lead out of the directory, or any.
    /// Extracting follows none of them, but who uses the files later will.
    links: enum { inside, any } = .inside,
    times: bool = true,
    max_entries: u32 = 1 << 20,
    /// Directories that one name may lead through. Each is opened anew for an entry that is not
    /// in the same one as that before it.
    max_depth: u16 = 256,
    /// Of one file, with its holes.
    max_file: u64 = 1 << 40,
    /// Of all files, without holes, but with a block for what stands behind each of them.
    max_total: u64 = 64 << 30,
    /// Names that have to be remembered to the end, of directories and links, with 64 bytes for
    /// each of them.
    max_names: usize = 256 << 20,
    /// How many times larger than the compressed archive the files may be, once they are
    /// larger than `ratio_from`. For ZIP it is known; for others see `consumed`.
    max_ratio: u32 = 200,
    ratio_from: u64 = 100 << 20,
    /// Where the caller counts the compressed bytes it has read.
    consumed: ?*const u64 = null,
};

pub const Counts = struct { files: u64 = 0, dirs: u64 = 0, links: u64 = 0, skipped: u64 = 0, bytes: u64 = 0 };

pub const Extractor = struct {
    gpa: Allocator,
    io: Io,
    root: Dir,
    options: Options,
    /// Names, up to the end.
    arena: std.heap.ArenaAllocator,
    held: usize = 0,
    counts: Counts = .{},
    entries: u64 = 0,
    /// A byte between two holes takes a whole block on the disk.
    scattered: u64 = 0,
    /// What of the compressed archive was read, for ZIP.
    taken: u64 = 0,
    /// The entry being made, to tell where an error was. For one whose name was refused it is
    /// the one before.
    path: []const u8 = "",
    path_buf: [names.path_max]u8 = undefined,

    /// The directory of the last entry, as the next is likely to be there.
    place: ?struct { path: []u8, dir: Dir } = null,
    /// The directories made here, in that order.
    made: std.ArrayList(Made) = .empty,
    made_at: std.StringHashMapUnmanaged(usize) = .empty,
    links: std.ArrayList(Link) = .empty,
    links_at: std.StringHashMapUnmanaged(usize) = .empty,
    groups: std.AutoArrayHashMapUnmanaged(GroupKey, Group) = .empty,
    buf: []u8 = &.{},

    const Made = struct { path: []const u8, mode: ?u32 = null, mtime: ?i96 = null };
    const Link = struct { path: []const u8, target: []const u8, gone: bool = false };
    const GroupKey = struct { archive: u32, major: u32, minor: u32, ino: u32 };
    /// The names of one file in cpio, of which only the last comes with the contents.
    const Group = struct { first: ?[]const u8 = null, waiting: std.ArrayList([]const u8) = .empty, mode: u32, mtime: i96 };
    const At = struct { dir: Dir, name: []const u8 };

    /// `root` has to stay open and is not closed here.
    pub fn init(gpa: Allocator, io: Io, root: Dir, options: Options) Extractor {
        return .{ .gpa = gpa, .io = io, .root = root, .options = options, .arena = .init(gpa) };
    }

    pub fn deinit(x: *Extractor) void {
        x.leave();
        x.gpa.free(x.buf);
        x.made.deinit(x.gpa);
        x.made_at.deinit(x.gpa);
        x.links.deinit(x.gpa);
        x.links_at.deinit(x.gpa);
        x.groups.deinit(x.gpa);
        x.arena.deinit();
        x.* = undefined;
    }

    // ── The three kinds of archives ─────────────────────────────────────────

    /// All entries of an archive. After the last archive `finish` is needed.
    pub fn addTar(x: *Extractor, r: *tar.Reader) !void {
        while (try r.next()) |e| {
            if (!try x.enterEntry(e.name)) continue;
            const mtime = @as(i96, e.mtime.sec) * std.time.ns_per_s + e.mtime.nsec;
            switch (e.kind) {
                .file => try x.file(e.mode, mtime, e.size, r),
                .dir => try x.directory(e.mode, mtime),
                .symlink => try x.symlink(x.path, e.link),
                .hard_link => {
                    var b: [names.path_max]u8 = undefined;
                    try x.hardLink(x.path, try names.clean(&b, e.link));
                },
                else => try x.special(),
            }
        }
    }

    pub fn addCpio(x: *Extractor, r: *cpio.Reader) !void {
        while (try r.next()) |e| {
            if (!try x.enterEntry(e.name)) continue;
            const mtime = @as(i96, e.mtime) * std.time.ns_per_s;
            switch (e.kind()) {
                .file => if (e.nlink > 1) {
                    const g = try x.groups.getOrPut(x.gpa, .{ .archive = r.archive, .major = e.dev_major, .minor = e.dev_minor, .ino = e.ino });
                    if (!g.found_existing) g.value_ptr.* = .{ .mode = e.mode, .mtime = mtime };
                    if (e.size == 0) {
                        if (g.value_ptr.first) |first| {
                            try x.hardLink(x.path, first);
                        } else try g.value_ptr.waiting.append(x.arena.allocator(), try x.keep(x.path));
                        continue;
                    }
                    try x.file(e.mode, mtime, e.size, r);
                    if (g.value_ptr.first == null) try x.completeGroup(g.value_ptr, try x.keep(x.path));
                } else try x.file(e.mode, mtime, e.size, r),
                .dir => try x.directory(e.mode, mtime),
                .symlink => {
                    var b: [names.path_max + 1]u8 = undefined;
                    var n: usize = 0;
                    while (true) {
                        const k = try r.read(b[n..]);
                        if (k == 0) break;
                        n += k;
                    }
                    try x.symlink(x.path, b[0..n]);
                },
                else => try x.special(),
            }
        }
    }

    pub fn addZip(x: *Extractor, z: *const zip.Reader) !void {
        for (z.entries) |*e| {
            if (!try x.enterEntry(e.name)) continue;
            const mtime = @as(i96, e.mtime() orelse zip.DosTime.from(e.dos).seconds()) * std.time.ns_per_s;
            const mode: ?u32 = if (e.mode()) |m| m else null;
            x.taken += e.compressed;
            // Also of a directory the headers have to agree.
            const c: *zip.Contents = try .open(x.gpa, z, e);
            defer c.close();
            switch (e.kind()) {
                .file => try x.file(mode, mtime, e.size, c),
                .dir => try x.directory(mode, mtime),
                .symlink => {
                    const target = try z.readAlloc(x.gpa, e, names.path_max);
                    defer x.gpa.free(target);
                    try x.symlink(x.path, target);
                },
                .other => try x.special(),
            }
        }
    }

    /// Make the links, and give directories their modes and times, which had to wait until
    /// nothing more is made in them.
    pub fn finish(x: *Extractor) !void {
        for (x.groups.values()) |*g| if (g.first == null and g.waiting.items.len > 0) {
            x.path = g.waiting.items[0];
            const nothing: Nothing = .{};
            try x.file(g.mode, g.mtime, 0, &nothing);
            try x.completeGroup(g, x.path);
        };
        for (x.links.items) |l| if (!l.gone) {
            x.path = l.path;
            const at = try x.parent(l.path);
            at.dir.symLink(x.io, l.target, at.name, .{}) catch |e| {
                if (e != error.PathAlreadyExists) return e;
                try x.remove(at);
                try at.dir.symLink(x.io, l.target, at.name, .{});
            };
            x.counts.links += 1;
        };
        x.links.clearRetainingCapacity();
        x.links_at.clearRetainingCapacity();
        x.leave();
        // Those within a directory were made after it.
        while (x.made.pop()) |m| {
            if (m.mode == null and m.mtime == null) continue;
            x.path = m.path;
            const k = std.mem.lastIndexOfScalar(u8, m.path, '/');
            const above = if (k) |i| try x.enter(m.path[0..i], false) else x.root;
            defer if (k != null) above.close(x.io);
            const d = try above.openDir(x.io, m.path[if (k) |i| i + 1 else 0..], .{ .follow_symlinks = false, .iterate = true });
            defer d.close(x.io);
            if (x.options.times) if (m.mtime) |t| try d.setTimestamps(x.io, ".", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = t } } });
            if (m.mode) |mode| {
                // It was made with the umask, which is known no other way.
                const has = (try d.stat(x.io)).permissions.toMode();
                const want = has & (@as(@TypeOf(has), @intCast(mode & 0o777)) | 0o7000);
                if (want != has) try d.setPermissions(x.io, .fromMode(want));
            }
        }
        x.made_at.clearRetainingCapacity();
    }

    const Nothing = struct {
        fn read(_: *const Nothing, _: []u8) error{}!usize {
            return 0;
        }
    };

    // ── One entry ───────────────────────────────────────────────────────────

    /// False for the root directory itself, which stays as it is.
    fn enterEntry(x: *Extractor, name: []const u8) !bool {
        x.entries += 1;
        if (x.entries > x.options.max_entries) return error.LimitExceeded;
        var b: [names.path_max]u8 = undefined;
        const p = try names.clean(&b, name);
        if (std.mem.count(u8, p, "/") > x.options.max_depth) return error.LimitExceeded;
        @memcpy(x.path_buf[0..p.len], p);
        x.path = x.path_buf[0..p.len];
        return p.len > 0;
    }

    fn special(x: *Extractor) !void {
        if (x.options.special == .refuse) return error.SpecialFile;
        x.counts.skipped += 1;
    }

    fn file(x: *Extractor, mode: ?u32, mtime: i96, size: u64, from: anytype) !void {
        if (size > x.options.max_file) return error.LimitExceeded;
        if (x.buf.len == 0) x.buf = try x.gpa.alloc(u8, 1 << 17);
        try x.claim(x.path);
        const at = try x.parent(x.path);
        const flags: Dir.CreateFileOptions = .{
            .exclusive = true,
            .permissions = .fromMode(@intCast((mode orelse 0o666) & 0o777)),
        };
        const f = at.dir.createFile(x.io, at.name, flags) catch |e| blk: {
            if (e != error.PathAlreadyExists) return e;
            try x.remove(at);
            break :blk try at.dir.createFile(x.io, at.name, flags);
        };
        errdefer at.dir.deleteFile(x.io, at.name) catch {};
        defer f.close(x.io);
        var pos: u64 = 0;
        var hole = false;
        while (true) {
            if (@hasDecl(@typeInfo(@TypeOf(from)).pointer.child, "skipHole")) {
                const n = from.skipHole();
                pos += n;
                hole = n > 0;
                if (hole) x.scattered += 4096;
            }
            const n = try from.read(x.buf);
            if (n == 0) break;
            x.counts.bytes += n;
            try x.bound();
            try f.writePositionalAll(x.io, x.buf[0..n], pos);
            pos += n;
        }
        if (hole) try f.setLength(x.io, pos);
        if (x.options.times) try f.setTimestamps(x.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = mtime } } });
        x.counts.files += 1;
    }

    fn bound(x: *const Extractor) error{LimitExceeded}!void {
        const n = x.counts.bytes + x.scattered;
        if (n > x.options.max_total) return error.LimitExceeded;
        if (n <= x.options.ratio_from) return;
        const from = if (x.options.consumed) |c| c.* else if (x.taken > 0) x.taken else return;
        if (n / x.options.max_ratio > from) return error.LimitExceeded;
    }

    fn directory(x: *Extractor, mode: ?u32, mtime: i96) !void {
        const at = try x.parent(x.path);
        const d = try x.step(at.dir, x.path, at.name, mode);
        d.close(x.io);
        // Only what was made here is changed.
        if (x.made_at.get(x.path)) |i| {
            x.made.items[i].mode = mode;
            x.made.items[i].mtime = mtime;
        }
        x.counts.dirs += 1;
    }

    fn symlink(x: *Extractor, path: []const u8, target: []const u8) !void {
        if (target.len == 0 or target.len > names.path_max or std.mem.indexOfScalar(u8, target, 0) != null) return error.BadLink;
        if (x.options.links == .inside and !names.linkStays(path, target)) return error.LinkLeaves;
        try x.claim(path);
        const l: Link = .{ .path = try x.keep(path), .target = try x.keep(target) };
        try x.links_at.put(x.gpa, l.path, x.links.items.len);
        try x.links.append(x.gpa, l);
    }

    /// Give the file `old`, which has to be there, the name `new`.
    fn hardLink(x: *Extractor, new: []const u8, old: []const u8) !void {
        if (std.mem.eql(u8, new, old) or old.len == 0) return error.BadLink;
        if (x.links_at.get(old)) |i| return x.symlink(new, x.links.items[i].target);
        const k = std.mem.lastIndexOfScalar(u8, old, '/');
        const dir = if (k) |i| try x.enter(old[0..i], false) else x.root;
        defer if (k != null) dir.close(x.io);
        const name = old[if (k) |i| i + 1 else 0..];
        if ((try dir.statFile(x.io, name, .{ .follow_symlinks = false })).kind != .file) return error.BadLink;
        try x.claim(new);
        const at = try x.parent(new);
        const flags: Dir.HardLinkOptions = .{ .follow_symlinks = false };
        dir.hardLink(name, at.dir, at.name, x.io, flags) catch |e| {
            if (e != error.PathAlreadyExists) return e;
            try x.remove(at);
            try dir.hardLink(name, at.dir, at.name, x.io, flags);
        };
        x.counts.links += 1;
    }

    fn completeGroup(x: *Extractor, g: *Group, first: []const u8) !void {
        g.first = first;
        for (g.waiting.items) |p| if (p.ptr != first.ptr) try x.hardLink(p, first);
        g.waiting.clearRetainingCapacity();
    }

    // ── Where things go ─────────────────────────────────────────────────────

    fn keep(x: *Extractor, s: []const u8) ![]const u8 {
        x.held += s.len + 64;
        if (x.held > x.options.max_names) return error.LimitExceeded;
        return x.arena.allocator().dupe(u8, s);
    }

    /// A link that waits for the end has the name already.
    fn claim(x: *Extractor, path: []const u8) !void {
        const i = x.links_at.get(path) orelse return;
        if (x.options.existing == .refuse) return error.AlreadyExists;
        _ = x.links_at.remove(path);
        x.links.items[i].gone = true;
    }

    fn remove(x: *Extractor, at: At) !void {
        if (x.options.existing == .refuse) return error.AlreadyExists;
        // Some systems let the superuser unlink a directory.
        if ((try at.dir.statFile(x.io, at.name, .{ .follow_symlinks = false })).kind == .directory) return error.AlreadyExists;
        try at.dir.deleteFile(x.io, at.name);
    }

    fn leave(x: *Extractor) void {
        const p = x.place orelse return;
        p.dir.close(x.io);
        x.gpa.free(p.path);
        x.place = null;
    }

    /// The directory that `path` is in, made if need be, and the name there.
    fn parent(x: *Extractor, path: []const u8) !At {
        const k = std.mem.lastIndexOfScalar(u8, path, '/') orelse return .{ .dir = x.root, .name = path };
        const name = path[k + 1 ..];
        if (x.place) |p| if (std.mem.eql(u8, p.path, path[0..k])) return .{ .dir = p.dir, .name = name };
        x.leave();
        const head = try x.gpa.dupe(u8, path[0..k]);
        errdefer x.gpa.free(head);
        const dir = try x.enter(head, true);
        x.place = .{ .path = head, .dir = dir };
        return .{ .dir = dir, .name = name };
    }

    /// Open the directory `path`, one component after the other.
    fn enter(x: *Extractor, path: []const u8, make: bool) !Dir {
        var dir = x.root;
        var at: usize = 0;
        while (true) {
            const end = std.mem.indexOfScalarPos(u8, path, at, '/') orelse path.len;
            const next = blk: {
                defer if (at > 0) dir.close(x.io);
                if (make) break :blk try x.step(dir, path[0..end], path[at..end], null);
                break :blk try open(x.io, dir, path[at..end]) orelse return error.FileNotFound;
            };
            if (end == path.len) return next;
            dir = next;
            at = end + 1;
        }
    }

    fn open(io: Io, dir: Dir, name: []const u8) !?Dir {
        return dir.openDir(io, name, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound => null,
            // A link, a file or something else.
            error.SymLinkLoop, error.NotDir => error.NotDirectory,
            else => e,
        };
    }

    /// Open the directory `name` in `dir`, which is `path` in all, and make it if need be.
    fn step(x: *Extractor, dir: Dir, path: []const u8, name: []const u8, mode: ?u32) !Dir {
        if (try open(x.io, dir, name)) |d| return d;
        try x.claim(path);
        // Until the end it has to be open to us.
        try dir.createDir(x.io, name, .fromMode(@intCast((mode orelse 0o777) & 0o777 | 0o700)));
        const d = try open(x.io, dir, name) orelse return error.FileNotFound;
        errdefer d.close(x.io);
        const p = try x.keep(path);
        try x.made_at.put(x.gpa, p, x.made.items.len);
        try x.made.append(x.gpa, .{ .path = p });
        return d;
    }
};
