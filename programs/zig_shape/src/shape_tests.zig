//! Shaping against other people's answers, and against damaged fonts.
//!
//! The vectors and fonts are in testdata/shape (sources and licences in testdata/SOURCES.md):
//! HarfBuzz's Annotated OpenType Specification tests, one small font per lookup type and rule;
//! the parts of Unicode's text-rendering-tests that are about GSUB, GPOS, kern and cmap; and
//! what libharfbuzz makes of four Noto fonts, of tiny ones made for what the others miss, and of
//! random well-formed ones (tools/hb_random_fonts.py). tools/hb_conformance.zig runs the rest.
const std = @import("std");
const shape = @import("zig_shape");
const conformance = @import("conformance.zig");
const hostile = @import("hostile.zig");
const vectors = @import("shape_vectors");
const testing = std.testing;

const Pack = struct {
    blob: []u8,
    index: []const u8,

    fn init(index: []const u8, compressed: []const u8) !Pack {
        var in: std.Io.Reader = .fixed(compressed);
        const buffer = try testing.allocator.alloc(u8, 1 << 16);
        var xz = try std.compress.xz.Decompress.init(&in, testing.allocator, buffer);
        defer xz.deinit();
        var p: Pack = .{ .blob = try xz.reader.allocRemaining(testing.allocator, .limited(16 << 20)), .index = index };
        errdefer p.deinit();
        var lines = std.mem.tokenizeScalar(u8, index, '\n');
        while (lines.next()) |l| {
            var f = std.mem.splitScalar(u8, l, '\t');
            const data = p.font(f.next().?).?;
            _ = f.next();
            _ = f.next();
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
            try testing.expectEqualStrings(f.next().?, &std.fmt.bytesToHex(digest, .lower));
        }
        return p;
    }

    fn deinit(p: *Pack) void {
        testing.allocator.free(p.blob);
    }

    fn font(p: *const Pack, name: []const u8) ?[]const u8 {
        var lines = std.mem.tokenizeScalar(u8, p.index, '\n');
        while (lines.next()) |l| {
            var f = std.mem.splitScalar(u8, l, '\t');
            if (!std.mem.eql(u8, f.next().?, name)) continue;
            const off = std.fmt.parseInt(usize, f.next().?, 10) catch return null;
            const len = std.fmt.parseInt(usize, f.next().?, 10) catch return null;
            return p.blob[off..][0..len];
        }
        return null;
    }
};

fn runPack(index: []const u8, fonts: []const u8, text: []const u8, expected: usize) !void {
    var pack = try Pack.init(index, fonts);
    defer pack.deinit();
    var lines = std.mem.splitScalar(u8, text, '\n');
    var total: usize = 0;
    var failed: usize = 0;
    while (lines.next()) |l| {
        const v = conformance.Vector.parse(l) orelse continue;
        total += 1;
        const got = try conformance.run(testing.allocator, v, pack.font(v.font).?);
        defer testing.allocator.free(got);
        if (conformance.agrees(v, got)) continue;
        failed += 1;
        if (failed <= 5) std.debug.print("{s} {s}\n  want {s}\n  got  {s}\n", .{ v.where, v.text, v.expected, got });
    }
    try testing.expectEqual(expected, total);
    try testing.expectEqual(@as(usize, 0), failed);
}

test "Annotated OpenType Specification tests (HarfBuzz aots), every line" {
    try runPack(vectors.aots_index, vectors.aots_fonts, vectors.aots, 276);
}

test "Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada" {
    try runPack(vectors.text_rendering_index, vectors.text_rendering_fonts, vectors.text_rendering, 108);
}

test "libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags" {
    try runPack(vectors.noto_index, vectors.noto_fonts, vectors.noto, 753);
}

test "libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features" {
    try runPack(vectors.made_index, vectors.made_fonts, vectors.made, 592);
}

test "libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts" {
    try runPack(vectors.random_index, vectors.random_fonts, vectors.random, 416);
}

