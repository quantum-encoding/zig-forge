//! The zraster suite: harness checks, property tests (SIMD equals scalar, region invariants,
//! buffer-age composition equals full recomposition) and golden frames at scales 1 and 2.

const std = @import("std");
const zr = @import("zraster");
const harness = @import("zraster_testing");
const goldens = @import("goldens");
const build_options = @import("build_options");

const testing = std.testing;
const color = zr.color;
const Rect = zr.Rect;
const Surface = zr.Surface;
const Region = zr.Region;
const Pixel = zr.Pixel;

// ---- harness ----------------------------------------------------------------------------

test "harness: pixel hash matches SHA-256 of the B,G,R,A bytes" {
    var px = [_]Pixel{ 0x80112233, 0xff000000, 0x00000000, 0xdeadbeef };
    const s = try Surface.fromSlice(&px, 2, 2, 2);
    // hashlib.sha256(bytes.fromhex("33221180000000ff00000000efbeadde")).hexdigest()
    try testing.expectEqualStrings("f6709dd36705f7a4f53206df66a52e7609dd0189491d475c55be1a52c6888edd", &harness.hexDigest(harness.pixelHash(s)));
    // Stride padding is not part of the frame.
    var padded = [_]Pixel{ 0x80112233, 0xff000000, 0x12345678, 0x00000000, 0xdeadbeef };
    const t = try Surface.fromSlice(&padded, 2, 2, 3);
    try testing.expectEqual(harness.pixelHash(s), harness.pixelHash(t));
}

test "harness: manifest lookup" {
    const m = "a@1x 4x2 00ff\nbb@2x 8x4 abcd\n";
    const e = harness.lookup(m, "bb@2x").?;
    try testing.expectEqual(@as(u32, 8), e.width);
    try testing.expectEqual(@as(u32, 4), e.height);
    try testing.expectEqualStrings("abcd", e.hash);
    try testing.expect(harness.lookup(m, "b@2x") == null);
    try testing.expect(harness.lookup(m, "a@1") == null);
}

test "harness: PNG dump starts with the PNG signature and an IHDR of the right size" {
    var s = try Surface.init(testing.allocator, 3, 2);
    defer s.deinit(testing.allocator);
    const bytes = try harness.encodePng(testing.allocator, s);
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", bytes[0..8]);
    try testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, bytes[16..20], .big));
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, bytes[20..24], .big));
}

// ---- property: SIMD equals scalar ---------------------------------------------------------

fn randPixel(r: std.Random) Pixel {
    return switch (r.uintLessThan(u8, 4)) {
        0 => r.int(u32), // anything, including colour above alpha
        1 => 0,
        2 => color.rgb(r.int(u24)),
        else => color.rgba(r.int(u24), r.int(u8)),
    };
}

fn randSurface(r: std.Random, w: u32, h: u32) !Surface {
    const s = try Surface.init(testing.allocator, w, h);
    for (s.pixels) |*p| p.* = randPixel(r);
    return s;
}

fn copyOf(s: Surface) !Surface {
    const c = try Surface.init(testing.allocator, s.width, s.height);
    @memcpy(c.pixels, s.pixels);
    return c;
}

fn randRect(r: std.Random, w: u32, h: u32) Rect {
    if (r.uintLessThan(u8, 20) == 0) {
        return Rect.init(r.int(i32), r.int(i32), r.int(i32), r.int(i32));
    }
    const wi: i32 = @intCast(w);
    const hi: i32 = @intCast(h);
    return Rect.init(r.intRangeAtMost(i32, -wi, 2 * wi), r.intRangeAtMost(i32, -hi, 2 * hi), r.intRangeAtMost(i32, -2, 2 * wi), r.intRangeAtMost(i32, -2, 2 * hi));
}

fn randF(r: std.Random, lo: f32, hi: f32) f32 {
    // Mostly quarter pixels, sometimes anything.
    if (r.boolean()) return lo + @as(f32, @floatFromInt(r.uintLessThan(u32, @intFromFloat((hi - lo) * 4)))) / 4;
    return lo + r.float(f32) * (hi - lo);
}

