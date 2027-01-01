//! The start screen: the Zigix Z in the colours of the system's boot picture, drawn with
//! half blocks (two pixels to a cell), until the conversation has its first entry.

const std = @import("std");
const core = @import("../core/core.zig");
const width = @import("../core/width.zig");
const view = @import("view.zig");
const z_mark = @import("z_mark");

const Buffer = core.Buffer;
const Style = core.Style;

pub const name = "zigix_agent";

pub const Art = enum {
    /// The name and the line alone.
    none,
    ascii,
    /// Half blocks in the terminal's own colours.
    blocks,
    /// The boot picture: background, glow and antialiased edges in 24-bit colour.
    scene,
};

pub const Env = struct {
    term: []const u8 = "",
    colorterm: []const u8 = "",
    no_color: []const u8 = "",
    /// The first of LC_ALL, LC_CTYPE and LANG that is not empty.
    locale: []const u8 = "",
};

/// What the terminal described by `e` can show.
pub fn artFor(e: Env) Art {
    const eq = std.mem.eql;
    if (eq(u8, e.term, "linux") or eq(u8, e.term, "dumb")) return .ascii;
    if (e.locale.len > 0 and std.ascii.findIgnoreCase(e.locale, "utf-8") == null and std.ascii.findIgnoreCase(e.locale, "utf8") == null) return .ascii;
    if (e.no_color.len > 0) return .blocks;
    return if (eq(u8, e.colorterm, "truecolor") or eq(u8, e.colorterm, "24bit")) .scene else .blocks;
}

const Rgb = [3]f32;

fn rgb(comptime v: u24) Rgb {
    return .{ @floatFromInt(v >> 16), @floatFromInt(v >> 8 & 255), @floatFromInt(v & 255) };
}

const white = rgb(0xFFFFFF);
const glow_ink = rgb(0x78BEFF);
const bar_from = rgb(0x7FD0FB);
const bar_to = rgb(0xC3ECFD);
const text_ink = rgb(0x9FB4CC);
const rings = [_]struct { f32, Rgb }{ .{ 0, rgb(0x1A2C44) }, .{ 0.34, rgb(0x111D33) }, .{ 0.68, rgb(0x0B1222) }, .{ 1, rgb(0x080C18) } };
/// Of 255, where the glow is strongest.
const glow_most = 140.0 / 255.0;

fn mix(a: Rgb, b: Rgb, t: f32) Rgb {
    var out: Rgb = undefined;
    for (&out, a, b) |*o, x, y| o.* = x + (y - x) * t;
    return out;
}

fn color(c: Rgb) core.Color {
    return core.Color.fromRgb(@round(c[0]), @round(c[1]), @round(c[2]));
}

/// The background at `d` of the way from the middle to a corner.
fn ring(d: f32) Rgb {
    for (rings[0 .. rings.len - 1], rings[1..]) |a, b| {
        if (d <= b[0]) return mix(a[1], b[1], (d - a[0]) / (b[0] - a[0]));
    }
    return rings[rings.len - 1][1];
}

/// Widths of the Z in columns, and the screen each needs.
const sizes = [_]struct { cols: u16, min_w: u16, min_h: u16 }{
    .{ .cols = 32, .min_w = 110, .min_h = 34 },
    .{ .cols = 24, .min_w = 32, .min_h = 17 },
    .{ .cols = 16, .min_w = 20, .min_h = 13 },
};
const max_side = 32 + 2 * 8;

