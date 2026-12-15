//! Renderer property: for random pairs of screens A and B, the bytes the renderer emits for
//! A applied to a blank terminal give exactly A, and the bytes it then emits for B applied
//! on top give exactly B: every character, combining mark, width and style, with no
//! autowrap, no scroll and nothing the terminal does not understand. A third, unchanged
//! frame is zero bytes. Screens differ in size now and then, which is a terminal resize.

const std = @import("std");
const core = @import("../core/core.zig");
const Renderer = @import("../render/renderer.zig").Renderer;
const Vt = @import("vt.zig").Vt;

const Buffer = core.Buffer;
const Cell = core.Cell;
const Style = core.Style;
const Color = core.Color;

/// Text pieces the screens are made of: ASCII, CJK and Hangul (wide), emoji that are wide
/// and one that is not (U+1F321 is EAW N), fullwidth and halfwidth forms, combining marks.
const pieces = [_][]const u8{
    "a",         "Z",          " ",        "  ",       "-",         "\u{4E2D}", "\u{6587}",
    "\u{1F600}", "\u{1F300}",  "\u{1F321}", "e\u{301}", "x\u{308}\u{323}", "\u{FF71}", "\u{FF01}",
    "\u{D55C}",  "\u{26A0}",   "\u{3000}", "ok",       "\u{2014}",
};

fn randomStyle(r: std.Random) Style {
    const colors = [_]Color{ .default, .{ .ansi = 1 }, .{ .ansi = 12 }, .{ .palette = 244 }, .{ .rgb = .{ .r = 10, .g = 200, .b = 30 } } };
    var st = Style{ .fg = colors[r.uintLessThan(usize, colors.len)], .bg = colors[r.uintLessThan(usize, colors.len)] };
    if (r.uintLessThan(u8, 3) == 0) st.attrs = core.Attrs.fromU8(r.int(u8));
    if (r.uintLessThan(u8, 2) == 0) st = .{};
    return st;
}

fn randomText(r: std.Random, buf: []u8) []const u8 {
    var n: usize = 0;
    const count = r.uintAtMost(usize, 12);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const p = pieces[r.uintLessThan(usize, pieces.len)];
        if (n + p.len > buf.len) break;
        @memcpy(buf[n..][0..p.len], p);
        n += p.len;
    }
    return buf[0..n];
}

var last_op: u8 = 0;

fn randomScreen(allocator: std.mem.Allocator, r: std.Random, w: u16, h: u16) !Buffer {
    var buf = try Buffer.init(allocator, w, h);
    errdefer buf.deinit();
    const ops = r.uintAtMost(u8, 24);
    var i: u8 = 0;
    var text_buf: [128]u8 = undefined;
    while (i < ops) : (i += 1) {
        const x = r.uintLessThan(u16, w);
        const y = r.uintLessThan(u16, h);
        const op = r.uintLessThan(u8, 10);
        last_op = op;
        switch (op) {
            0...6 => _ = buf.writeStr(x, y, randomText(r, &text_buf), randomStyle(r)),
            7 => buf.fill(.{ .x = x, .y = y, .width = r.uintAtMost(u16, w), .height = r.uintAtMost(u16, h) }, Cell.styled(' ', randomStyle(r))),
            8 => buf.set(x, y, .{ .char = 0x4E2D, .wide = .wide, .style = randomStyle(r) }),
            else => buf.set(x, y, Cell.styled('#', randomStyle(r))),
        }
        if (!buf.pairsAreWhole()) {
            std.debug.print("buffer pair invariant broken by op #{d} kind {d} at {d},{d}\n", .{ i, last_op, x, y });
            return error.TestUnexpectedResult;
        }
    }
    return buf;
}