test "fuzz seeds: damaged fonts never crash, leak or run away" {
    var pack = try Pack.init(vectors.noto_index, vectors.noto_fonts);
    defer pack.deinit();
    var aots = try Pack.init(vectors.aots_index, vectors.aots_fonts);
    defer aots.deinit();
    var fonts: std.ArrayList([]const u8) = .empty;
    defer fonts.deinit(testing.allocator);
    inline for (.{ &pack, &aots }) |p| {
        var lines = std.mem.tokenizeScalar(u8, p.index, '\n');
        while (lines.next()) |l| try fonts.append(testing.allocator, p.font(l[0..std.mem.indexOfScalar(u8, l, '\t').?]).?);
    }
    for (0..1500) |seed| try hostile.case(testing.allocator, seed, if (seed % 3 == 0) fonts.items else fonts.items[0..4]);
}

test "fuzz: a font made of arbitrary bytes" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var bytes: [4096]u8 = undefined;
            const n = smith.slice(&bytes);
            var prng = std.Random.DefaultPrng.init(n);
            const script: shape.Script = if (n > 40) @fromBackingInt(bytes[40] % 170) else .deva;
            try hostile.shapeWith(testing.allocator, prng.random(), bytes[0..n], script, &.{ 0x915, 0x94D, 0x930, 0x93F });
        }
    }.one, .{ .corpus = &.{vectors.aots_seed} });
}

test "every allocation failure is reported and leaks nothing" {
    var pack = try Pack.init(vectors.noto_index, vectors.noto_fonts);
    defer pack.deinit();
    const bytes = pack.font("NotoSansDevanagari-Regular.ttf").?;
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: std.mem.Allocator, font_bytes: []const u8) !void {
            const face = try shape.Face.init(font_bytes, 0);
            const font: shape.Font = .init(&face);
            var plan: shape.Plan = try .init(gpa, &face, .{ .script = .deva, .direction = .ltr, .language = "hi" }, &.{}, &.{});
            defer plan.deinit();
            var b: shape.Buffer = .init(gpa);
            defer b.deinit();
            for ([_]u32{ 0x930, 0x94D, 0x915, 0x93F }, 0..) |cp, i| try b.add(cp, @intCast(i));
            try shape.shape(&plan, &font, &b);
        }
    }.f, .{bytes});
}

test "a lookup that keeps growing the text is stopped" {
    // A GSUB MultipleSubst that turns glyph 1 into 1, 1, called by itself through a context.
    const gsub = [_]u8{
        0, 1, 0, 0, 0, 10, 0, 30, 0, 44, // header
        0, 1, 'D', 'F', 'L', 'T', 0, 8, 0, 4, 0, 0, 0, 0, 0xFF, 0xFF, 0, 1, 0, 0, // one script, one feature
        0, 1, 'c', 'c', 'm', 'p', 0, 8, 0, 0, 0, 1, 0, 0, // the feature: lookup 0
        0, 1, 0, 4, // one lookup
        0, 5, 0, 0, 0, 1, 0, 8, // contextual, format 3
        0, 3, 0, 1, 0, 1, 0, 12, 0, 0, 0, 0, // glyph 1, then lookup 0 at it
        0, 1, 0, 1, 0, 1,
    };
    var font: std.ArrayList(u8) = .empty;
    defer font.deinit(testing.allocator);
    const cmap = [_]u8{ 0, 0, 0, 1, 0, 3, 0, 1, 0, 0, 0, 12, 0, 6, 0, 12, 0, 0, 0, 'a', 0, 1, 0, 1 };
    try font.appendSlice(testing.allocator, &.{ 0, 1, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0 });
    var off: u32 = 12 + 32;
    inline for (.{ .{ "GSUB", gsub }, .{ "cmap", cmap } }) |t| {
        try font.appendSlice(testing.allocator, t[0] ++ "\x00\x00\x00\x00");
        inline for (.{ off, @as(u32, t[1].len) }) |v| try font.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
        off += t[1].len;
    }
    try font.appendSlice(testing.allocator, &gsub);
    try font.appendSlice(testing.allocator, &cmap);
    const face = try shape.Face.init(font.items, 0);
    const f: shape.Font = .init(&face);
    var plan: shape.Plan = try .init(testing.allocator, &face, .{ .script = .latn, .direction = .ltr }, &.{}, &.{});
    defer plan.deinit();
    var b: shape.Buffer = .init(testing.allocator);
    defer b.deinit();
    try b.add('a', 0);
    // Recursion into itself: 64 levels deep, then refused.
    try testing.expectError(error.TooComplex, shape.shape(&plan, &f, &b));
}