/// The Z at one width: how much of each pixel it covers, and its glow, with a margin.
const Shape = struct {
    cols: u16 = 0,
    rows: u16 = 0,
    margin: u16 = 0,
    cover: [max_side][max_side]f32 = undefined,
    glow: [max_side][max_side]f32 = undefined,

    fn make(self: *Shape, cols: u16) void {
        const k = z_mark.box[0] / @as(f32, @floatFromInt(cols));
        const rows: u16 = @round(z_mark.box[1] / k);
        const ky = z_mark.box[1] / @as(f32, @floatFromInt(rows));
        self.cols = cols;
        self.rows = rows;
        self.margin = cols / 4;
        self.cover = @splat(@splat(0));
        const n = 4;
        for (0..rows) |y| for (0..cols) |x| {
            var hits: f32 = 0;
            for (0..n) |j| for (0..n) |i| {
                const px = (@as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(i)) + 0.5) / n) * k;
                const py = (@as(f32, @floatFromInt(y)) + (@as(f32, @floatFromInt(j)) + 0.5) / n) * ky;
                if (inside(px, py)) hits += 1;
            };
            self.cover[y + self.margin][x + self.margin] = hits / (n * n);
        };
        // A Gaussian blur, one way and then the other.
        const sigma = @as(f32, @floatFromInt(cols)) * 14.0 / 168.0;
        var weight: [max_side]f32 = undefined;
        var sum: f32 = 0;
        const reach = self.margin;
        for (0..reach + 1) |i| {
            const d = @as(f32, @floatFromInt(i)) / sigma;
            weight[i] = @exp(-d * d / 2);
            sum += if (i == 0) weight[i] else 2 * weight[i];
        }
        const h = rows + 2 * self.margin;
        const w = cols + 2 * self.margin;
        var half: [max_side][max_side]f32 = @splat(@splat(0));
        for (0..h) |y| for (0..w) |x| {
            for (x -| reach..@min(w, x + reach + 1)) |i| half[y][x] += self.cover[y][i] * weight[if (i > x) i - x else x - i] / sum;
        };
        self.glow = @splat(@splat(0));
        for (0..h) |y| for (0..w) |x| {
            for (y -| reach..@min(h, y + reach + 1)) |i| self.glow[y][x] += half[i][x] * weight[if (i > y) i - y else y - i] / sum;
        };
    }

    fn at(self: *const Shape, grid: *const [max_side][max_side]f32, x: i32, y: i32) f32 {
        const gx = x + self.margin;
        const gy = y + self.margin;
        if (gx < 0 or gy < 0 or gx >= self.cols + 2 * self.margin or gy >= self.rows + 2 * self.margin) return 0;
        return grid[@intCast(gy)][@intCast(gx)];
    }
};

/// Whether the Z covers a point of its box (non-zero winding).
fn inside(x: f32, y: f32) bool {
    var wind: i32 = 0;
    for (z_mark.shape) |p| for (p, 0..) |a, i| {
        const b = p[(i + 1) % p.len];
        if ((a[1] <= y) == (b[1] <= y)) continue;
        if (a[0] + (y - a[1]) * (b[0] - a[0]) / (b[1] - a[1]) > x) wind += if (b[1] > a[1]) 1 else -1;
    };
    return wind != 0;
}

