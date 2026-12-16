//! The zfont suite: the bundled-font rule, CoreText anchors for the parser, property and fuzz
//! tests, and golden text frames at scales 1 and 2.

const std = @import("std");
const zfont = @import("zfont");
const bundled = @import("bundled");
const static_check = @import("static_check");
const zr = @import("zraster");
const harness = @import("zraster_testing");
const goldens = @import("goldens");
const build_options = @import("build_options");

const testing = std.testing;
const Font = zfont.Font;
const Outline = zfont.Outline;

// ---- the bundled-font rule --------------------------------------------------------------

fn dir(version: u32, tags: []const *const [4]u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    const a = testing.allocator;
    var b4: [4]u8 = undefined;
    std.mem.writeInt(u32, &b4, version, .big);
    try out.appendSlice(a, &b4);
    var b2: [2]u8 = undefined;
    std.mem.writeInt(u16, &b2, @intCast(tags.len), .big);
    try out.appendSlice(a, &b2);
    try out.appendSlice(a, &@as([6]u8, @splat(0)));
    for (tags) |t| {
        try out.appendSlice(a, t);
        try out.appendSlice(a, &@as([12]u8, @splat(0)));
    }
    return out.toOwnedSlice(a);
}

test "bundled-font rule: the bundled fonts pass" {
    try static_check.require(bundled.inter_regular);
    try static_check.require(bundled.jetbrains_mono_regular);
}

test "bundled-font rule: version, CFF, variation tables and missing outlines are refused" {
    const cases = .{
        .{ 0x4F54544F, &[_]*const [4]u8{ "glyf", "loca" }, error.NotStaticTrueType },
        .{ 0x74727565, &[_]*const [4]u8{ "glyf", "loca" }, error.NotStaticTrueType },
        .{ 0x00010000, &[_]*const [4]u8{ "CFF ", "glyf", "loca" }, error.CffOutlines },
        .{ 0x00010000, &[_]*const [4]u8{ "CFF2", "glyf", "loca" }, error.CffOutlines },
        .{ 0x00010000, &[_]*const [4]u8{ "fvar", "glyf", "loca" }, error.VariableFont },
        .{ 0x00010000, &[_]*const [4]u8{ "glyf", "gvar", "loca" }, error.VariableFont },
        .{ 0x00010000, &[_]*const [4]u8{ "head", "loca" }, error.MissingGlyf },
        .{ 0x00010000, &[_]*const [4]u8{ "glyf", "head" }, error.MissingLoca },
    };
    inline for (cases) |c| {
        const d = try dir(c[0], c[1]);
        defer testing.allocator.free(d);
        try testing.expectError(c[2], static_check.require(d));
    }
    const ok = try dir(0x00010000, &.{ "glyf", "head", "loca" });
    defer testing.allocator.free(ok);
    try static_check.require(ok);
    try testing.expectError(error.Truncated, static_check.require(ok[0 .. ok.len - 1]));
    try testing.expectError(error.Truncated, static_check.require("\x00\x01"));
}

// ---- external anchor: CoreText ------------------------------------------------------------

/// Compare glyph ids, advances and point bounding boxes with what CoreText read
/// (tools/coretext_anchor.swift).
fn checkCoreText(data: []const u8, anchor: []const u8) !usize {
    const f = try Font.init(data);
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    var n: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, anchor, '\n');
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const cp = try std.fmt.parseInt(u21, it.next().?, 16);
        const gid = try std.fmt.parseInt(u16, it.next().?, 10);
        const adv = try std.fmt.parseFloat(f32, it.next().?);
        errdefer std.debug.print("U+{X:0>4}: CoreText says glyph {d}, advance {d}\n", .{ cp, gid, adv });
        try testing.expectEqual(gid, f.glyphIndex(cp));
        try testing.expectEqual(adv, @as(f32, @floatFromInt(f.advance(gid))));
        try f.outline(gid, &o);
        if (it.next()) |x0| {
            const want = [4]f32{ try std.fmt.parseFloat(f32, x0), try std.fmt.parseFloat(f32, it.next().?), try std.fmt.parseFloat(f32, it.next().?), try std.fmt.parseFloat(f32, it.next().?) };
            const got = o.bounds() orelse return error.TestUnexpectedResult;
            for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 0.01);
        } else {
            try testing.expectEqual(@as(usize, 0), o.np);
        }
        n += 1;
    }
    return n;
}

test "anchor: glyph ids, advances and outlines agree with CoreText (Inter)" {
    try testing.expect(try checkCoreText(bundled.inter_regular, @embedFile("testdata/coretext-inter.txt")) > 100);
}

test "anchor: glyph ids, advances and outlines agree with CoreText (JetBrains Mono)" {
    try testing.expect(try checkCoreText(bundled.jetbrains_mono_regular, @embedFile("testdata/coretext-jetbrains-mono.txt")) > 100);
}

// ---- fuzzing ----------------------------------------------------------------------------

const probe_text = "Hamburgefonstiv 0123 é漢\u{1F600}\xff";