const iterations = 400;

test "property: SIMD equals scalar for fill, blit and mask blend" {
    var prng = std.Random.DefaultPrng.init(0x5eed_0001);
    const r = prng.random();
    for (0..iterations) |_| {
        const w = r.intRangeAtMost(u32, 1, 70);
        const h = r.intRangeAtMost(u32, 1, 9);
        var a = try randSurface(r, w, h);
        defer a.deinit(testing.allocator);
        var b = try copyOf(a);
        defer b.deinit(testing.allocator);
        const clip = randRect(r, w, h);
        const c = randPixel(r);
        switch (r.uintLessThan(u8, 3)) {
            0 => {
                const op: zr.ops.Op = if (r.boolean()) .src else .over;
                const rect = randRect(r, w, h);
                zr.ops.fill(.scalar, a, rect, clip, c, op);
                zr.ops.fill(.simd, b, rect, clip, c, op);
            },
            1 => {
                var src = try randSurface(r, r.intRangeAtMost(u32, 1, 70), r.intRangeAtMost(u32, 1, 9));
                defer src.deinit(testing.allocator);
                const op: zr.ops.Op = if (r.boolean()) .src else .over;
                const sr = randRect(r, src.width, src.height);
                const dx = r.intRangeAtMost(i32, -80, 80);
                const dy = r.intRangeAtMost(i32, -10, 10);
                zr.ops.blit(.scalar, a, dx, dy, src, sr, clip, op);
                zr.ops.blit(.simd, b, dx, dy, src, sr, clip, op);
            },
            else => {
                const mw = r.intRangeAtMost(u32, 1, 70);
                const mh = r.intRangeAtMost(u32, 1, 9);
                const data = try testing.allocator.alloc(u8, mw * mh);
                defer testing.allocator.free(data);
                r.bytes(data);
                const m = zr.Mask{ .data = data, .width = mw, .height = mh, .stride = mw };
                const dx = r.intRangeAtMost(i32, -80, 80);
                const dy = r.intRangeAtMost(i32, -10, 10);
                zr.ops.maskBlend(.scalar, a, dx, dy, m, clip, c);
                zr.ops.maskBlend(.simd, b, dx, dy, m, clip, c);
            },
        }
        try testing.expectEqualSlices(Pixel, a.pixels, b.pixels);
    }
}

test "property: SIMD equals scalar for rounded rectangles and borders" {
    var prng = std.Random.DefaultPrng.init(0x5eed_0002);
    const r = prng.random();
    for (0..iterations) |_| {
        const w = r.intRangeAtMost(u32, 1, 60);
        const h = r.intRangeAtMost(u32, 1, 40);
        var a = try randSurface(r, w, h);
        defer a.deinit(testing.allocator);
        var b = try copyOf(a);
        defer b.deinit(testing.allocator);
        const fw: f32 = @floatFromInt(w);
        const fh: f32 = @floatFromInt(h);
        const rect = zr.RectF{ .x = randF(r, -fw / 2, fw), .y = randF(r, -fh / 2, fh), .w = randF(r, 0, fw * 1.5), .h = randF(r, 0, fh * 1.5) };
        const radius = randF(r, 0, 20);
        const clip = randRect(r, w, h);
        const c = randPixel(r);
        if (r.boolean()) {
            zr.shape.roundedRect(.scalar, a, rect, radius, clip, c);
            zr.shape.roundedRect(.simd, b, rect, radius, clip, c);
        } else {
            const bw = randF(r, 0, 6);
            zr.shape.roundedBorder(.scalar, a, rect, radius, bw, clip, c);
            zr.shape.roundedBorder(.simd, b, rect, radius, bw, clip, c);
        }
        try testing.expectEqualSlices(Pixel, a.pixels, b.pixels);
    }
}