pub const Splash = struct {
    art: Art = .none,
    /// Under the name: the model and where it is.
    line: []const u8 = "",
    /// Since the start; the light crosses the Z in the first `sweep_ms`.
    now_ms: u64 = sweep_ms,
    shape: Shape = .{},

    pub const sweep_ms = 700;
    pub const frame_ms = 33;

    /// How soon the next frame differs, if it does.
    pub fn next(self: *const Splash) ?u32 {
        return if (self.art == .scene and self.now_ms < sweep_ms) frame_ms else null;
    }

    /// Paint the first `h` rows of `buf`.
    pub fn draw(self: *Splash, buf: *Buffer, h: u16) void {
        const W = buf.width;
        const size = for (sizes) |s| {
            if (W >= s.min_w and h >= s.min_h) break s;
        } else return self.drawText(buf, 0, 0, false);
        if (self.art == .none) return self.drawText(buf, 0, 0, false);
        if (self.shape.cols != size.cols) self.shape.make(size.cols);
        const z_rows = (self.shape.rows + 1) / 2;
        // The Z, a space, the name, the bar, a space, the line.
        const top = (h - (z_rows + 5)) / 2;
        const left = (W - size.cols) / 2;
        switch (self.art) {
            .none => unreachable,
            .scene => self.drawScene(buf, h, left, top),
            .blocks, .ascii => for (0..z_rows) |r| for (0..size.cols) |c| {
                const x: i32 = @intCast(c);
                const y: i32 = @intCast(r * 2);
                const upper = self.shape.at(&self.shape.cover, x, y);
                const lower = self.shape.at(&self.shape.cover, x, y + 1);
                const ch: u21 = if (self.art == .ascii)
                    (if (upper + lower >= 1) '#' else ' ')
                else if (upper >= 0.5) (if (lower >= 0.5) 0x2588 else 0x2580) else if (lower >= 0.5) 0x2584 else ' ';
                if (ch != ' ') buf.setChar(left + @as(u16, @intCast(c)), top + @as(u16, @intCast(r)), ch, view.theme.bold);
            },
        }
        self.drawText(buf, top + z_rows + 1, size.cols, true);
    }

    /// How far the light has come at a pixel of the Z, 0 to 1. It starts at the upper left.
    fn lit(self: *const Splash, x: i32, y: i32) f32 {
        const t = @as(f32, @floatFromInt(@min(self.now_ms, sweep_ms))) / sweep_ms;
        const along = @as(f32, @floatFromInt(x + y)) / @as(f32, @floatFromInt(self.shape.cols + self.shape.rows));
        return std.math.clamp((t * 1.4 - along) / 0.4, 0, 1);
    }

    fn drawScene(self: *Splash, buf: *Buffer, h: u16, left: u16, top: u16) void {
        for (0..h) |r| for (0..buf.width) |c| {
            var px: [2]Rgb = undefined;
            for (&px, 0..) |*p, half| {
                const y: i32 = @intCast(r * 2 + half);
                const mid_x = @as(f32, @floatFromInt(buf.width)) / 2;
                const mid_y: f32 = @floatFromInt(h);
                const dx = (@as(f32, @floatFromInt(c)) + 0.5 - mid_x) / mid_x;
                const dy = (@as(f32, @floatFromInt(y)) + 0.5 - mid_y) / mid_y;
                const x = @as(i32, @intCast(c)) - left;
                const zy = y - 2 * @as(i32, top);
                const light = self.lit(x, zy);
                p.* = mix(ring(@sqrt((dx * dx + dy * dy) / 2)), glow_ink, self.shape.at(&self.shape.glow, x, zy) * glow_most * light);
                p.* = mix(p.*, mix(bar_from, white, light), self.shape.at(&self.shape.cover, x, zy) * (0.2 + 0.8 * light));
            }
            const fg = color(px[0]);
            const bg = color(px[1]);
            const flat = fg.eql(bg);
            buf.setChar(@intCast(c), @intCast(r), if (flat) ' ' else 0x2580, .{ .fg = if (flat) .default else fg, .bg = bg });
        };
    }

    fn drawText(self: *const Splash, buf: *Buffer, y: u16, cols: u16, centred: bool) void {
        if (self.art == .none and self.line.len == 0) return;
        const scene = self.art == .scene and centred;
        put(buf, y, name, if (scene) .{ .fg = color(white), .attrs = .{ .bold = true } } else view.theme.bold, centred, scene);
        if (centred) {
            const left = (buf.width - cols) / 2;
            for (0..cols) |i| {
                const x = left + @as(u16, @intCast(i));
                const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(cols));
                const ch: u21 = if (self.art == .ascii) '-' else 0x2500;
                const ink = mix(bar_from, bar_to, t);
                const style: Style = if (scene) .{ .fg = color(ink), .bg = ground(buf, x, y + 1) } else view.theme.dim;
                buf.setChar(x, y + 1, ch, style);
            }
        }
        put(buf, y + @as(u16, if (centred) 3 else 1), self.line, if (scene) .{ .fg = color(text_ink) } else view.theme.dim, centred, scene);
    }

    fn put(buf: *Buffer, y: u16, text: []const u8, style: Style, centred: bool, scene: bool) void {
        const w = width.stringWidth(text);
        const x: u16 = if (centred and w < buf.width) @intCast((buf.width - w) / 2) else 0;
        var under: [512]core.Color = undefined;
        const n = @min(buf.width - x, @min(w, under.len));
        if (scene) for (0..n) |i| {
            under[i] = ground(buf, x + @as(u16, @intCast(i)), y);
        };
        _ = view.writeClipped(buf, x, y, text, style, buf.width);
        if (scene) for (0..n) |i| {
            if (buf.getMut(x + @as(u16, @intCast(i)), y)) |c| c.style.bg = under[i];
        };
    }

    fn ground(buf: *const Buffer, x: u16, y: u16) core.Color {
        return if (buf.get(x, y)) |c| c.style.bg else .default;
    }
};

