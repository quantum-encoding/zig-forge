//! The desktop's own icons, drawn as shapes at any size in the colours of the theme.

const std = @import("std");
const zr = @import("zraster");
const Theme = @import("theme.zig").Theme;
const Pixel = zr.Pixel;
const Point = zr.path.Point;
const Place = zr.path.Place;

pub const Icon = enum { zigix, terminal, files, monitor, settings, notes, window };

/// The icon of one of the desktop's own programs, by what it calls itself to the compositor.
pub fn ofProgram(name: []const u8) ?Icon {
    const known = .{
        .{ "terminal", .terminal }, .{ "files", .files },       .{ "text", .notes },           .{ "monitor", .monitor },
        .{ "settings", .settings }, .{ "zdemo-notes", .notes }, .{ "zdemo-counter", .window },
    };
    inline for (known) |k| if (std.mem.eql(u8, name, k[0])) return k[1];
    return null;
}

/// The Z, in a box of 800 by 742: two hooks, and between them a slanted frame.
const z_box: Point = .{ 800, 742 };
const z = [_][]const Point{
    &.{ .{ 0, 0 }, .{ 453, 0 }, .{ 413, 61 }, .{ 111, 61 }, .{ 171, 158 }, .{ 338, 158 }, .{ 299, 221 }, .{ 137, 221 } },
    &.{ .{ 528, 0 }, .{ 800, 0 }, .{ 272, 742 }, .{ 0, 742 } },
    // Round the other way: the hole.
    &.{ .{ 561, 61 }, .{ 115, 681 }, .{ 240, 681 }, .{ 685, 61 } },
    &.{ .{ 502, 521 }, .{ 666, 521 }, .{ 800, 742 }, .{ 348, 742 }, .{ 388, 681 }, .{ 693, 681 }, .{ 634, 584 }, .{ 462, 584 } },
};

/// Its mark alone, as wide as `width`, from (`x`, `y`) in device pixels.
pub fn mark(cv: zr.Canvas, x: f32, y: f32, width: f32, ink: Pixel) void {
    cv.polygons(&z, .{ .x = x, .y = y, .scale = width / z_box[0] }, ink);
}

/// Lines in a box of 18 by 18.
const pulse = [_]Point{ .{ 1.5, 9 }, .{ 5, 9 }, .{ 7, 4 }, .{ 10.5, 14 }, .{ 12.5, 9 }, .{ 16.5, 9 } };
const spokes = [_][2]Point{ .{ .{ 9, 7 }, .{ 9, 2.5 } }, .{ .{ 10.7, 10 }, .{ 14.7, 12.3 } }, .{ .{ 7.3, 10 }, .{ 3.3, 12.3 } } };

/// Large, on a tile of its own, in the square of `size` device pixels from (`x`, `y`): for the bar.
pub fn tile(cv: zr.Canvas, icon: Icon, x: f32, y: f32, size: f32, t: *const Theme) void {
    const c = t.icons;
    // Everything below is for a square of 36.
    const u = size / 36;
    const in = struct {
        fn f(x0: f32, y0: f32, k: f32, side: f32) Place {
            // A box of 18 as wide as `side`, in the middle.
            const off = (36 - side) / 2 * k;
            return .{ .x = x0 + off, .y = y0 + off, .scale = side / 18 * k };
        }
    }.f;
    switch (icon) {
        .zigix => {
            ground(cv, x, y, size, u, c.menu, c.menu);
            mark(cv, x + 6.5 * u, y + (36 - 23 * z_box[1] / z_box[0]) / 2 * u, 23 * u, c.menu_ink);
        },
        .terminal => {
            ground(cv, x, y, size, u, c.tile, c.tile_edge);
            const at = in(x, y, u, 22);
            cv.stroke(&.{ .{ 3.5, 5 }, .{ 7, 8 }, .{ 3.5, 11 } }, at, 1.5, c.ink);
            cv.stroke(&.{ .{ 9, 12 }, .{ 13, 12 } }, at, 1.5, c.ink);
        },
        .files => folder(cv, x - u, y - u, size + 2 * u, c),
        .monitor => {
            ground(cv, x, y, size, u, c.tile, c.tile_edge);
            cv.stroke(&pulse, in(x, y, u, 24), 1.5, c.line);
        },
        .settings => {
            ground(cv, x, y, size, u, c.gear, c.tile_edge);
            wheel(cv, in(x, y, u, 26), 1.5, c.gear_ink);
        },
        .notes => {
            ground(cv, x, y, size, u, c.paper, c.tile_edge);
            const at = in(x, y, u, 24);
            for ([_]f32{ 5, 9 }) |line| cv.stroke(&.{ .{ 3, line }, .{ 15, line } }, at, 1.5, c.paper_ink);
            cv.stroke(&.{ .{ 3, 13 }, .{ 10, 13 } }, at, 1.5, c.paper_ink);
        },
        .window => {
            ground(cv, x, y, size, u, c.tile, c.tile_edge);
            pane(cv, in(x, y, u, 22), c.ink);
        },
    }
}

