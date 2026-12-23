//! Inline-graphics lifecycle anchors — the four failure modes the SPEC names as
//! "the engineering; everything else is plumbing", plus an ABI-level recorded-
//! stream anchor.
//!
//! Every case drives bytes through the REAL parser (Pane.processOutput /
//! zterm_feed), so the APC capture + Kitty control parse are under test too — not
//! just the graphics bookkeeping.
//!
//!   1. Scroll off the top of scrollback  → placement evicted, image freed.
//!   2. Partial viewport clip             → clipped on-screen rect, never OOB.
//!   3. Resize/reflow under a placement    → no crash, sane clipped rect.
//!   4. Alt-screen switch (the DOOM case) → per-screen isolation, no leak.

const std = @import("std");
const session = @import("session.zig");
const terminal = @import("terminal.zig");
const gfx = @import("graphics.zig");
const capi = @import("capi.zig");
const pty = @import("pty.zig");

const talloc = std.testing.allocator;

/// A session's program that sits quietly on its terminal while bytes are fed
/// to the emulator directly (nothing here drains the PTY).
const SITTER: [*:0]const u8 = if (@import("builtin").os.tag == .windows) "C:\\Windows\\System32\\cmd.exe" else "/bin/cat";

// A 2x2 RGBA test image (red, green, blue, white).
const PIXELS = [_]u8{
    0xFF, 0x00, 0x00, 0xFF,
    0x00, 0xFF, 0x00, 0xFF,
    0x00, 0x00, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF,
};

fn base64Alloc(pixels: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const buf = try talloc.alloc(u8, enc.calcSize(pixels.len));
    _ = enc.encode(buf, pixels);
    return buf;
}

/// Build a Kitty a=T (transmit + place at cursor) escape for an RGBA image.
fn transmitPlace(id: u32, s: u32, v: u32, cols: u32, rows: u32, pixels: []const u8) ![]u8 {
    const b64 = try base64Alloc(pixels);
    defer talloc.free(b64);
    return std.fmt.allocPrint(talloc, "\x1b_Ga=T,f=32,i={d},s={d},v={d},c={d},r={d};{s}\x1b\\", .{ id, s, v, cols, rows, b64 });
}

fn deleteById(id: u32) ![]u8 {
    return std.fmt.allocPrint(talloc, "\x1b_Ga=d,d=i,i={d}\x1b\\", .{id});
}

const H = struct {
    sess: *session.Session,

    fn init(rows: u16, cols: u16, scrollback: u32) !H {
        const rect = session.Rect{ .x = 0, .y = 0, .width = cols, .height = rows };
        return .{ .sess = try session.Session.init(talloc, "gfx", rect, scrollback) };
    }
    fn deinit(self: *H) void {
        self.sess.deinit();
    }
    fn feed(self: *H, bytes: []const u8) void {
        self.sess.getActiveWindow().getActivePane().processOutput(bytes);
    }
    fn term(self: *H) *terminal.Terminal {
        return &self.sess.getActiveWindow().getActivePane().terminal;
    }
    /// Count placements whose clipped rect is currently on-screen (mirrors
    /// zterm_placement_count).
    fn visibleCount(self: *H) usize {
        const t = self.term();
        const top = t.graphicsViewportTopAbs();
        var n: usize = 0;
        for (t.graphics.placements.items) |p| {
            const img = t.graphics.findImage(p.image_id) orelse continue;
            if (gfx.clip(p, img, top, t.grid.rows, t.grid.cols) != null) n += 1;
        }
        return n;
    }
};

fn freedContains(t: *terminal.Terminal, id: u32) bool {
    for (t.graphics_freed.items) |x| {
        if (x == id) return true;
    }
    return false;
}