/// Everything a client of zfont does with a font, on bytes that may be garbage. Errors are
/// fine; a crash, a leak or a hang is not.
fn exercise(data: []const u8, gids: []const u16) !void {
    const f = Font.init(data) catch return;
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    const face = zfont.Face{ .font = &f, .px = 16 };
    _ = zfont.text.measure(face, probe_text);
    var lines: [8]zfont.text.Line = undefined;
    _ = zfont.text.wrap(face, probe_text, 60, &lines);
    var it = zfont.text.Utf8.init(probe_text);
    var all: [64]u16 = undefined;
    var n: usize = 0;
    while (it.next()) |cp| : (n += 1) all[n] = f.glyphIndex(cp);
    for (gids) |g| {
        all[n] = g;
        n += 1;
        if (n == all.len) break;
    }
    for (all[0..n]) |g| {
        _ = f.advance(g);
        _ = f.leftSideBearing(g);
        _ = f.kerning(g, g +% 1);
        f.outline(g, &o) catch continue;
        var b = zfont.raster.rasterize(testing.allocator, &o, face.scale(), 0.25) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => continue,
        };
        b.deinit(testing.allocator);
    }
}

/// A writable copy of a bundled font that fuzz inputs patch and then restore.
var fuzz_font: ?[]u8 = null;

fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void {
    if (smith.value(bool)) {
        // Patch up to 16 bytes of a real font where the fuzzer chooses, then restore them: the
        // parser gets past the header and the fuzzer reaches cmap, loca, glyf and kern.
        const font = fuzz_font orelse blk: {
            fuzz_font = try std.heap.page_allocator.dupe(u8, bundled.jetbrains_mono_regular);
            break :blk fuzz_font.?;
        };
        var saved: [16]struct { at: usize, v: u8 } = undefined;
        const n = smith.value(u8) % saved.len;
        for (saved[0..n]) |*sv| {
            const at = smith.value(u32) % font.len;
            sv.* = .{ .at = at, .v = font[at] };
            font[at] = smith.value(u8);
        }
        defer {
            var i = n;
            while (i > 0) {
                i -= 1;
                font[saved[i].at] = saved[i].v;
            }
        }
        var gids: [8]u16 = undefined;
        for (&gids) |*g| g.* = smith.value(u16) % 1200;
        try exercise(font, &gids);
        return;
    }
    var buf: [1 << 16]u8 = undefined;
    const n = smith.slice(&buf);
    try exercise(buf[0..n], &.{ 0, 1, 2, 3, 4, 5, 6, 7 });
}

test "fuzz: the TrueType parser on arbitrary bytes (zig build test --fuzz)" {
    const sq = [_][2]i16{ .{ 0, 0 }, .{ 0, 500 }, .{ 500, 500 }, .{ 500, 0 } };
    const mini = try zfont.testfont.mini(testing.allocator, .{
        .glyphs = &.{ .empty, .{ .simple = &.{&sq} }, .{ .compound = &.{.{ .glyph = 1, .dx = 5, .dy = 5 }} } },
        .advances = &.{ 500, 600, 700 },
        .map = &.{ .{ 'A', 1 }, .{ 'B', 2 } },
        .kern = &.{.{ 1, 2, -40 }},
    });
    defer testing.allocator.free(mini);
    try std.testing.fuzz({}, fuzzOne, .{ .corpus = &.{ mini, bundled.inter_regular[0..4096] } });
}

const Table = struct { off: usize, len: usize };

fn tableOf(data: []const u8, i: usize) Table {
    const rec = 12 + i * 16;
    return .{ .off = std.mem.readInt(u32, data[rec + 8 ..][0..4], .big), .len = std.mem.readInt(u32, data[rec + 12 ..][0..4], .big) };
}

test "fuzz seeds: corrupted bundled fonts never crash the parser or the rasterizer" {
    var prng = std.Random.DefaultPrng.init(0xf0_47);
    const r = prng.random();
    for ([_][]const u8{ bundled.inter_regular, bundled.jetbrains_mono_regular }) |orig| {
        const buf = try testing.allocator.dupe(u8, orig);
        defer testing.allocator.free(buf);
        const n_tables = std.mem.readInt(u16, orig[4..6], .big);
        var saved: [64]struct { at: usize, v: u8 } = undefined;
        for (0..400) |_| {
            var ns: usize = 0;
            var data: []const u8 = buf;
            switch (r.uintLessThan(u8, 4)) {
                // Bytes inside a table: glyph data, loca entries, cmap segments, metrics.
                0, 1 => {
                    const t = tableOf(orig, r.uintLessThan(usize, n_tables));
                    for (0..r.intRangeAtMost(usize, 1, 32)) |_| {
                        const at = t.off + r.uintLessThan(usize, @max(1, t.len));
                        saved[ns] = .{ .at = at, .v = buf[at] };
                        ns += 1;
                        buf[at] = r.int(u8);
                    }
                },
                // A table record's offset or length.
                2 => {
                    const at = 12 + r.uintLessThan(usize, n_tables) * 16 + 8 + r.uintLessThan(usize, 8);
                    saved[ns] = .{ .at = at, .v = buf[at] };
                    ns += 1;
                    buf[at] = r.int(u8);
                },
                // The file cut short.
                else => data = buf[0..r.uintLessThan(usize, buf.len)],
            }
            var gids: [24]u16 = undefined;
            for (&gids) |*g| g.* = r.int(u16) % 2000;
            try exercise(data, &gids);
            while (ns > 0) {
                ns -= 1;
                buf[saved[ns].at] = saved[ns].v;
            }
        }
    }
}

