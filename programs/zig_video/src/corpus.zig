//! The committed streams, and how their pictures are hashed.
const std = @import("std");
const testing = std.testing;
const zv = @import("zig_video");
const io = testing.io;

/// Relative to the package root, where build.zig runs the tests.
pub const testdata = "testdata";

pub const Corpus = struct {
    arena: std.heap.ArenaAllocator,
    names: std.ArrayList([]const u8) = .empty,
    data: std.ArrayList([]const u8) = .empty,

    /// Every stream in testdata/`sub`.
    pub fn load(sub: []const u8) !Corpus {
        var self: Corpus = .{ .arena = .init(testing.allocator) };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        var root = try std.Io.Dir.cwd().openDir(io, testdata, .{});
        defer root.close(io);
        var dir = try root.openDir(io, sub, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            const ext = std.fs.path.extension(e.name);
            const known = for ([_][]const u8{ ".ivf", ".mkv", ".webm", ".mp4", ".obu" }) |k| {
                if (std.mem.eql(u8, ext, k)) break true;
            } else false;
            if (!known) continue;
            try self.names.append(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ sub, e.name }));
            try self.data.append(a, try dir.readFileAlloc(io, e.name, a, .limited(1 << 24)));
        }
        return self;
    }

    /// The hashes in the .md5 file beside stream `i`.
    pub fn expected(self: *Corpus, i: usize) ![]const u8 {
        const a = self.arena.allocator();
        const path = try std.fmt.allocPrint(a, "{s}/{s}.md5", .{ testdata, self.names.items[i] });
        return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
    }
};

pub fn hashPlanes(h: *std.crypto.hash.Md5, pic: zv.Output, neutral_chroma: bool) void {
    const c = pic.color;
    const planes: usize = if (c.mono_chrome and !neutral_chroma) 1 else 3;
    for (0..planes) |i| {
        const absent = i > 0 and c.mono_chrome;
        const sx: u1 = if (i > 0) c.subsampling_x else 0;
        const sy: u1 = if (i > 0) c.subsampling_y else 0;
        for (0..(@as(usize, pic.height) + sy) >> sy) |y| for (0..(@as(usize, pic.width) + sx) >> sx) |x| {
            const v = if (absent) @as(u16, 1) << (c.bit_depth - 1) else pic.planes[i].row(y)[x];
            if (c.bit_depth == 8) h.update(&.{@intCast(v)}) else h.update(std.mem.asBytes(&std.mem.nativeToLittle(u16, v)));
        };
    }
}

/// The MD5 of a picture's samples.
pub fn sumOf(pic: zv.Output) [16]u8 {
    var h = std.crypto.hash.Md5.init(.{});
    hashPlanes(&h, pic, false);
    return h.finalResult();
}