// ============================================================================
// 1. Scroll off the top of scrollback → evicted + freed.
// ============================================================================
test "lifecycle 1: scroll off top of scrollback evicts the placement and frees the image" {
    var h = try H.init(10, 20, 4); // tiny scrollback so eviction is quick
    defer h.deinit();

    const stream = try transmitPlace(1, 2, 2, 2, 2, &PIXELS);
    defer talloc.free(stream);
    h.feed(stream);

    try std.testing.expectEqual(@as(usize, 1), h.term().graphics.placements.items.len);
    try std.testing.expectEqual(@as(usize, 1), h.term().graphics.images.items.len);
    try std.testing.expectEqual(@as(usize, 1), h.visibleCount());

    // Scroll far past the scrollback depth. The placement (anchor 0) is gone
    // once its whole rect drops below the oldest retained line.
    var i: usize = 0;
    while (i < 60) : (i += 1) h.feed("\n");

    try std.testing.expectEqual(@as(usize, 0), h.term().graphics.placements.items.len);
    try std.testing.expectEqual(@as(usize, 0), h.term().graphics.images.items.len);
    try std.testing.expectEqual(@as(usize, 0), h.visibleCount());
    try std.testing.expect(freedContains(h.term(), 1)); // image freed → host releases texture
}

// ============================================================================
// 2. Partial viewport clip → clipped rect, source crop, never OOB.
// ============================================================================
test "lifecycle 2: a placement scrolled partly above the top reports a clipped, in-bounds rect" {
    var h = try H.init(10, 20, 100);
    defer h.deinit();

    // Place a 2x4-cell image (image 2x8 px) at row 1.
    h.feed("\x1b[2;1H"); // CUP row 2 (0-based row 1)
    const stream = try transmitPlace(1, 2, 8, 2, 4, &(PIXELS ++ PIXELS ++ PIXELS ++ PIXELS));
    defer talloc.free(stream);
    h.feed(stream);
    try std.testing.expectEqual(@as(i64, 1), h.term().graphics.placements.items[0].anchor_line);

    // Scroll up 3: the image top (anchor 1) is now 2 rows above the top row.
    h.feed("\x1b[3S");

    const t = h.term();
    const top = t.graphicsViewportTopAbs();
    const p = t.graphics.placements.items[0];
    const img = t.graphics.findImage(p.image_id).?;
    const vr = gfx.clip(p, img, top, t.grid.rows, t.grid.cols).?;

    // On-screen rect is clamped to the viewport (top-left, 2 of 4 rows remain).
    try std.testing.expectEqual(@as(u16, 0), vr.cell_y);
    try std.testing.expectEqual(@as(u16, 2), vr.cell_h);
    // Never out of bounds.
    try std.testing.expect(vr.cell_y + vr.cell_h <= t.grid.rows);
    try std.testing.expect(vr.cell_x + vr.cell_w <= t.grid.cols);
    // Source crop skips the 2 clipped rows: 2/4 of 8px = 4px off the top.
    try std.testing.expectEqual(@as(u32, 4), vr.src_y);
    try std.testing.expectEqual(@as(u32, 4), vr.src_h);
}

// ============================================================================
// 3. Resize under a placement → no crash, cell size unchanged, sane clip.
// ============================================================================
test "lifecycle 3: resize under a placement keeps cell size, survives anchor, clips sanely" {
    var h = try H.init(10, 20, 100);
    defer h.deinit();

    h.feed("\x1b[4;1H"); // row 4 (0-based 3)
    const pixels: [8 * 8 * 4]u8 = @splat(0x7F);
    const stream = try transmitPlace(1, 8, 8, 4, 4, &pixels);
    defer talloc.free(stream);
    h.feed(stream);
    try std.testing.expectEqual(@as(i64, 3), h.term().graphics.placements.items[0].anchor_line);

    // Shrink both dimensions under the placement.
    try h.term().resize(6, 6);

    const t = h.term();
    const p = t.graphics.placements.items[0];
    // Cell size is fixed at place-time (images are sized in cells, not reflowed).
    try std.testing.expectEqual(@as(u16, 4), p.cell_w);
    try std.testing.expectEqual(@as(u16, 4), p.cell_h);
    try std.testing.expectEqual(@as(i64, 3), p.anchor_line);

    const top = t.graphicsViewportTopAbs();
    const img = t.graphics.findImage(p.image_id).?;
    const vr = gfx.clip(p, img, top, t.grid.rows, t.grid.cols).?;
    // Clipped to the new 6x6 geometry, never OOB.
    try std.testing.expect(vr.cell_x + vr.cell_w <= 6);
    try std.testing.expect(vr.cell_y + vr.cell_h <= 6);
    try std.testing.expectEqual(@as(u16, 3), vr.cell_y);
    try std.testing.expectEqual(@as(u16, 3), vr.cell_h); // rows 3..6
}