test "property: SIMD equals scalar for shadow masks" {
    var prng = std.Random.DefaultPrng.init(0x5eed_0003);
    const r = prng.random();
    for (0..60) |_| {
        const key = zr.shape.ShadowKey{
            .w = r.intRangeAtMost(u16, 1, 40),
            .h = r.intRangeAtMost(u16, 1, 30),
            .radius = r.intRangeAtMost(u16, 0, 12),
            .sigma = r.intRangeAtMost(u16, 0, 6),
        };
        const a = try zr.shape.shadowMask(.scalar, testing.allocator, key);
        defer testing.allocator.free(a.data);
        const b = try zr.shape.shadowMask(.simd, testing.allocator, key);
        defer testing.allocator.free(b.data);
        try testing.expectEqualSlices(u8, a.data, b.data);
    }
}

test "property: SIMD equals scalar for nearest and bilinear scaling" {
    var prng = std.Random.DefaultPrng.init(0x5eed_0004);
    const r = prng.random();
    for (0..iterations) |_| {
        const w = r.intRangeAtMost(u32, 1, 50);
        const h = r.intRangeAtMost(u32, 1, 20);
        var a = try randSurface(r, w, h);
        defer a.deinit(testing.allocator);
        var b = try copyOf(a);
        defer b.deinit(testing.allocator);
        var src = try randSurface(r, r.intRangeAtMost(u32, 1, 30), r.intRangeAtMost(u32, 1, 30));
        defer src.deinit(testing.allocator);
        const dst_rect = randRect(r, w, h);
        const src_rect = randRect(r, src.width, src.height);
        const clip = randRect(r, w, h);
        const filter: zr.scale.Filter = if (r.boolean()) .nearest else .bilinear;
        const op: zr.ops.Op = if (r.boolean()) .src else .over;
        zr.scale.scaleImage(.scalar, a, dst_rect, src, src_rect, clip, filter, op);
        zr.scale.scaleImage(.simd, b, dst_rect, src, src_rect, clip, filter, op);
        try testing.expectEqualSlices(Pixel, a.pixels, b.pixels);
    }
}

// ---- property: regions --------------------------------------------------------------------

test "property: a region covers everything added and nothing outside its bounding box" {
    var prng = std.Random.DefaultPrng.init(0x5eed_0005);
    const r = prng.random();
    for (0..300) |_| {
        var g: Region = .{};
        var added: [80]Rect = undefined;
        const n = r.intRangeAtMost(usize, 1, added.len);
        var bbox = Rect.empty;
        for (added[0..n]) |*a| {
            a.* = Rect.init(r.intRangeAtMost(i32, 0, 60), r.intRangeAtMost(i32, 0, 40), r.intRangeAtMost(i32, 0, 20), r.intRangeAtMost(i32, 0, 12));
            g.add(a.*);
            bbox = bbox.unionBounds(a.*);
        }
        try testing.expect(g.len <= Region.capacity);
        for (g.slice()) |rect| try testing.expect(bbox.containsRect(rect));
        var y: i32 = 0;
        while (y < 52) : (y += 1) {
            var x: i32 = 0;
            while (x < 80) : (x += 1) {
                var in_any = false;
                for (added[0..n]) |a| in_any = in_any or a.contains(x, y);
                if (in_any) try testing.expect(g.contains(x, y));
            }
        }
    }
}

test "property: under capacity a region is exactly the union, never more" {
    var prng = std.Random.DefaultPrng.init(0x5eed_0006);
    const r = prng.random();
    for (0..300) |_| {
        var g: Region = .{};
        var added: [Region.capacity]Rect = undefined;
        const n = r.intRangeAtMost(usize, 1, added.len);
        for (added[0..n]) |*a| {
            a.* = Rect.init(r.intRangeAtMost(i32, 0, 30), r.intRangeAtMost(i32, 0, 20), r.intRangeAtMost(i32, 0, 8), r.intRangeAtMost(i32, 0, 6));
            g.add(a.*);
        }
        var y: i32 = 0;
        while (y < 26) : (y += 1) {
            var x: i32 = 0;
            while (x < 38) : (x += 1) {
                var in_any = false;
                for (added[0..n]) |a| in_any = in_any or a.contains(x, y);
                try testing.expectEqual(in_any, g.contains(x, y));
            }
        }
    }
}

