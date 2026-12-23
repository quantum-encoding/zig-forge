//! Writes a surface as an RGB PNG, compressed with the standard library's deflate.

const std = @import("std");
const zr = @import("zraster");
const flate = std.compress.flate;

/// The file's bytes, owned by the caller. The picture is what the surface shows over black.
pub fn encode(gpa: std.mem.Allocator, s: zr.Surface) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("\x89PNG\r\n\x1a\n");

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], s.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], s.height, .big);
    ihdr[8..13].* = .{ 8, 2, 0, 0, 0 };
    try chunk(w, "IHDR", &ihdr);

    var idat: std.Io.Writer.Allocating = .init(gpa);
    defer idat.deinit();
    try idat.ensureUnusedCapacity(64);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var z: flate.Compress = try .init(&idat.writer, window, .zlib, .level_4);
    const n = @as(usize, s.width) * 3;
    const rows = try gpa.alloc(u8, n * 2 + n + 1);
    defer gpa.free(rows);
    @memset(rows, 0);
    var prev = rows[0..n];
    var cur = rows[n .. 2 * n];
    const line = rows[2 * n ..];
    for (0..s.height) |y| {
        for (s.row(@intCast(y)), 0..) |p, x| {
            cur[x * 3 ..][0..3].* = .{ zr.color.red(p), zr.color.green(p), zr.color.blue(p) };
        }
        // Filter 4 (Paeth) predicts each byte from its left, upper and upper left neighbours.
        line[0] = 4;
        for (cur, line[1..], 0..) |v, *d, i| {
            const a: i32 = if (i >= 3) cur[i - 3] else 0;
            const b: i32 = prev[i];
            const c: i32 = if (i >= 3) prev[i - 3] else 0;
            const pa = @abs(b - c);
            const pb = @abs(a - c);
            const pc = @abs(a + b - 2 * c);
            const pred = if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
            d.* = v -% @as(u8, @intCast(pred));
        }
        try z.writer.writeAll(line);
        std.mem.swap([]u8, &prev, &cur);
    }
    try z.finish();
    try chunk(w, "IDAT", idat.written());
    try chunk(w, "IEND", "");
    return out.toOwnedSlice();
}

fn chunk(w: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    try w.writeInt(u32, @intCast(data.len), .big);
    try w.writeAll(kind);
    try w.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try w.writeInt(u32, crc.final(), .big);
}

pub fn write(gpa: std.mem.Allocator, path: []const u8, s: zr.Surface) !void {
    const bytes = try encode(gpa, s);
    defer gpa.free(bytes);
    const z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(z);
    const f = std.c.fopen(z, "wb") orelse return error.OpenFailed;
    const n = std.c.fwrite(bytes.ptr, 1, bytes.len, f);
    if (std.c.fclose(f) != 0 or n != bytes.len) return error.WriteFailed;
}

/// ImageIO, the system's own PNG reader, as the check that is not this file.
const imageio = struct {
    const cg = @import("macos/cg.zig");
    extern "c" fn CGDataProviderCreateWithData(info: ?*anyopaque, data: [*]const u8, len: usize, release: ?*anyopaque) ?*anyopaque;
    extern "c" fn CGImageCreateWithPNGDataProvider(src: *anyopaque, decode: ?*anyopaque, interpolate: bool, intent: i32) ?*anyopaque;
    extern "c" fn CGImageGetWidth(*anyopaque) usize;
    extern "c" fn CGImageGetHeight(*anyopaque) usize;
    extern "c" fn CGImageGetDataProvider(*anyopaque) ?*anyopaque;
    extern "c" fn CGDataProviderCopyData(*anyopaque) ?*anyopaque;
    extern "c" fn CGImageGetBytesPerRow(*anyopaque) usize;
    extern "c" fn CGImageGetBitsPerPixel(*anyopaque) usize;
    extern "c" fn CFDataGetBytePtr(*anyopaque) [*]const u8;
};

test "CoreGraphics reads back the pixels" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    var s = try zr.Surface.init(t.allocator, 61, 37);
    defer s.deinit(t.allocator);
    var prng = std.Random.DefaultPrng.init(1);
    for (s.pixels, 0..) |*p, i| p.* = 0xff00_0000 | if (i % 3 == 0) prng.random().int(u24) else @as(u32, @intCast(i * 7));
    const bytes = try encode(t.allocator, s);
    defer t.allocator.free(bytes);
    const src = imageio.CGDataProviderCreateWithData(null, bytes.ptr, bytes.len, null).?;
    defer imageio.cg.CFRelease(src);
    const img = imageio.CGImageCreateWithPNGDataProvider(src, null, false, 0) orelse return error.Unreadable;
    defer imageio.cg.CFRelease(img);
    try t.expectEqual(@as(usize, 61), imageio.CGImageGetWidth(img));
    try t.expectEqual(@as(usize, 37), imageio.CGImageGetHeight(img));
    const data = imageio.CGDataProviderCopyData(imageio.CGImageGetDataProvider(img).?).?;
    defer imageio.cg.CFRelease(data);
    const px = imageio.CFDataGetBytePtr(data);
    const stride = imageio.CGImageGetBytesPerRow(img);
    const step = imageio.CGImageGetBitsPerPixel(img) / 8;
    for (0..37) |y| for (0..61) |x| {
        const p = s.get(@intCast(x), @intCast(y));
        const q = px[y * stride + x * step ..];
        try t.expectEqual([3]u8{ zr.color.red(p), zr.color.green(p), zr.color.blue(p) }, q[0..3].*);
    };
}
