//! The decoders against Pillow (libjpeg-turbo, libpng) and PngSuite; see
//! tools/gen_image_anchors.py. Then damaged input.

const std = @import("std");
const testing = std.testing;
const zr = @import("zraster");
const image = @import("image.zig");
const decode = @import("decode.zig");
const inflate = @import("zig_inflate");

fn readFile(a: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(8 << 20));
}

test "PNG, JPEG, GIF and WebP agree with Pillow" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const packed_ = try readFile(a, "testdata/images/expected.zz");
    const all = try inflate.decodeAlloc(a, packed_, .zlib, 16 << 20);
    var i: usize = 0;
    var files: usize = 0;
    var failed: usize = 0;
    while (i < all.len) {
        const eol = std.mem.indexOfScalarPos(u8, all, i, '\n').?;
        var it = std.mem.splitScalar(u8, all[i..eol], ' ');
        const name = it.next().?;
        const w = try std.fmt.parseInt(u32, it.next().?, 10);
        const h = try std.fmt.parseInt(u32, it.next().?, 10);
        const want = all[eol + 1 ..][0 .. @as(usize, w) * h * 4];
        i = eol + 1 + want.len;
        files += 1;
        const bytes = try readFile(a, try std.fmt.allocPrint(a, "testdata/images/{s}", .{name}));
        var got = decode.decode(testing.allocator, bytes) catch |e| {
            std.debug.print("{s}: {t}\n", .{ name, e });
            failed += 1;
            continue;
        };
        defer got.deinit(testing.allocator);
        try testing.expectEqual(w, got.width());
        try testing.expectEqual(h, got.height());
        var worst: u32 = 0;
        for (got.surface.pixels, 0..) |p, k| {
            const q = want[k * 4 ..][0..4];
            // Premultiplied both ways, since colour under full transparency means nothing.
            const e = zr.color.premultiply(q[0], q[1], q[2], q[3]);
            inline for (.{ 0, 8, 16, 24 }) |s| {
                const x = (p >> s) & 255;
                const y = (e >> s) & 255;
                worst = @max(worst, @max(x, y) - @min(x, y));
            }
        }
        // The two inverse DCTs may round differently; everything else is exact to one step.
        const allowed: u32 = if (std.mem.endsWith(u8, name, ".jpg")) 4 else 1;
        if (worst > allowed) {
            failed += 1;
            std.debug.print("{s}: off by up to {d}\n", .{ name, worst });
        }
    }
    std.debug.print("pictures: {d} compared with Pillow, {d} failed\n", .{ files, failed });
    try testing.expectEqual(@as(usize, 0), failed);
    try testing.expect(files > 170);
}

test "PngSuite's damaged files are refused" {
    inline for (.{ "xc1n0g08", "xc9n2c08", "xcrn0g04", "xcsn0g01", "xd0n2c08", "xd3n2c08", "xd9n2c08", "xdtn0g01", "xhdn0g08", "xlfn0g04", "xs1n0g01", "xs2n0g01", "xs4n0g01", "xs7n0g01" }) |n| {
        const bytes = try readFile(testing.allocator, "testdata/images/pngsuite/" ++ n ++ ".png");
        defer testing.allocator.free(bytes);
        if (decode.decode(testing.allocator, bytes)) |img| {
            var x = img;
            x.deinit(testing.allocator);
            std.debug.print("{s} was accepted\n", .{n});
            return error.Accepted;
        } else |_| {}
    }
}

/// `file` with `data` for the contents of all its IDAT chunks, checksums of chunks made right.
fn withPixels(a: std.mem.Allocator, file: []const u8, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, file[0..8]);
    var at: usize = 8;
    var put = false;
    while (at + 12 <= file.len) {
        const n = std.mem.readInt(u32, file[at..][0..4], .big);
        const pixels = std.mem.eql(u8, file[at + 4 ..][0..4], "IDAT");
        const body = if (pixels) data else file[at + 8 ..][0..n];
        const kind = file[at + 4 ..][0..4];
        at += 12 + n;
        if (pixels and put) continue;
        put = put or pixels;
        var word: [4]u8 = undefined;
        std.mem.writeInt(u32, &word, @intCast(body.len), .big);
        try out.appendSlice(a, &word);
        const from = out.items.len;
        try out.appendSlice(a, kind);
        try out.appendSlice(a, body);
        std.mem.writeInt(u32, &word, std.hash.Crc32.hash(out.items[from..]), .big);
        try out.appendSlice(a, &word);
    }
    return out.items;
}