/// Small, in lines of `ink`, in the square of `size` device pixels: for a title and a button.
pub fn small(cv: zr.Canvas, icon: Icon, x: f32, y: f32, size: f32, ink: Pixel, t: *const Theme) void {
    const at: Place = .{ .x = x, .y = y, .scale = size / 18 };
    const s = at.scale;
    switch (icon) {
        .zigix => mark(cv, x + s, y + (18 - 16 * z_box[1] / z_box[0]) / 2 * s, 16 * s, ink),
        .terminal => {
            cv.border(.{ .x = x + 0.75 * s, .y = y + 1.75 * s, .w = 16.5 * s, .h = 14.5 * s }, 2.75 * s, 1.5 * s, ink);
            cv.stroke(&.{ .{ 4.5, 6.5 }, .{ 7, 8.8 }, .{ 4.5, 11.1 } }, at, 1.5, ink);
            cv.stroke(&.{ .{ 8.5, 12 }, .{ 12.5, 12 } }, at, 1.5, ink);
        },
        .files => folder(cv, x, y, size, t.icons),
        // By the window's ground, and not by the dark tile.
        .monitor => cv.stroke(&pulse, at, 1.6, t.accent),
        .settings => wheel(cv, at, 1.5, ink),
        .notes => {
            cv.border(.{ .x = x + 2.25 * s, .y = y + 1.25 * s, .w = 13.5 * s, .h = 15.5 * s }, 2 * s, 1.5 * s, ink);
            for ([_]f32{ 5.5, 9 }) |line| cv.stroke(&.{ .{ 5.5, line }, .{ 12.5, line } }, at, 1.3, ink);
            cv.stroke(&.{ .{ 5.5, 12.5 }, .{ 9.5, 12.5 } }, at, 1.3, ink);
        },
        .window => pane(cv, at, ink),
    }
}

fn ground(cv: zr.Canvas, x: f32, y: f32, size: f32, u: f32, fill: Pixel, edge: Pixel) void {
    const r: zr.RectF = .{ .x = x, .y = y, .w = size, .h = size };
    cv.roundedRect(r, 8 * u, fill);
    if (edge != fill) cv.border(r, 8 * u, 1.5 * u, edge);
}

/// A tab behind, and the front over it, drawn for a box of 48.
fn folder(cv: zr.Canvas, x: f32, y: f32, size: f32, c: Theme.Icons) void {
    const s = size / 48;
    const r = struct {
        fn f(x0: f32, y0: f32, k: f32, a: f32, b: f32, w: f32, h: f32) zr.RectF {
            return .{ .x = x0 + a * k, .y = y0 + b * k, .w = w * k, .h = h * k };
        }
    }.f;
    const back = [_]Point{ .{ 3, 10 }, .{ 4, 7.8 }, .{ 6, 7 }, .{ 17, 7 }, .{ 22, 12 }, .{ 42, 12 }, .{ 44.2, 13 }, .{ 45, 15 }, .{ 45, 30 }, .{ 3, 30 } };
    cv.polygons(&.{&back}, .{ .x = x, .y = y, .scale = s }, c.folder_back);
    cv.roundedRect(r(x, y, s, 3, 17, 42, 25), 3 * s, c.folder);
}

fn wheel(cv: zr.Canvas, at: Place, width: f32, ink: Pixel) void {
    for ([_]f32{ 6.5, 2 }) |radius| {
        const out = radius + width / 2;
        cv.border(.{ .x = at.x + (9 - out) * at.scale, .y = at.y + (9 - out) * at.scale, .w = 2 * out * at.scale, .h = 2 * out * at.scale }, out * at.scale, width * at.scale, ink);
    }
    for (spokes) |p| cv.stroke(&p, at, width, ink);
}

fn pane(cv: zr.Canvas, at: Place, ink: Pixel) void {
    const s = at.scale;
    cv.border(.{ .x = at.x + 1.25 * s, .y = at.y + 2.25 * s, .w = 15.5 * s, .h = 13.5 * s }, 2.5 * s, 1.5 * s, ink);
    cv.stroke(&.{ .{ 2.5, 6.5 }, .{ 15.5, 6.5 } }, at, 1.5, ink);
}

const testing = std.testing;

test "icons: each draws something in its square and nothing outside, at every size, in parts as at once" {
    const theme = try Theme.standard(testing.allocator);
    for (std.enums.values(Icon)) |icon| for ([_]bool{ true, false }) |large| for ([_]f32{ 14, 18, 24, 36, 72 }) |size| {
        var whole = try zr.Surface.init(testing.allocator, 90, 90);
        defer whole.deinit(testing.allocator);
        var parts = try zr.Surface.init(testing.allocator, 90, 90);
        defer parts.deinit(testing.allocator);
        const draw = struct {
            fn f(s: zr.Surface, clip: zr.Rect, i: Icon, l: bool, k: f32, t: *const Theme) void {
                const cv = zr.Canvas.init(s).clipped(clip);
                if (l) tile(cv, i, 8, 8, k, t) else small(cv, i, 8, 8, k, t.ink, t);
            }
        }.f;
        draw(whole, whole.bounds(), icon, large, size, &theme);
        for ([_]zr.Rect{ zr.Rect.init(0, 0, 21, 90), zr.Rect.init(21, 0, 69, 17), zr.Rect.init(21, 17, 69, 73) }) |c| draw(parts, c, icon, large, size, &theme);
        try testing.expect(whole.eql(parts));
        var some: usize = 0;
        const end: usize = @intFromFloat(8 + size);
        for (0..90) |y| for (0..90) |x| if (whole.get(@intCast(x), @intCast(y)) != 0) {
            some += 1;
            // A folder stands out a little from the other tiles' square.
            try testing.expect(x + 2 >= 8 and y + 2 >= 8 and x < end + 2 and y < end + 2);
        };
        try testing.expect(some > 20);
    };
}

test "icons: the desktop's programs have theirs, and others none" {
    try testing.expectEqual(@as(?Icon, .files), ofProgram("files"));
    try testing.expectEqual(@as(?Icon, .notes), ofProgram("zdemo-notes"));
    try testing.expectEqual(@as(?Icon, null), ofProgram("filesystem"));
    try testing.expectEqual(@as(?Icon, null), ofProgram(""));
}