fn expectScreen(vt: *const Vt, buf: *const Buffer, seed: u64, which: []const u8) !void {
    if (vt.errors.items.len != 0) {
        std.debug.print("seed {d} frame {s}: terminal errors:\n{s}", .{ seed, which, vt.errors.items });
        return error.TestUnexpectedResult;
    }
    if (vt.wraps != 0 or vt.scrolls != 0) {
        std.debug.print("seed {d} frame {s}: {d} wraps, {d} scrolls\n", .{ seed, which, vt.wraps, vt.scrolls });
        return error.TestUnexpectedResult;
    }
    if (vt.diff(buf)) |at| {
        const v = vt.at(at.x, at.y);
        const b = buf.get(at.x, at.y) orelse Cell{};
        std.debug.print("seed {d} frame {s}: screen differs at {d},{d}: terminal U+{X:0>4} {s} marks {X} {X} fg {any} bg {any} attrs {x}; buffer U+{X:0>4} {s} marks {X} {X} fg {any} bg {any} attrs {x}\n", .{
            seed,                 which,                  at.x,        at.y,
            v.char,               @tagName(v.wide),       v.marks[0],  v.marks[1],
            v.style.fg,           v.style.bg,             v.style.attrs.toU8(),
            b.char,               @tagName(b.wide),       b.marks[0],  b.marks[1],
            b.style.fg,           b.style.bg,             b.style.attrs.toU8(),
        });
        var x: u16 = at.x -| 3;
        while (x < @min(at.x + 2, buf.width)) : (x += 1) {
            const vv = vt.at(x, at.y);
            const bb = buf.get(x, at.y).?;
            std.debug.print("  x={d}: vt U+{X:0>4} {s} | buf U+{X:0>4} {s}\n", .{ x, vv.char, @tagName(vv.wide), bb.char, @tagName(bb.wide) });
        }
        return error.TestUnexpectedResult;
    }
}

pub fn checkPair(allocator: std.mem.Allocator, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const w = 1 + r.uintLessThan(u16, 40);
    const h = 1 + r.uintLessThan(u16, 10);
    var a = try randomScreen(allocator, r, w, h);
    defer a.deinit();
    const resize = r.uintLessThan(u8, 8) == 0;
    const w2 = if (resize) 1 + r.uintLessThan(u16, 40) else w;
    const h2 = if (resize) 1 + r.uintLessThan(u16, 10) else h;
    var b = if (r.uintLessThan(u8, 4) == 0 and !resize) try a.clone() else try randomScreen(allocator, r, w2, h2);
    defer b.deinit();
    // Small edits on a copy of A are the common case for a live UI.
    if (!resize and r.boolean()) {
        b.deinit();
        b = try a.clone();
        var text_buf: [64]u8 = undefined;
        var k: u8 = 0;
        while (k < 3) : (k += 1) _ = b.writeStr(r.uintLessThan(u16, w), r.uintLessThan(u16, h), randomText(r, &text_buf), randomStyle(r));
    }

    var renderer = Renderer.init(allocator);
    defer renderer.deinit();
    renderer.sync_output = r.boolean();
    renderer.true_color = true;
    var vt = try Vt.init(allocator, w, h);
    defer vt.deinit();

    const ca = core.Position{ .x = r.uintLessThan(u16, w), .y = r.uintLessThan(u16, h) };
    renderer.setCursor(if (r.boolean()) ca else null);
    vt.feed(try renderer.frame(&a));
    try expectScreen(&vt, &a, seed, "A");

    if (resize) {
        try vt.resize(w2, h2);
        try renderer.handleResize(w2, h2);
    }
    const cb = core.Position{ .x = r.uintLessThan(u16, w2), .y = r.uintLessThan(u16, h2) };
    const show_b = r.boolean();
    renderer.setCursor(if (show_b) cb else null);
    vt.feed(try renderer.frame(&b));
    try expectScreen(&vt, &b, seed, "B");
    if (show_b) {
        if (!vt.cursor_visible or vt.cx != cb.x or vt.cy != cb.y or vt.pending_wrap) {
            std.debug.print("seed {d}: cursor {d},{d} visible={} want {d},{d}\n", .{ seed, vt.cx, vt.cy, vt.cursor_visible, cb.x, cb.y });
            return error.TestUnexpectedResult;
        }
    } else if (vt.cursor_visible) {
        std.debug.print("seed {d}: cursor should be hidden\n", .{seed});
        return error.TestUnexpectedResult;
    }
    const again = try renderer.frame(&b);
    if (again.len != 0) {
        std.debug.print("seed {d}: unchanged frame wrote {d} bytes\n", .{ seed, again.len });
        return error.TestUnexpectedResult;
    }
}

test "renderer property: the emitted diff turns screen A into exactly screen B (3000 random pairs)" {
    var seed: u64 = 1;
    while (seed <= 3000) : (seed += 1) try checkPair(std.testing.allocator, seed);
}