// ---- property: buffer age ---------------------------------------------------------------

/// A toy scene: windows over a ground, each a translucent card with a rounded inner panel.
/// Enough to exercise the real operations; the scene tree proper is zcomp's.
const Scene = struct {
    w: u32,
    h: u32,
    wins: [4]Win,

    const Win = struct { rect: Rect, fill: Pixel, panel: Rect, panel_color: Pixel };

    fn compose(s: *const Scene, dst: Surface, clip: Rect) void {
        const c = zr.Canvas.init(dst).clipped(clip);
        c.fillSrc(dst.bounds(), color.rgb(0x1c1c1e));
        for (s.wins) |win| {
            c.fill(win.rect, win.fill);
            // A window draws only inside its own rectangle, as a client buffer would.
            c.clipped(win.rect).roundedRect(zr.RectF.fromRect(win.panel.translate(win.rect.x, win.rect.y)), 3, win.panel_color);
            c.border(zr.RectF.fromRect(win.rect), 4, 1, color.rgba(0xffffff, 20));
        }
    }

    fn randomWin(r: std.Random, w: u32, h: u32) Win {
        return .{
            .rect = Rect.init(r.intRangeAtMost(i32, -20, @intCast(w)), r.intRangeAtMost(i32, -20, @intCast(h)), r.intRangeAtMost(i32, 8, 60), r.intRangeAtMost(i32, 8, 40)),
            .fill = color.rgba(r.int(u24), r.intRangeAtMost(u8, 60, 255)),
            .panel = Rect.init(r.intRangeAtMost(i32, 0, 6), r.intRangeAtMost(i32, 0, 6), r.intRangeAtMost(i32, 2, 20), r.intRangeAtMost(i32, 2, 14)),
            .panel_color = randPixel(r),
        };
    }

    /// Change something; return the screen-space damage.
    fn mutate(s: *Scene, r: std.Random) Region {
        var d: Region = .{};
        const i = r.uintLessThan(usize, s.wins.len);
        const win = &s.wins[i];
        switch (r.uintLessThan(u8, 4)) {
            0 => { // move
                d.add(win.rect);
                win.rect = win.rect.translate(r.intRangeAtMost(i32, -15, 15), r.intRangeAtMost(i32, -15, 15));
                d.add(win.rect);
            },
            1 => { // recolour
                win.fill = color.rgba(r.int(u24), r.intRangeAtMost(u8, 60, 255));
                d.add(win.rect);
            },
            2 => { // the client redraws part of its window
                const old = win.panel.translate(win.rect.x, win.rect.y);
                win.panel = Rect.init(r.intRangeAtMost(i32, 0, 6), r.intRangeAtMost(i32, 0, 6), r.intRangeAtMost(i32, 2, 20), r.intRangeAtMost(i32, 2, 14));
                win.panel_color = randPixel(r);
                d.add(old);
                d.add(win.panel.translate(win.rect.x, win.rect.y));
            },
            else => { // raise to the top
                const top = s.wins[i];
                var k = i;
                while (k + 1 < s.wins.len) : (k += 1) s.wins[k] = s.wins[k + 1];
                s.wins[s.wins.len - 1] = top;
                d.add(top.rect);
            },
        }
        return d;
    }
};

const AgePolicy = enum { buffer_age, current_damage_only };