// ============================================================================
// 4. Alt-screen switch → per-screen isolation, alt placements freed on exit.
// ============================================================================
test "lifecycle 4: alt-screen placements never leak into the primary; freed on exit" {
    var h = try H.init(10, 20, 100);
    defer h.deinit();

    // Place image 1 on the PRIMARY screen.
    const s1 = try transmitPlace(1, 2, 2, 2, 2, &PIXELS);
    defer talloc.free(s1);
    h.feed(s1);
    try std.testing.expectEqual(@as(usize, 1), h.term().graphics.placements.items.len);

    // Enter the alt screen: placements swap to a fresh, empty set.
    h.feed("\x1b[?1049h");
    try std.testing.expect(h.term().modes.alt_screen);
    try std.testing.expectEqual(@as(usize, 0), h.term().graphics.placements.items.len);

    // Place image 2 on the ALT screen (as DOOM would per frame).
    const s2 = try transmitPlace(2, 2, 2, 2, 2, &PIXELS);
    defer talloc.free(s2);
    h.feed(s2);
    try std.testing.expectEqual(@as(usize, 1), h.term().graphics.placements.items.len);
    try std.testing.expectEqual(@as(u32, 2), h.term().graphics.placements.items[0].image_id);

    // Exit the alt screen: alt placements are DISCARDED, alt image freed, and
    // the primary set is restored byte-for-byte.
    h.feed("\x1b[?1049l");
    try std.testing.expect(!h.term().modes.alt_screen);
    try std.testing.expectEqual(@as(usize, 1), h.term().graphics.placements.items.len);
    try std.testing.expectEqual(@as(u32, 1), h.term().graphics.placements.items[0].image_id); // primary's own
    try std.testing.expectEqual(@as(usize, 1), h.term().graphics.images.items.len);
    try std.testing.expectEqual(@as(u32, 1), h.term().graphics.images.items[0].id);
    // The alt image (2) was freed; the primary image (1) was NOT.
    try std.testing.expect(freedContains(h.term(), 2));
    try std.testing.expect(!freedContains(h.term(), 1));
}

