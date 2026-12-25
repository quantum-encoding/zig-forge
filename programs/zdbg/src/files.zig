//! Finding and reading a program and its separate debugging information on disk.

const std = @import("std");
const zdbg = @import("zdbg");
const Image = zdbg.Image;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const file_max = 4 << 30;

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
};

pub fn read(io: Io, arena: Allocator, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(file_max));
}

pub fn open(io: Io, arena: Allocator, path: []const u8, o: Options) !Program {
    const im = try zdbg.parse(arena, try read(io, arena, path), o.arch);
    if (o.debug) |p| {
        const d = try zdbg.parse(arena, try read(io, arena, p), o.arch orelse im.arch);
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
        return attempt(io, arena, im, null, try std.fmt.allocPrint(arena, "{s}.dSYM/Contents/Resources/DWARF/{s}", .{ path, base }));
    }
    // A build ID names a file, so it has to look like one.
    if (im.build_id.len >= 2 and im.build_id.len <= 64) {
        const p = try std.fmt.allocPrint(arena, "{s}/.build-id/{x}/{x}.debug", .{ o.debug_dir, im.build_id[0..1], im.build_id[1..] });
        if (try attempt(io, arena, im, null, p)) |r| return r;
    }
    const l = im.debug_link orelse return null;
    for ([_][]const u8{
        try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, l.name }),
        try std.fmt.allocPrint(arena, "{s}/.debug/{s}", .{ dir, l.name }),
        try std.fmt.allocPrint(arena, "{s}{s}/{s}", .{ o.debug_dir, if (dir[0] == '/') dir else "", l.name }),
    }) |p| if (try attempt(io, arena, im, l.crc, p)) |r| return r;
    return null;
}

/// The file at `path` if it is there and belongs to the program.
fn attempt(io: Io, arena: Allocator, im: Image, crc: ?u32, path: []const u8) !?Program {
    const data = read(io, arena, path) catch |e| switch (e) {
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

/// Text from a file for a terminal: control characters are shown, not obeyed.
pub const Shown = struct {
    s: []const u8,

    pub fn format(t: Shown, w: *Io.Writer) Io.Writer.Error!void {
        var i: usize = 0;
        while (i < t.s.len) {
            const n = std.unicode.utf8ByteSequenceLength(t.s[i]) catch 0;
            const whole = n != 0 and i + n <= t.s.len;
            const c: ?u21 = if (whole) std.unicode.utf8Decode(t.s[i..][0..n]) catch null else null;
            // C0, DEL, C1, and the characters that reorder a line.
            const plain = if (c) |x| switch (x) {
                0...0x1f, 0x7f...0x9f, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069 => false,
                else => true,
            } else false;
            if (plain) {
                try w.writeAll(t.s[i..][0..n]);
                i += n;
            } else {
                try w.print("\\x{x:0>2}", .{t.s[i]});
                i += 1;
            }
        }
    }
};

pub fn shown(s: []const u8) Shown {
    return .{ .s = s };
}

test "a name cannot command the terminal" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a\\x1b[2Jé\\xff\\xc2\\x9b", try std.fmt.bufPrint(&b, "{f}", .{shown("a\x1b[2Jé\xff\xc2\x9b")}));
}
