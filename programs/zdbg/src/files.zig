//! Finding and reading a program and its separate debugging information on disk.

const std = @import("std");
const zdbg = @import("zdbg");
const Image = zdbg.Image;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// For one file, and for all that a program or a core file names.
pub const file_max = 4 << 30;

pub const shown = zdbg.text.shown;

pub const Program = struct {
    image: Image,
    /// The program itself when there is no other file.
    debug: Image,
    debug_path: []const u8,
};

pub const Options = struct {
    arch: ?zdbg.image.Arch = null,
    /// The debug file, when the user names it.
    debug: ?[]const u8 = null,
    /// Where distributions put debug files.
    debug_dir: []const u8 = "/usr/lib/debug",
    /// How many bytes may still be read.
    left: ?*u64 = null,
};

/// A regular file. Others may never end, or do something when they are opened.
pub fn read(io: Io, arena: Allocator, path: []const u8, max: u64, left: ?*u64) ![]u8 {
    if ((try Io.Dir.cwd().statFile(io, path, .{})).kind != .file) return error.NotRegularFile;
    // It may be another one by now: without NONBLOCK, a pipe waits for its writer.
    const f: Io.File = .{
        .handle = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true }, 0),
        .flags = .{ .nonblocking = false },
    };
    defer f.close(io);
    const st = try f.stat(io);
    if (st.kind != .file) return error.NotRegularFile;
    if (st.size > max) return error.FileTooBig;
    if (left) |n| {
        if (st.size > n.*) return error.FileTooBig;
        n.* -= st.size;
    }
    const b = try arena.alloc(u8, @intCast(st.size));
    return b[0..try f.readPositionalAll(io, b, 0)];
}

pub fn open(io: Io, arena: Allocator, path: []const u8, o: Options) !Program {
    const im = try zdbg.parse(arena, try read(io, arena, path, file_max, o.left), o.arch);
    if (o.debug) |p| {
        const d = try zdbg.parse(arena, try read(io, arena, p, file_max, o.left), o.arch orelse im.arch);
        if (!sameBuild(im, d)) return error.DebugFileMismatch;
        return .{ .image = im, .debug = d, .debug_path = p };
    }
    if (im.section(".debug_info") == null and im.section("__debug_info") == null) {
        if (try separate(io, arena, path, im, o)) |p| return p;
    }
    return .{ .image = im, .debug = im, .debug_path = path };
}

fn sameBuild(a: Image, b: Image) bool {
    return a.build_id.len == 0 or b.build_id.len == 0 or std.mem.eql(u8, a.build_id, b.build_id);
}

fn separate(io: Io, arena: Allocator, path: []const u8, im: Image, o: Options) !?Program {
    const dir = std.fs.path.dirname(path) orelse ".";
    const base = std.fs.path.basename(path);
    if (im.format == .macho) {
        return attempt(io, arena, im, o, null, try std.fmt.allocPrint(arena, "{s}.dSYM/Contents/Resources/DWARF/{s}", .{ path, base }));
    }
    // A build ID names a file, so it has to look like one.
    if (im.build_id.len >= 2 and im.build_id.len <= 64) {
        const p = try std.fmt.allocPrint(arena, "{s}/.build-id/{x}/{x}.debug", .{ o.debug_dir, im.build_id[0..1], im.build_id[1..] });
        if (try attempt(io, arena, im, o, null, p)) |r| return r;
    }
    const l = im.debug_link orelse return null;
    for ([_][]const u8{
        try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, l.name }),
        try std.fmt.allocPrint(arena, "{s}/.debug/{s}", .{ dir, l.name }),
        try std.fmt.allocPrint(arena, "{s}{s}/{s}", .{ o.debug_dir, if (dir[0] == '/') dir else "", l.name }),
    }) |p| if (try attempt(io, arena, im, o, l.crc, p)) |r| return r;
    return null;
}

/// The file at `path` if it is there and belongs to the program.
fn attempt(io: Io, arena: Allocator, im: Image, o: Options, crc: ?u32, path: []const u8) !?Program {
    const data = read(io, arena, path, file_max, o.left) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (crc) |want| if (std.hash.Crc32.hash(data) != want) return null;
    const d = zdbg.parse(arena, data, im.arch) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (crc == null and !std.mem.eql(u8, im.build_id, d.build_id)) return null;
    return .{ .image = im, .debug = d, .debug_path = path };
}

test "only regular files are read, and not more than allowed" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.NotRegularFile, read(io, a, "/dev/zero", file_max, null));
    try std.testing.expectError(error.NotRegularFile, read(io, a, "/dev", file_max, null));
    const path = "tests/threads.c";
    const all = try read(io, a, path, file_max, null);
    try std.testing.expect(std.mem.startsWith(u8, all, "/* Threads"));
    try std.testing.expectError(error.FileTooBig, read(io, a, path, all.len - 1, null));
    var left: u64 = all.len * 2 + 1;
    for (0..2) |_| try std.testing.expectEqualStrings(all, try read(io, a, path, all.len, &left));
    try std.testing.expectEqual(1, left);
    try std.testing.expectError(error.FileTooBig, read(io, a, path, all.len, &left));
    try std.testing.expectEqual(1, left);
}

test {
    _ = @import("Modules.zig");
}