// ============================================================================
// ABI integration — the C ABI surface a host renderer drives, staged so we see
// the placement appear, move with a scroll, expose its bytes, and free on delete.
// ============================================================================
test "graphics ABI: transmit, place, image_data, scroll-move, delete + freed" {
    try pty.skipIfUnavailable();
    var id: u64 = 0;
    const hh = capi.zterm_create(24, 80, SITTER, &id) orelse return error.CreateFailed;
    defer capi.zterm_destroy(hh);

    const gen0 = capi.zterm_graphics_generation(hh);

    // Transmit + place a 2x2 image at row 3 (CUP row 4).
    capi.zterm_feed(hh, "\x1b[4;1H", 6);
    const stream = try transmitPlace(1, 2, 2, 2, 2, &PIXELS);
    defer talloc.free(stream);
    capi.zterm_feed(hh, stream.ptr, stream.len);

    try std.testing.expectEqual(@as(usize, 1), capi.zterm_placement_count(hh));
    try std.testing.expect(capi.zterm_graphics_generation(hh) > gen0);

    var pl: capi.CPlacement = undefined;
    try std.testing.expectEqual(@as(c_int, 0), capi.zterm_placement_at(hh, 0, &pl));
    try std.testing.expectEqual(@as(u32, 1), pl.image_id);
    try std.testing.expectEqual(@as(u16, 0), pl.cell_x);
    try std.testing.expectEqual(@as(u16, 3), pl.cell_y);
    try std.testing.expectEqual(@as(u16, 2), pl.cell_w);
    try std.testing.expectEqual(@as(u16, 2), pl.cell_h);
    try std.testing.expectEqual(@as(c_int, -1), capi.zterm_placement_at(hh, 1, &pl)); // only one

    // Image bytes + info come straight back (host decodes; core does not).
    var info: capi.CImageInfo = undefined;
    var buf: [64]u8 = undefined;
    const n = capi.zterm_image_data(hh, 1, &buf, buf.len, &info);
    try std.testing.expectEqual(@as(usize, 16), n);
    try std.testing.expectEqual(@as(u32, 2), info.width);
    try std.testing.expectEqual(@as(u32, 2), info.height);
    try std.testing.expectEqual(@as(u8, 0), info.format); // RGBA
    try std.testing.expectEqualSlices(u8, &PIXELS, buf[0..16]);

    // Scroll up 2 — the placement MOVES with the content (anchor line fixed).
    capi.zterm_feed(hh, "\x1b[2S", 4);
    try std.testing.expectEqual(@as(usize, 1), capi.zterm_placement_count(hh));
    try std.testing.expectEqual(@as(c_int, 0), capi.zterm_placement_at(hh, 0, &pl));
    try std.testing.expectEqual(@as(u16, 1), pl.cell_y); // 3 → 1

    // Drain freed, then delete by id → count 0, freed reports the id.
    _ = capi.zterm_take_freed_images(hh, null, 0);
    const del = try deleteById(1);
    defer talloc.free(del);
    capi.zterm_feed(hh, del.ptr, del.len);
    try std.testing.expectEqual(@as(usize, 0), capi.zterm_placement_count(hh));

    var freed: [8]u32 = undefined;
    const nfreed = capi.zterm_take_freed_images(hh, &freed, freed.len);
    try std.testing.expectEqual(@as(usize, 1), nfreed);
    try std.testing.expectEqual(@as(u32, 1), freed[0]);
    // Image is gone from the store.
    try std.testing.expectEqual(@as(usize, 0), capi.zterm_image_data(hh, 1, null, 0, null));
}

// ============================================================================
// Committed recorded-stream anchor: tests/fixtures/graphics_kitty_rgba.bin
// transmits a 2x2 RGBA image, places it at row 5, and scrolls up 3. The ABI
// must report the image present and the placement moved to row 2.
// ============================================================================
test "recorded-stream anchor: committed .bin replays to the expected ABI state" {
    const fixture = @embedFile("graphics_fixture");

    try pty.skipIfUnavailable();
    var id: u64 = 0;
    const hh = capi.zterm_create(24, 80, SITTER, &id) orelse return error.CreateFailed;
    defer capi.zterm_destroy(hh);

    capi.zterm_feed(hh, fixture.ptr, fixture.len);

    try std.testing.expectEqual(@as(usize, 1), capi.zterm_placement_count(hh));
    var pl: capi.CPlacement = undefined;
    try std.testing.expectEqual(@as(c_int, 0), capi.zterm_placement_at(hh, 0, &pl));
    try std.testing.expectEqual(@as(u32, 1), pl.image_id);
    try std.testing.expectEqual(@as(u16, 2), pl.cell_y); // placed at row 5, scrolled up 3
    try std.testing.expectEqual(@as(u16, 2), pl.cell_w);
    try std.testing.expectEqual(@as(u16, 2), pl.cell_h);

    var info: capi.CImageInfo = undefined;
    var buf: [64]u8 = undefined;
    const n = capi.zterm_image_data(hh, 1, &buf, buf.len, &info);
    try std.testing.expectEqual(@as(usize, 16), n);
    try std.testing.expectEqual(@as(u32, 2), info.width);
    try std.testing.expectEqualSlices(u8, &PIXELS, buf[0..16]);

    // Delete frees it.
    const del = try deleteById(1);
    defer talloc.free(del);
    capi.zterm_feed(hh, del.ptr, del.len);
    try std.testing.expectEqual(@as(usize, 0), capi.zterm_placement_count(hh));
    var freed: [8]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 1), capi.zterm_take_freed_images(hh, &freed, freed.len));
    try std.testing.expectEqual(@as(u32, 1), freed[0]);
}