test "the art follows what the terminal says of itself" {
    const t = std.testing;
    try t.expectEqual(Art.scene, artFor(.{ .term = "xterm-256color", .colorterm = "truecolor", .locale = "en_GB.UTF-8" }));
    try t.expectEqual(Art.scene, artFor(.{ .term = "xterm-256color", .colorterm = "24bit" }));
    try t.expectEqual(Art.blocks, artFor(.{ .term = "xterm-256color" }));
    try t.expectEqual(Art.blocks, artFor(.{ .term = "xterm-256color", .colorterm = "truecolor", .no_color = "1" }));
    try t.expectEqual(Art.ascii, artFor(.{ .term = "linux", .colorterm = "truecolor" }));
    try t.expectEqual(Art.ascii, artFor(.{ .term = "xterm-256color", .colorterm = "truecolor", .locale = "C" }));
}

test "the Z has its hooks, its frame and its hole" {
    for ([_][2]f32{ .{ 200, 30 }, .{ 760, 30 }, .{ 40, 720 }, .{ 700, 720 }, .{ 540, 560 } }) |p| try std.testing.expect(inside(p[0], p[1]));
    for ([_][2]f32{ .{ 400, 371 }, .{ 490, 30 }, .{ 300, 110 }, .{ 20, 300 }, .{ 790, 600 } }) |p| try std.testing.expect(!inside(p[0], p[1]));
}

test "the scene ends in white on dark blue, and then stands still" {
    const a = std.testing.allocator;
    var buf = try Buffer.init(a, 80, 21);
    defer buf.deinit();
    var s: Splash = .{ .art = .scene, .line = "m at h", .now_ms = 0 };
    s.draw(&buf, 21);
    const first = try buf.clone();
    defer a.free(first.cells);
    try std.testing.expectEqual(@as(?u32, Splash.frame_ms), s.next());
    s.now_ms = Splash.sweep_ms;
    s.draw(&buf, 21);
    try std.testing.expectEqual(@as(?u32, null), s.next());
    var full: usize = 0;
    var changed: usize = 0;
    for (buf.cells, first.cells) |c, f| {
        if (c.style.bg.eql(core.Color.fromRgb(255, 255, 255))) full += 1;
        if (!c.style.bg.eql(f.style.bg)) changed += 1;
    }
    try std.testing.expect(full > 30 and changed > 100);
    // A corner, far from the glow.
    try std.testing.expect(buf.get(0, 0).?.style.bg.rgb.b < 0x20);
}

test "no size of screen is out of bounds" {
    const a = std.testing.allocator;
    for ([_]Art{ .none, .ascii, .blocks, .scene }) |art| {
        var s: Splash = .{ .art = art, .line = "a-model-with-a-long-name at https://a-long-host.example.com" };
        for ([_][2]u16{ .{ 1, 1 }, .{ 19, 40 }, .{ 20, 13 }, .{ 31, 17 }, .{ 32, 17 }, .{ 80, 12 }, .{ 110, 34 }, .{ 300, 90 }, .{ 700, 40 } }) |d| {
            var buf = try Buffer.init(a, d[0], d[1]);
            defer buf.deinit();
            s.draw(&buf, d[1]);
        }
    }
}
