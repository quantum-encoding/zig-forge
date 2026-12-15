//! The renderer property again, with zterm_plex's emulator as the terminal: an
//! implementation this program did not write, held to esctest and xterm's ctlseqs by its
//! own tier-1 anchors (`programs/zterm_plex/src/vt_tier1_anchors.zig`). Screens use only
//! ASCII and CJK Unified Ideographs, where zterm's width table and Unicode agree (zterm
//! drops combining marks and its emoji ranges are approximate, so those stay out), and
//! compare characters, widths, colors and the attributes both have.

const std = @import("std");
const zterm = @import("zterm_vt");
const ZParser = zterm.parser.Parser;
const core = @import("../core/core.zig");
const Renderer = @import("../render/renderer.zig").Renderer;

const Buffer = core.Buffer;
const Style = core.Style;
const Color = core.Color;

const pieces = [_][]const u8{ "a", "Z", " ", "  ", "-", "\u{4E2D}", "\u{6587}", "\u{5B57}", "ok", "#" };

fn randomStyle(r: std.Random) Style {
    const colors = [_]Color{ .default, .{ .ansi = 1 }, .{ .ansi = 12 }, .{ .palette = 244 }, .{ .rgb = .{ .r = 10, .g = 200, .b = 30 } } };
    var st = Style{ .fg = colors[r.uintLessThan(usize, colors.len)], .bg = colors[r.uintLessThan(usize, colors.len)] };
    st.attrs.bold = r.boolean();
    st.attrs.underline = r.uintLessThan(u8, 4) == 0;
    st.attrs.reverse = r.uintLessThan(u8, 4) == 0;
    if (r.boolean()) st = .{};
    return st;
}

fn randomScreen(allocator: std.mem.Allocator, r: std.Random, w: u16, h: u16) !Buffer {
    var buf = try Buffer.init(allocator, w, h);
    errdefer buf.deinit();
    var i: u8 = 0;
    const ops = r.uintAtMost(u8, 20);
    while (i < ops) : (i += 1) {
        var text: [64]u8 = undefined;
        var n: usize = 0;
        var k: usize = r.uintAtMost(usize, 10);
        while (k > 0) : (k -= 1) {
            const p = pieces[r.uintLessThan(usize, pieces.len)];
            if (n + p.len > text.len) break;
            @memcpy(text[n..][0..p.len], p);
            n += p.len;
        }
        _ = buf.writeStr(r.uintLessThan(u16, w), r.uintLessThan(u16, h), text[0..n], randomStyle(r));
    }
    return buf;
}

fn colorOf(c: zterm.terminal.CellColor) Color {
    return switch (c) {
        .default => .default,
        .indexed => |n| if (n < 16) Color{ .ansi = @intCast(n) } else Color{ .palette = n },
        .rgb => |v| Color{ .rgb = .{ .r = v.r, .g = v.g, .b = v.b } },
    };
}

fn expectSame(term: *zterm.Terminal, buf: *const Buffer, seed: u64) !void {
    var y: u16 = 0;
    while (y < buf.height) : (y += 1) {
        var x: u16 = 0;
        while (x < buf.width) : (x += 1) {
            const b = buf.get(x, y).?;
            const z = term.grid.getCellConst(y, x).*;
            const ok = switch (b.wide) {
                .wide_spacer => z.width == 0,
                .wide => z.width == 2 and z.char == b.char,
                .narrow => z.width == 1 and z.char == (if (b.char == 0) ' ' else b.char),
            } and (b.wide == .wide_spacer or (colorOf(z.fg).eql(b.style.fg) and colorOf(z.bg).eql(b.style.bg) and
                z.attrs.bold == b.style.attrs.bold and z.attrs.underline == b.style.attrs.underline and
                z.attrs.inverse == b.style.attrs.reverse));
            if (!ok) {
                std.debug.print("seed {d}: zterm differs at {d},{d}: zterm U+{X:0>4} width {d}, buffer U+{X:0>4} {s}\n", .{ seed, x, y, z.char, z.width, b.char, @tagName(b.wide) });
                return error.TestUnexpectedResult;
            }
        }
    }
}

fn feed(parser: *ZParser, term: *zterm.Terminal, bytes: []const u8) void {
    for (bytes) |b| zterm.parser.applyAction(term, parser.feed(b));
}

test "renderer property against zterm_plex's emulator (1000 random pairs, ASCII and CJK)" {
    const allocator = std.testing.allocator;
    var seed: u64 = 1;
    while (seed <= 1000) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed ^ 0x5eed);
        const r = prng.random();
        const w = 2 + r.uintLessThan(u16, 38);
        const h = 1 + r.uintLessThan(u16, 10);
        var a = try randomScreen(allocator, r, w, h);
        defer a.deinit();
        var b = try randomScreen(allocator, r, w, h);
        defer b.deinit();

        var term = try zterm.Terminal.init(allocator, h, w, 0);
        defer term.deinit();
        var parser = ZParser.init();
        var renderer = Renderer.init(allocator);
        defer renderer.deinit();

        feed(&parser, &term, try renderer.frame(&a));
        try expectSame(&term, &a, seed);
        feed(&parser, &term, try renderer.frame(&b));
        try expectSame(&term, &b, seed);
    }
}