// ============================================================================
// Limits. Images and placements come from untrusted output, so memory and the
// work of one command or one scrolled line are bounded.
// ============================================================================

/// Transmit without placing: `len` bytes of opaque (PNG-tagged) data.
fn transmitOpaque(id: u32, len: usize) ![]u8 {
    const data = try talloc.alloc(u8, len);
    defer talloc.free(data);
    @memset(data, 0xAB);
    const b64 = try base64Alloc(data);
    defer talloc.free(b64);
    return std.fmt.allocPrint(talloc, "\x1b_Ga=t,f=100,i={d};{s}\x1b\\", .{ id, b64 });
}

fn heldBytes(t: *terminal.Terminal) usize {
    return t.graphics.total_bytes + (if (t.alt_graphics) |g| g.total_bytes else 0);
}

/// Every image's `refs` is the number of its placements, every placement has
/// its image, and `total_bytes` is the sum of the images.
fn checkBooks(g: *const gfx.GraphicsState) !void {
    var bytes: usize = 0;
    for (g.images.items) |img| {
        bytes += img.bytes.len;
        var n: u32 = 0;
        for (g.placements.items) |p| n += @intFromBool(p.image_id == img.id);
        try std.testing.expectEqual(n, img.refs);
    }
    for (g.placements.items) |p| try std.testing.expect(g.findImage(p.image_id) != null);
    try std.testing.expectEqual(bytes, g.total_bytes);
}

test "kitty: re-transmitting an id deletes the old image and all its placements" {
    // graphics-protocol.rst: "When re-transmitting image data for a specific
    // id, the existing image and all its placements must be deleted."
    var h = try H.init(10, 20, 10);
    defer h.deinit();
    const s = try transmitPlace(1, 2, 2, 2, 2, &PIXELS);
    defer talloc.free(s);
    for (0..100) |_| h.feed(s); // one image per frame, never deleted
    try std.testing.expectEqual(@as(usize, 1), h.term().graphics.images.items.len);
    try std.testing.expectEqual(@as(usize, 1), h.term().graphics.placements.items.len);
    try std.testing.expectEqual(@as(usize, 1), h.term().graphics_freed.items.len); // one id, once
    // "not actually displayed until a placement for it is created"
    const t = try transmitOpaque(1, 8);
    defer talloc.free(t);
    h.feed(t);
    try std.testing.expectEqual(@as(usize, 0), h.term().graphics.placements.items.len);
    try checkBooks(&h.term().graphics);
}

test "placements are capped: the newest stay, and an image goes with its last one" {
    var h = try H.init(10, 20, 10);
    defer h.deinit();
    const g = &h.term().graphics;
    const first = try transmitPlace(7, 2, 2, 1, 1, &PIXELS);
    defer talloc.free(first);
    const s = try transmitPlace(1, 2, 2, 1, 1, &PIXELS);
    defer talloc.free(s);
    h.feed(first);
    h.feed(s);
    for (0..5000) |i| {
        var b: [48]u8 = undefined;
        h.feed(try std.fmt.bufPrint(&b, "\x1b[{d};{d}H\x1b_Ga=p,i=1,c=1,r=1\x1b\\", .{ 1 + i % 10, 1 + i % 20 }));
        try std.testing.expect(g.placements.items.len <= gfx.MAX_PLACEMENTS);
    }
    const last = g.placements.items[g.placements.items.len - 1];
    try std.testing.expectEqual(@as(u16, 4999 % 20), last.col);
    try std.testing.expectEqual(@as(i64, 4999 % 10), last.anchor_line);
    try std.testing.expect(g.findImage(7) == null); // its only placement was the oldest
    try std.testing.expect(freedContains(h.term(), 7));
    try std.testing.expect(g.findImage(1) != null);
    try checkBooks(g);
}