/// Run `frames` flipped frames on the memory scanout, resizing at frame `resize_at`. Returns
/// the first frame whose screen differs from a full recomposition, or null.
fn runFlips(seed: u64, frames: usize, resize_at: usize, policy: AgePolicy) !?usize {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var scene = Scene{ .w = r.intRangeAtMost(u32, 40, 90), .h = r.intRangeAtMost(u32, 30, 70), .wins = undefined };
    for (&scene.wins) |*w| w.* = Scene.randomWin(r, scene.w, scene.h);
    var out = try zr.MemoryScanout.init(testing.allocator, scene.w, scene.h);
    defer out.deinit();
    var history: zr.damage.History = .{};
    for (0..frames) |t| {
        var dmg = scene.mutate(r);
        if (t == resize_at) {
            scene.w = r.intRangeAtMost(u32, 40, 90);
            scene.h = r.intRangeAtMost(u32, 30, 70);
            try out.resize(scene.w, scene.h);
            history.reset();
        }
        const screen = Rect.init(0, 0, @intCast(scene.w), @intCast(scene.h));
        dmg.clip(screen);
        const back = out.acquire();
        const repaint = switch (policy) {
            .buffer_age => history.repaint(&dmg, back.age, screen),
            .current_damage_only => if (back.age == 0) Region.fromRect(screen) else dmg,
        };
        for (repaint.slice()) |rect| scene.compose(back.surface, rect);
        history.push(&dmg);
        out.present(&repaint);

        var full = try Surface.init(testing.allocator, scene.w, scene.h);
        defer full.deinit(testing.allocator);
        scene.compose(full, screen);
        if (!out.front().eql(full)) return t;
    }
    return null;
}

test "property: buffer-age repaint equals full recomposition over flipped frames, with a resize" {
    // Two alternating buffers, 12 frames each (well past 4), a resize at frame 6.
    var seed: u64 = 1;
    while (seed <= 300) : (seed += 1) {
        if (try runFlips(seed, 12, 6, .buffer_age)) |t| {
            std.debug.print("seed {d}: frame {d} differs from a full recomposition\n", .{ seed, t });
            return error.TestUnexpectedResult;
        }
    }
}

test "property has teeth: repainting only this frame's damage into an age-2 buffer goes stale" {
    var stale: usize = 0;
    var seed: u64 = 1;
    while (seed <= 50) : (seed += 1) {
        if (try runFlips(seed, 12, 6, .current_damage_only) != null) stale += 1;
    }
    try testing.expect(stale > 25);
}

// ---- goldens ----------------------------------------------------------------------------

const ground = color.rgb(0x1c1c1e);
const card = color.rgb(0x232326);
const card2 = color.rgb(0x2c2c30);
const rule = color.rgba(0xffffff, 20);
const ink = color.rgb(0xf4f4f5);
const ink2 = color.rgb(0xa1a1aa);
const accent = color.rgb(0x93b4f5);
const signal = color.rgb(0xfbbf24);
const danger = color.rgb(0xf87171);

