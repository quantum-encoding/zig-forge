//! `zfsimg pack`: a SquashFS or ISO 9660 image of a directory of the host.

const std = @import("std");
const builtin = @import("builtin");
const fsimg = @import("zig_fs_image");
const FileDevice = @import("file_device.zig").FileDevice;
const host_stat = @import("host_stat.zig");
const sq = fsimg.squashfs;
const iso = fsimg.iso;
const show = fsimg.show;
const Stat = host_stat.Stat;

pub const Options = struct {
    type: enum { squashfs, iso } = .squashfs,
    format: sq.write.Options = .{},
    iso: iso.write.Options = .{},
    /// Paths in the directory, of what a machine starts from.
    boot: ?[]const u8 = null,
    efi: ?[]const u8 = null,
    /// See `iso.write.BootOptions`.
    info_table: bool = false,
    all_root: bool = false,
    xattrs: bool = true,
    /// For everything, in the place of the files' own.
    time: ?u32 = null,
};

/// `Fs` is fsimg.squashfs or fsimg.iso.
fn Pack(comptime Fs: type) type {
    return struct {
        const P = @This();
        const Id = Fs.write.Id;
        const Meta = Fs.write.Meta;
        const has_xattrs = @hasField(Meta, "xattrs");

        gpa: std.mem.Allocator,
        io: std.Io,
        o: Options,
        b: Fs.Builder,
        /// Of the paths in the options.
        boot: ?Id = null,
        efi: ?Id = null,
        /// Files with several names.
        links: std.AutoHashMapUnmanaged(File, Id) = .empty,
        /// The image itself, which may be in the directory.
        self: File,
        path: std.ArrayList(u8) = .empty,
        /// The length of the path that was given.
        top: usize = 0,
        /// The path of the file at fault was printed.
        told: bool = false,

        const File = struct { dev: u64, ino: u64 };

        fn deinit(p: *P) void {
            p.links.deinit(p.gpa);
            p.path.deinit(p.gpa);
            p.b.deinit();
        }

        fn meta(p: *P, a: std.mem.Allocator, path: [:0]const u8, s: *const Stat) !Meta {
            var m: Meta = .{
                .mode = @intCast(s.mode & 0o7777),
                .uid = if (p.o.all_root) 0 else s.uid,
                .gid = if (p.o.all_root) 0 else s.gid,
                .mtime = p.o.time orelse std.math.lossyCast(u32, s.mtime),
            };
            if (has_xattrs and p.o.xattrs) m.xattrs = try p.attributes(a, path);
            return m;
        }

        fn attributes(p: *P, a: std.mem.Allocator, path: [:0]const u8) ![]const sq.write.Xattr {
            var list: std.ArrayList(sq.write.Xattr) = .empty;
            const names = try host_stat.xattrNames(a, path);
            var it = std.mem.tokenizeScalar(u8, names, 0);
            while (it.next()) |name| {
                for ([_][]const u8{ "user.", "trusted.", "security." }) |prefix| {
                    if (std.mem.startsWith(u8, name, prefix)) break;
                } else {
                    try p.say("left out an attribute that SquashFS has no place for, ", name, path);
                    continue;
                }
                // It may be gone by now.
                const value = try host_stat.xattr(a, path, try a.dupeSentinel(u8, name, 0)) orelse continue;
                try list.append(a, .{ .name = name, .value = value });
            }
            return list.items;
        }

        fn say(p: *P, what: []const u8, name: []const u8, path: []const u8) !void {
            var buf: [256]u8 = undefined;
            var w = std.Io.File.stderr().writerStreaming(p.io, &buf);
            try w.interface.print("zfsimg: {s}", .{what});
            try show(&w.interface, name);
            if (name.len != 0) try w.interface.writeAll(": ");
            try show(&w.interface, path);
            try w.interface.writeByte('\n');
            try w.interface.flush();
        }

        /// Everything in the directory at `p.path`.
        fn dir(p: *P, into: Id) anyerror!void {
            const cwd = std.Io.Dir.cwd();
            var arena: std.heap.ArenaAllocator = .init(p.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var names: std.ArrayList([]const u8) = .empty;
            {
                var d = try cwd.openDir(p.io, p.path.items, .{ .iterate = true, .follow_symlinks = p.path.items.len == p.top });
                defer d.close(p.io);
                var it = d.iterate();
                while (try it.next(p.io)) |e| try names.append(a, try a.dupe(u8, e.name));
            }
            // The same directory gives the same image.
            std.mem.sort([]const u8, names.items, {}, struct {
                fn less(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.less);
            const len = p.path.items.len;
            var small: std.heap.ArenaAllocator = .init(p.gpa);
            defer small.deinit();
            for (names.items) |name| {
                defer p.path.shrinkRetainingCapacity(len);
                if (!std.mem.endsWith(u8, p.path.items, "/")) try p.path.append(p.gpa, '/');
                try p.path.appendSlice(p.gpa, name);
                _ = small.reset(.retain_capacity);
                p.one(small.allocator(), into, name) catch |e| {
                    if (!p.told) p.say("at ", "", p.path.items) catch {};
                    p.told = true;
                    return e;
                };
            }
        }

        fn one(p: *P, a: std.mem.Allocator, into: Id, name: []const u8) !void {
            const path = try a.dupeSentinel(u8, p.path.items, 0);
            const s = try host_stat.lstat(path);
            const file: File = .{ .dev = s.dev, .ino = s.ino };
            if (std.meta.eql(file, p.self)) return;
            const is_dir = s.mode & 0o170000 == 0o040000;
            if (!is_dir and s.links > 1) if (p.links.get(file)) |id| {
                p.starts(id);
                return p.b.addLink(into, name, id);
            };
            const m = try p.meta(a, path, &s);
            const cwd = std.Io.Dir.cwd();
            const id = switch (s.mode & 0o170000) {
                0o040000 => return p.dir(try p.b.addDir(into, name, m)),
                0o100000 => id: {
                    if (Fs == iso and p.b.dry) break :id try p.b.addSized(into, name, m, s.size);
                    const f = try cwd.openFile(p.io, path, .{ .allow_directory = false, .follow_symlinks = false });
                    defer f.close(p.io);
                    const buf = try a.alloc(u8, 1 << 16);
                    var r = f.reader(p.io, buf);
                    break :id try p.b.addFile(into, name, m, &r.interface);
                },
                0o120000 => id: {
                    const buf = try a.alloc(u8, 4096);
                    break :id try p.b.addSymlink(into, name, m, buf[0..try cwd.readLink(p.io, path, buf)]);
                },
                0o010000 => try p.b.addSpecial(into, name, m, .fifo, 0),
                0o140000 => try p.b.addSpecial(into, name, m, .socket, 0),
                0o060000 => try p.b.addSpecial(into, name, m, .block_device, s.rdev),
                0o020000 => try p.b.addSpecial(into, name, m, .char_device, s.rdev),
                else => return error.NotRegular,
            };
            p.starts(id);
            if (s.links > 1) try p.links.put(p.gpa, file, id);
        }

        fn starts(p: *P, id: Id) void {
            const path = std.mem.trimStart(u8, p.path.items[p.top..], "/");
            for ([_]?[]const u8{ p.o.boot, p.o.efi }, [_]*?Id{ &p.boot, &p.efi }) |want, to| {
                if (want) |x| if (std.mem.eql(u8, std.mem.trim(u8, x, "/"), path)) {
                    to.* = id;
                };
            }
        }
    };
}

/// Returns the size of the image, which is a new file.
pub fn run(gpa: std.mem.Allocator, io: std.Io, host: []const u8, image: []const u8, o: Options) !u64 {
    const cwd = std.Io.Dir.cwd();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // With a slash, so that a link to a directory is followed.
    const top = try std.fmt.allocPrint(a, "{s}/", .{std.mem.trimEnd(u8, host, "/")});
    const root = try host_stat.lstat(try a.dupeSentinel(u8, top, 0));
    if (root.mode & 0o170000 != 0o040000) return error.NotDirectory;

    const file = try cwd.createFile(io, image, .{ .read = true, .exclusive = true });
    defer file.close(io);
    // Half an image is no use.
    errdefer cwd.deleteFile(io, image) catch {};
    const self = try host_stat.lstat(try a.dupeSentinel(u8, image, 0));
    var disk: FileDevice = .{ .io = io, .file = file, .size = std.math.maxInt(i64), .writable = true };
    return if (o.type == .iso) make(iso, gpa, io, a, o, top, &root, &self, file, &disk) else make(sq, gpa, io, a, o, top, &root, &self, file, &disk);
}

fn make(comptime Fs: type, gpa: std.mem.Allocator, io: std.Io, a: std.mem.Allocator, o: Options, top: []const u8, root: *const Stat, self: *const Stat, file: std.Io.File, disk: *FileDevice) !u64 {
    var format = if (Fs == iso) o.iso else o.format;
    if (Fs == iso) {
        // Once without the contents, to know how much room the directories take.
        var dry: Pack(Fs) = .{ .gpa = gpa, .io = io, .o = o, .b = try .initDry(gpa, format), .self = .{ .dev = self.dev, .ino = self.ino }, .top = top.len };
        defer dry.deinit();
        try dry.path.appendSlice(gpa, top);
        try dry.dir(.root);
        format.reserve = try dry.b.measure();
    }
    var p: Pack(Fs) = .{ .gpa = gpa, .io = io, .o = o, .b = undefined, .self = .{ .dev = self.dev, .ino = self.ino }, .top = top.len };
    p.b = try .init(gpa, disk.device(), try p.meta(a, try a.dupeSentinel(u8, top, 0), root), format);
    defer p.deinit();
    try p.path.appendSlice(gpa, top);
    try p.dir(.root);
    if (Fs == iso) {
        if (o.boot != null) try p.b.addBoot(p.boot orelse return error.NoBootFile, .{ .info_table = o.info_table });
        if (o.efi != null) try p.b.addBoot(p.efi orelse return error.NoBootFile, .{ .platform = .efi });
    }
    const used = try p.b.finish();
    // The end of a file that was there before is written over, but not cut off.
    try file.setLength(io, std.mem.alignForward(u64, used, 4096));
    try file.sync(io);
    return used;
}