test "placing an image while its own oldest placements are dropped keeps the image" {
    var h = try H.init(10, 20, 10);
    defer h.deinit();
    const g = &h.term().graphics;
    const a = try transmitPlace(1, 2, 2, 1, 1, &PIXELS);
    defer talloc.free(a);
    const b = try transmitPlace(2, 2, 2, 1, 1, &PIXELS);
    defer talloc.free(b);
    h.feed(a); // image 1 has one placement, the oldest
    h.feed(b);
    while (g.placements.items.len < gfx.MAX_PLACEMENTS) h.feed("\x1b_Ga=p,i=2,c=1,r=1\x1b\\");
    h.feed("\x1b_Ga=p,i=1,c=1,r=1\x1b\\");
    try std.testing.expect(g.findImage(1) != null);
    try std.testing.expectEqual(@as(u32, 1), g.placements.items[g.placements.items.len - 1].image_id);
    try checkBooks(g);
}

test "scrolling placements out keeps the books, whatever order they end in" {
    var h = try H.init(6, 20, 3);
    defer h.deinit();
    const t = h.term();
    for (0..400) |i| {
        const s = try transmitPlace(@intCast(1 + i % 5), 2, 2, 1, @intCast(1 + (i * 7) % 11), &PIXELS);
        defer talloc.free(s);
        h.feed(s);
        h.feed("\x1b_Ga=p,i=3,c=1,r=2\x1b\\");
        if (i % 3 != 0) h.feed("\x1b[6;1H\n");
        try checkBooks(&t.graphics);
        // Nothing wholly above history is kept.
        const oldest = t.graphics.epoch - @as(i64, @intCast(t.scrollback.len));
        for (t.graphics.placements.items) |p| try std.testing.expect(p.anchor_line + p.cell_h > oldest);
    }
    for (0..30) |_| h.feed("\n");
    try std.testing.expectEqual(@as(usize, 0), t.graphics.placements.items.len);
    try std.testing.expectEqual(@as(usize, 0), t.graphics.images.items.len);
}

test "images are capped by number" {
    var h = try H.init(4, 10, 4);
    defer h.deinit();
    for (1..gfx.MAX_IMAGES + 50) |id| {
        const s = try transmitOpaque(@intCast(id), 1);
        defer talloc.free(s);
        h.feed(s);
    }
    try std.testing.expectEqual(gfx.MAX_IMAGES, h.term().graphics.images.items.len);
    h.feed("\x1b_Ga=t,f=100,i=1;\x1b\\"); // no data: no image, and the old one stays
    try std.testing.expect(h.term().graphics.findImage(1) != null);
    try checkBooks(&h.term().graphics);
}

