//! Measuring a drawing against another renderer's picture of the same file, for tests and tools.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const zi = @import("zig_image");
const root = @import("root.zig");

/// How far a premultiplied channel may be from the reference before the pixel counts as
/// different. Renderers estimate how much of a pixel an edge covers in different ways.
pub const tolerance = 40;

/// Most different pixels in a picture that counts as the same: 0.1 % of 300 x 300.
pub const allowed = 90;

/// Names of the tests that are allowed to differ, and why.
pub const differences = @embedFile("differences");

/// The general families of resvg's tests.
pub const families: root.Fonts = .{ .serif = "Noto Serif", .@"sans-serif" = "Noto Sans", .cursive = "Yellowtail", .fantasy = "Sedgwick Ave Display", .monospace = "Noto Mono" };

/// The TrueType files of a folder, in the order of their names. `a` is an arena.
pub fn fontsIn(io: std.Io, a: Allocator, dir: std.Io.Dir) !root.Fonts {
    var f = families;
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| if (std.mem.endsWith(u8, e.name, ".ttf")) try names.append(a, try a.dupe(u8, e.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    // One without outlines is no use here, and resvg's have one.
    for (names.items) |n| f.add(a, try dir.readFileAlloc(io, n, a, .limited(1 << 26))) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    return f;
}

pub const Result = struct { different: usize = 0, largest: u8 = 0 };

/// The file at 300 pixels across, with the settings of resvg's tests.
pub fn drawn(gpa: Allocator, source: []const u8, fonts: ?*const root.Fonts) !zr.Surface {
    var s: root.Svg = try .parse(gpa, source, .{ .font_size = 12, .fonts = fonts });
    defer s.deinit(gpa);
    const w = @ceil(s.width);
    const h = @ceil(s.height);
    var surface: zr.Surface = try .init(gpa, 300, @intFromFloat(@max(1, @ceil(300 * h / w))));
    errdefer surface.deinit(gpa);
    try s.draw(gpa, surface, .{});
    return surface;
}

pub fn run(gpa: Allocator, source: []const u8, png: []const u8, fonts: ?*const root.Fonts) !Result {
    var got = try drawn(gpa, source, fonts);
    defer got.deinit(gpa);
    // As stored: resvg writes no colour profile.
    var want = try zi.decode(gpa, png, .{ .to_srgb = false });
    defer want.deinit(gpa);
    if (want.width != got.width or want.height != got.height) return error.WrongSize;
    var r: Result = .{};
    for (got.pixels, 0..) |p, i| {
        const q = want.pixels[i * 4 ..][0..4];
        const w: [4]u8 = @bitCast(zr.color.premultiply(q[0], q[1], q[2], q[3]));
        const g: [4]u8 = @bitCast(p);
        var worst: u8 = 0;
        for (w, g) |a, b| worst = @max(worst, if (a > b) a - b else b - a);
        r.largest = @max(r.largest, worst);
        r.different += @intFromBool(worst > tolerance);
    }
    return r;
}