fn pixelsOf(a: std.mem.Allocator, file: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 8;
    while (at + 12 <= file.len) {
        const n = std.mem.readInt(u32, file[at..][0..4], .big);
        if (std.mem.eql(u8, file[at + 4 ..][0..4], "IDAT")) try out.appendSlice(a, file[at + 8 ..][0..n]);
        at += 12 + n;
    }
    return out.items;
}

test "a PNG whose pixels stop anywhere, or have a wrong checksum" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{ "testdata/images/pngsuite/basn6a08.png", "testdata/images/pngsuite/PngSuite.png" }) |name| {
        const file = try readFile(a, name);
        const data = try pixelsOf(a, file);
        var whole = try decode.decode(testing.allocator, file);
        defer whole.deinit(testing.allocator);
        // Rows that arrived are drawn. The decoder hands over what it has in large pieces and
        // drops the one it was in, so a small picture cut short shows nothing.
        var shown: usize = 0;
        for (0..data.len) |n| {
            var x = decode.decode(testing.allocator, try withPixels(a, file, data[0..n])) catch |e| {
                try testing.expect(e == error.BadImage and shown == 0);
                continue;
            };
            defer x.deinit(testing.allocator);
            shown += 1;
            try testing.expectEqual(whole.surface.get(0, 0), x.surface.get(0, 0));
        }
        if (data.len > 2000) try testing.expect(shown > data.len / 2);
        // As in other browsers, every row is there although the sum at the end is wrong.
        const wrong = try a.dupe(u8, data);
        wrong[wrong.len - 1] ^= 1;
        var y = try decode.decode(testing.allocator, try withPixels(a, file, wrong));
        defer y.deinit(testing.allocator);
        try testing.expect(zr.Surface.eql(whole.surface, y.surface));
    }
}

test "headers that promise too much allocate nothing" {
    var png: [33]u8 = undefined;
    @memcpy(png[0..16], "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR");
    std.mem.writeInt(u32, png[16..20], 16000, .big);
    std.mem.writeInt(u32, png[20..24], 16000, .big);
    @memcpy(png[24..29], "\x08\x06\x00\x00\x00");
    std.mem.writeInt(u32, png[29..33], std.hash.Crc32.hash(png[12..29]), .big);
    try testing.expectError(error.TooLarge, decode.decode(testing.failing_allocator, &png));
    const jpg = "\xff\xd8\xff\xc0\x00\x0b\x08\xff\xff\xff\xff\x01\x01\x11\x00";
    try testing.expectError(error.TooLarge, decode.decode(testing.failing_allocator, jpg));
}

test "damaged pictures never crash the decoders" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(0x1337);
    const r = prng.random();
    inline for (.{ "base420.jpg", "prog420.jpg", "restart.jpg", "cmyk.jpg", "plain.gif", "interlaced.gif", "pngsuite/basi6a08.png", "pngsuite/basn3p04.png", "pngsuite/tbbn2c16.png", "lossless-200.webp", "lossless-16.webp", "lossless-fast.webp", "lossy-segments.webp", "lossy-sharp.webp", "lossy-alpha-best.webp", "lossy-alpha.webp", "moving.webp" }) |n| {
        const good = try readFile(a, "testdata/images/" ++ n);
        const bad = try a.dupe(u8, good);
        // WebP decodes quickly enough here for more.
        for (0..if (std.mem.endsWith(u8, n, ".webp")) 2500 else 400) |round| {
            @memcpy(bad, good);
            for (0..r.uintLessThan(usize, 8) + 1) |_| bad[r.uintLessThan(usize, bad.len)] = r.int(u8);
            const len = if (round % 3 == 0) r.uintLessThan(usize, bad.len) else bad.len;
            if (std.mem.endsWith(u8, n, ".png")) fixChecksums(bad[0..len]);
            if (decode.decode(testing.allocator, bad[0..len])) |img| {
                var x = img;
                x.deinit(testing.allocator);
            } else |_| {}
        }
    }
}

/// Make the damage reach past the checksum test.
fn fixChecksums(d: []u8) void {
    var at: usize = 8;
    while (at + 12 <= d.len) {
        const n = std.mem.readInt(u32, d[at..][0..4], .big);
        if (n > d.len - at - 12) return;
        std.mem.writeInt(u32, d[at + 8 + n ..][0..4], std.hash.Crc32.hash(d[at + 4 ..][0 .. 4 + n]), .big);
        at += 12 + n;
    }
}