test "fuzz seeds: random bytes behind a TrueType header" {
    var prng = std.Random.DefaultPrng.init(0xf0_48);
    const r = prng.random();
    var buf: [2048]u8 = undefined;
    for (0..3000) |_| {
        const n = r.intRangeAtMost(usize, 0, buf.len);
        r.bytes(buf[0..n]);
        if (n >= 6 and r.boolean()) {
            std.mem.writeInt(u32, buf[0..4], 0x00010000, .big);
            std.mem.writeInt(u16, buf[4..6], r.intRangeAtMost(u16, 0, 12), .big);
        }
        try exercise(buf[0..n], &.{ 0, 1, 2, 3 });
    }
}

// ---- goldens ----------------------------------------------------------------------------

const color = zr.color;
const ground = color.rgb(0x1c1c1e);
const ink = color.rgb(0xf4f4f5);
const ink2 = color.rgb(0xa1a1aa);
const accent = color.rgb(0x93b4f5);

/// Draw `s` with its baseline at `baseline` (device pixels) and its pen starting at `x`.
fn drawText(c: zr.Canvas, cache: *zfont.GlyphCache, font_id: u16, face: zfont.Face, s: []const u8, x: f32, baseline: i32, p: zr.Pixel) !void {
    var out: [256]zfont.text.Positioned = undefined;
    const l = zfont.text.layout(face, s, x, &out);
    const ps = cache.atlas.page_size;
    for (out[0..l.n]) |g| {
        const e = try cache.glyph(font_id, face, g.glyph, g.subpx);
        if (e.w == 0) continue;
        const data = cache.atlas.pageData(e.page);
        const m = zr.Mask{ .data = data[@as(usize, e.y) * ps + e.x ..], .width = e.w, .height = e.h, .stride = ps };
        c.mask(g.x + e.left, baseline + e.top, m, p);
    }
}

fn textScene(comptime s: u16) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(allocator: std.mem.Allocator, dst: zr.Surface) anyerror!void {
            const S: i32 = s;
            const F: f32 = @floatFromInt(s);
            const c = zr.Canvas.init(dst);
            c.fillSrc(dst.bounds(), ground);
            const inter = try Font.init(bundled.inter_regular);
            const mono = try Font.init(bundled.jetbrains_mono_regular);
            var cache = try zfont.GlyphCache.init(allocator, 512, 4);
            defer cache.deinit();
            const ui = zfont.Face{ .font = &inter, .px = 13 * F };
            const big = zfont.Face{ .font = &inter, .px = 20 * F };
            const small = zfont.Face{ .font = &inter, .px = 11 * F };
            const code = zfont.Face{ .font = &mono, .px = 13 * F };
            try drawText(c, &cache, 0, big, "Hamburgefonstiv 0123", 8 * F, 24 * S, ink);
            try drawText(c, &cache, 0, ui, "Zigix — Phase 3: «café», naïve", 8 * F, 44 * S, ink2);
            try drawText(c, &cache, 1, code, "fn f() !void {} // → ✓ 0O1lI", 8 * F, 62 * S, accent);
            // Quarter-pixel positions: the same stem at x + 0, 0.25, 0.5, 0.75.
            for (0..4) |q| {
                const x = (8 + @as(f32, @floatFromInt(q)) * 6 + @as(f32, @floatFromInt(q)) * 0.25) * F;
                try drawText(c, &cache, 0, big, "l", x, 104 * S, ink);
            }
            // A paragraph wrapped at spaces into 180 logical pixels.
            const para = "Text wraps at spaces; a line never grows past its box, and an over-long word gets a line of its own.";
            var lines: [8]zfont.text.Line = undefined;
            const n = zfont.text.wrap(small, para, 180 * F, &lines);
            const lh: i32 = @intFromFloat(@ceil(small.lineHeight()));
            for (lines[0..n], 0..) |ln, i| {
                try drawText(c, &cache, 0, small, para[ln.start..ln.end], 48 * F, 88 * S + @as(i32, @intCast(i)) * lh, ink2);
            }
            // A 1-px rule: whole device pixels at every scale.
            c.fill(zr.Rect.init(8 * S, 72 * S, 224 * S, S), color.rgba(0x93b4f5, 60));
        }
    }.render;
}

const scenes = [_]harness.Scene{
    .{ .name = "text@1x", .width = 240, .height = 140, .render = textScene(1) },
    .{ .name = "text@2x", .width = 480, .height = 280, .render = textScene(2) },
};

test "golden: text in both bundled fonts at scales 1 and 2" {
    try harness.check(testing.allocator, &scenes, goldens.manifest, build_options.update_goldens, "goldens");
}