test "the byte cap covers new, replaced and chunked images, both screens, and is given back" {
    var h = try H.init(4, 10, 4);
    defer h.deinit();
    const t = h.term();
    try std.testing.expectEqual(gfx.STORE_CAP_BYTES, t.image_cap);
    const cap = 64 * 1024; // the same rule, small enough to fill quickly
    t.image_cap = cap;
    // Eight small images, each then replaced by one of a quarter of the cap.
    for (1..9) |id| {
        const s = try transmitOpaque(@intCast(id), 1);
        defer talloc.free(s);
        h.feed(s);
    }
    for (1..9) |id| {
        const s = try transmitOpaque(@intCast(id), cap / 4);
        defer talloc.free(s);
        const gen = t.graphics_gen;
        h.feed(s);
        try std.testing.expect(t.graphics_gen != gen); // the old image went, even if the new was refused
        try std.testing.expect(heldBytes(t) <= cap);
    }
    try std.testing.expect(heldBytes(t) >= cap / 2); // the cap refuses, it does not empty
    // Replacing a held image at the cap by one its size works.
    {
        var id: u32 = 0;
        for (t.graphics.images.items) |img| if (img.bytes.len == cap / 4) {
            id = img.id;
        };
        const s = try transmitOpaque(id, cap / 4);
        defer talloc.free(s);
        h.feed(s);
        try std.testing.expectEqual(cap / 4, t.graphics.findImage(id).?.bytes.len);
    }
    // The alternate screen shares it.
    h.feed("\x1b[?1049h");
    const big = try transmitOpaque(100, cap / 2);
    defer talloc.free(big);
    h.feed(big);
    try std.testing.expect(t.graphics.findImage(100) == null);
    try std.testing.expect(heldBytes(t) <= cap);
    // RIS from there frees both screens, and the whole cap is usable again.
    h.feed("\x1bc");
    try std.testing.expectEqual(@as(usize, 0), heldBytes(t));
    // The same image sent in chunks counts the same.
    for (1..4) |id| {
        const s = try transmitOpaque(@intCast(id), cap / 2);
        defer talloc.free(s);
        const semi = std.mem.indexOfScalar(u8, s, ';').?;
        const data = s[semi + 1 .. s.len - 2];
        const half = data.len / 8 * 4;
        var b: [48]u8 = undefined;
        h.feed(try std.fmt.bufPrint(&b, "\x1b_Ga=t,f=100,i={d},m=1;", .{id}));
        h.feed(data[0..half]);
        h.feed("\x1b\\\x1b_Gm=0;");
        h.feed(data[half..]);
        h.feed("\x1b\\");
        try std.testing.expect(heldBytes(t) <= cap);
    }
    try std.testing.expectEqual(@as(usize, 2), t.graphics.images.items.len);
    // Leaving the alternate screen gives its share back.
    h.feed("\x1bc\x1b[?1049h");
    h.feed(big);
    h.feed("\x1b[?1049l");
    try std.testing.expectEqual(@as(usize, 0), heldBytes(t));
}

test "APC strings and chunked transmissions are capped, and a huge buffer is not kept" {
    var h = try H.init(4, 10, 4);
    defer h.deinit();
    const t = h.term();
    try std.testing.expectEqual(gfx.APC_ACCUM_CAP, t.apc_cap);
    {
        const s = try transmitOpaque(1, 1024 * 1024);
        defer talloc.free(s);
        h.feed(s);
        try std.testing.expectEqual(@as(usize, 1024 * 1024), t.graphics.total_bytes);
        try std.testing.expect(t.apc_accum.capacity <= 256 * 1024);
    }
    t.apc_cap = 4096;
    h.feed("\x1b_Ga=t,f=100,i=2;");
    for (0..1024) |_| h.feed("AAAAAAAA"); // 8 KiB in one string
    try std.testing.expect(t.apc_accum.items.len <= 4096);
    h.feed("\x1b\\");
    try std.testing.expect(t.graphics.findImage(2) == null);
    h.feed("\x1b_Ga=t,f=100,i=3,m=1;AAAA\x1b\\");
    for (0..1024) |_| {
        h.feed("\x1b_Gm=1;AAAAAAAA\x1b\\"); // 8 KiB in chunks
        if (t.graphics_pending) |p| try std.testing.expect(p.data.items.len <= 4096);
    }
    h.feed("\x1b_Gm=0;AAAA\x1b\\");
    try std.testing.expect(t.graphics.findImage(3) == null);
}

test "freed ids are held once each, up to a cap, for a host that never collects them" {
    var h = try H.init(4, 10, 4);
    defer h.deinit();
    for (1..gfx.MAX_FREED + 200) |id| {
        const s = try transmitOpaque(@intCast(id), 1);
        defer talloc.free(s);
        h.feed(s);
        h.feed("\x1b_Ga=d\x1b\\");
    }
    try std.testing.expectEqual(gfx.MAX_FREED, h.term().graphics_freed.items.len);
}