fn opsScene(comptime s: u16) *const fn (std.mem.Allocator, Surface) anyerror!void {
    return struct {
        fn render(allocator: std.mem.Allocator, dst: Surface) anyerror!void {
            const S: i32 = s;
            const F: f32 = @floatFromInt(s);
            const c = zr.Canvas.init(dst);
            c.fillSrc(dst.bounds(), ground);
            var cache: zr.shape.ShadowCache = .{};
            defer cache.deinit(allocator);
            try c.shadow(&cache, allocator, Rect.init(10 * S, 10 * S, 80 * S, 50 * S), 8 * s, 4 * s, 0, 2 * S, color.rgba(0x000000, 160));
            c.roundedRect(.{ .x = 10 * F, .y = 10 * F, .w = 80 * F, .h = 50 * F }, 8 * F, card);
            c.border(.{ .x = 10 * F, .y = 10 * F, .w = 80 * F, .h = 50 * F }, 8 * F, F, rule);
            c.roundedRect(.{ .x = 20 * F, .y = 20 * F, .w = 40 * F, .h = 12 * F }, 6 * F, accent);
            c.roundedRect(.{ .x = 70 * F, .y = 22 * F, .w = 8 * F, .h = 8 * F }, 4 * F, signal);
            c.fill(Rect.init(20 * S, 40 * S, 60 * S, S), ink2);
            c.fill(Rect.init(20 * S, 46 * S, 60 * S, S), rule);
            c.roundedRect(.{ .x = 20 * F, .y = 50 * F, .w = 60 * F, .h = 6 * F }, 0, card2);
            c.fill(Rect.init(100 * S, 10 * S, 40 * S, 30 * S), color.rgba(0xf87171, 160));
            c.fill(Rect.init(115 * S, 25 * S, 40 * S, 30 * S), color.rgba(0x93b4f5, 128));
            // A 4x4 image, scaled both ways.
            var img = try Surface.init(allocator, 4, 4);
            defer img.deinit(allocator);
            for (img.pixels, 0..) |*p, i| {
                const x = i % 4;
                const y = i / 4;
                p.* = if ((x + y) % 2 == 0) color.rgb(@intCast(0x203040 + x * 0x300000 + y * 0x003000)) else color.rgba(0xfbbf24, @intCast(80 + 40 * y));
            }
            c.image(Rect.init(100 * S, 62 * S, 24 * S, 24 * S), img, img.bounds(), .nearest);
            c.image(Rect.init(130 * S, 62 * S, 24 * S, 24 * S), img, img.bounds(), .bilinear);
            // A coverage gradient.
            const mw: u32 = 70 * s;
            const mh: u32 = 8 * s;
            const m = try allocator.alloc(u8, mw * mh);
            defer allocator.free(m);
            for (m, 0..) |*v, i| v.* = @intCast((i % mw) * 255 / (mw - 1));
            c.mask(10 * S, 74 * S, .{ .data = m, .width = mw, .height = mh, .stride = mw }, ink);
            c.border(.{ .x = 10.5 * F, .y = 86.5 * F, .w = 70 * F, .h = 8 * F }, 4 * F, F, danger);
        }
    }.render;
}

const frame_rows = [_][]const u8{
    "┌──┐╔══╗╭──╮┏━━┓",
    "│  │║  ║│  │┃  ┃",
    "├──┤╠══╣│░▒│┣━━┫",
    "└──┘╚══╝╰──╯┗━━┛",
};

fn boxScene(comptime s: u16) *const fn (std.mem.Allocator, Surface) anyerror!void {
    return struct {
        fn render(allocator: std.mem.Allocator, dst: Surface) anyerror!void {
            const cw: u32 = 8 * s;
            const ch: u32 = 16 * s;
            const c = zr.Canvas.init(dst);
            c.fillSrc(dst.bounds(), ground);
            const scratch = try allocator.alloc(u8, cw * ch);
            defer allocator.free(scratch);
            var cp: u21 = zr.boxdraw.first;
            while (cp <= zr.boxdraw.last) : (cp += 1) {
                const i: u32 = cp - zr.boxdraw.first;
                _ = c.boxChar(@intCast((i % 16) * cw), @intCast((i / 16) * ch), cp, cw, ch, s, ink, scratch);
            }
            for (frame_rows, 0..) |row, ry| {
                var it = (try std.unicode.Utf8View.init(row)).iterator();
                var col: u32 = 0;
                while (it.nextCodepoint()) |g| : (col += 1) {
                    _ = c.boxChar(@intCast(col * cw), @intCast((10 + ry) * ch), g, cw, ch, s, accent, scratch);
                }
            }
        }
    }.render;
}

const scenes = [_]harness.Scene{
    .{ .name = "ops@1x", .width = 160, .height = 100, .render = opsScene(1) },
    .{ .name = "ops@2x", .width = 320, .height = 200, .render = opsScene(2) },
    .{ .name = "boxdraw@1x", .width = 16 * 8, .height = 14 * 16, .render = boxScene(1) },
    .{ .name = "boxdraw@2x", .width = 16 * 16, .height = 14 * 32, .render = boxScene(2) },
};

test "golden: zraster operations and box drawing at scales 1 and 2" {
    try harness.check(testing.allocator, &scenes, goldens.manifest, build_options.update_goldens, "goldens");
}