test "raw pixels must cover the declared size; other media are not read" {
    var h = try H.init(4, 10, 4);
    defer h.deinit();
    const g = &h.term().graphics;
    const refused = [_][]const u8{
        "\x1b_Ga=t,f=32,i=1,s=100000,v=100000;AAAAAA==\x1b\\",
        "\x1b_Ga=t,f=32,i=1,s=4294967295,v=4294967295;AAAAAA==\x1b\\", // the product overflows
        "\x1b_Ga=t,f=32,i=1,s=0,v=1;AAAAAA==\x1b\\",
        "\x1b_Ga=t,f=32,i=1,s=1,v=2;AAAAAA==\x1b\\",
        "\x1b_Ga=t,f=24,i=1,s=2,v=1;AAAAAA==\x1b\\",
        "\x1b_Ga=t,f=24,i=1,s=1,v=1;AAA=\x1b\\",
        // Transmission media other than direct data name files or memory.
        "\x1b_Ga=t,t=f,f=100,i=1;AAAAAA==\x1b\\",
        "\x1b_Ga=t,t=t,f=100,i=1;AAAAAA==\x1b\\",
        "\x1b_Ga=t,t=s,f=100,i=1;AAAAAA==\x1b\\",
    };
    for (refused) |s| {
        h.feed(s);
        try std.testing.expectEqual(@as(usize, 0), g.images.items.len);
    }
    h.feed("\x1b_Ga=t,f=32,i=1,s=1,v=1;AAAAAA==\x1b\\"); // 4 bytes, one RGBA pixel
    h.feed("\x1b_Ga=t,f=24,i=2,s=1,v=1;AAAA\x1b\\"); // 3 bytes, one RGB pixel
    try std.testing.expectEqual(@as(usize, 2), g.images.items.len);
}

test "kitty chunks: m=1 continues until m=0, and a right-clipped image crops its source" {
    var h = try H.init(4, 10, 4);
    defer h.deinit();
    const t = h.term();
    // 4x1 RGBA pixels in three chunks, placed 4 cells wide at column 8 of 10.
    h.feed("\x1b[1;9H\x1b_Ga=T,f=32,i=1,s=4,v=1,c=4,r=1,m=1;AAAAAAAA\x1b\\");
    h.feed("\x1b_Gm=1;AAAAAAAA\x1b\\");
    try std.testing.expectEqual(@as(usize, 0), t.graphics.images.items.len);
    h.feed("\x1b_Gm=0;AAAAAA==\x1b\\");
    const img = t.graphics.findImage(1) orelse return error.NotStored;
    try std.testing.expectEqual(@as(usize, 16), img.bytes.len);
    const v = gfx.clip(t.graphics.placements.items[0], img, 0, 4, 10).?;
    try std.testing.expectEqual(@as(u16, 2), v.cell_w); // 2 of 4 cells fit
    try std.testing.expectEqual(@as(u32, 2), v.src_w); // so 2 of 4 pixels
}

test "a short image placed before a tall one still leaves first" {
    var h = try H.init(4, 10, 0); // no history: gone once off the top
    defer h.deinit();
    const g = &h.term().graphics;
    for ([_]struct { id: u32, rows: u32 }{ .{ .id = 1, .rows = 1 }, .{ .id = 2, .rows = 4 }, .{ .id = 3, .rows = 2 }, .{ .id = 4, .rows = 4 } }) |p| {
        const s = try transmitPlace(p.id, 2, 2, 2, p.rows, &PIXELS);
        defer talloc.free(s);
        h.feed(s);
    }
    h.feed("\x1b[4;1H\n");
    try std.testing.expect(g.findImage(1) == null and g.findImage(3) != null);
    h.feed("\n");
    try std.testing.expect(g.findImage(3) == null and g.findImage(2) != null);
    h.feed("\n\n");
    try std.testing.expectEqual(@as(usize, 0), g.images.items.len);
}
