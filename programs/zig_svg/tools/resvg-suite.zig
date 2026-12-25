//! Draws the SVG files of resvg's test suite as its own tests do, 300 pixels wide, and compares
//! with the pictures beside them.
//!
//! usage: resvg-suite TESTS [SHARD/OF]
//!        resvg-suite TESTS sheet OUT.png NAME...
//!
//! One line per file: name, pixels that differ, largest difference, or the error, and whether
//! that was expected (testdata/differences.txt). Files that the documents name are put into them
//! as `data:` URLs first. A sheet shows resvg's picture
//! and ours side by side.

const std = @import("std");
const zi = @import("zig_image");
const svg = @import("zig_svg");
const compare = svg.compare;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const keep = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(keep);
    if (argv.len < 2) return error.Usage;
    var dir = try Dir.cwd().openDir(io, argv[1], .{ .iterate = true });
    defer dir.close(io);
    var fonts_dir = try dir.openDir(io, "../fonts", .{ .iterate = true });
    defer fonts_dir.close(io);
    const fonts = try compare.fontsIn(io, keep, fonts_dir);
    if (argv.len > 4 and std.mem.eql(u8, argv[2], "sheet")) return sheet(io, gpa, keep, dir, &fonts, argv[3], argv[4..]);
    var shard: usize = 0;
    var of: usize = 1;
    if (argv.len > 2) {
        const slash = std.mem.indexOfScalar(u8, argv[2], '/') orelse return error.Usage;
        shard = try std.fmt.parseInt(usize, argv[2][0..slash], 10);
        of = try std.fmt.parseInt(usize, argv[2][slash + 1 ..], 10);
    }
    var names: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(keep);
    while (try walker.next(io)) |e| {
        if (e.kind == .file and std.mem.endsWith(u8, e.path, ".svg")) try names.append(keep, try keep.dupe(u8, e.path[0 .. e.path.len - 4]));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var buffer: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buffer);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var wrong: usize = 0;
    for (names.items, 0..) |name, i| {
        if (i % of != shard) continue;
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const source = try load(io, a, dir, name);
        const wanted = dir.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}.png", .{name}), a, .limited(1 << 26)) catch {
            try w.interface.print("{s}\t-\tno picture\n", .{name});
            continue;
        };
        const why = expected(name, source);
        var same = false;
        if (compare.run(gpa, source, wanted, &fonts)) |r| {
            same = r.different <= compare.allowed;
            try w.interface.print("{s}\t{d}\t{d}\t", .{ name, r.different, r.largest });
        } else |e| try w.interface.print("{s}\t-\t{t}\t", .{ name, e });
        const verdict = if (same) (if (why == .listed) "STALE" else "same") else if (why == .none) "DIFFERENT" else @tagName(why);
        if (std.ascii.isUpper(verdict[0])) wrong += 1;
        try w.interface.print("{s}\n", .{verdict});
    }
    try w.interface.flush();
    if (wrong > 0) std.process.exit(1);
}

const Why = enum { none, listed, filter };

/// `filter` marks what is not drawn yet.
fn expected(name: []const u8, source: []const u8) Why {
    var lines = std.mem.tokenizeScalar(u8, svg.compare.differences, '\n');
    while (lines.next()) |l| if (std.mem.eql(u8, l, name)) return .listed;
    if (std.mem.startsWith(u8, name, "filters/") or std.mem.indexOf(u8, source, "<filter") != null) return .filter;
    return .none;
}

fn load(io: std.Io, a: Allocator, dir: Dir, name: []const u8) ![]const u8 {
    const source = try dir.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}.svg", .{name}), a, .limited(1 << 26));
    var out: std.ArrayList(u8) = .empty;
    var rest = source;
    while (std.mem.indexOf(u8, rest, "href=\"")) |at| {
        const from = at + "href=\"".len;
        const len = std.mem.indexOfScalar(u8, rest[from..], '"') orelse break;
        const to = rest[from..][0..len];
        try out.appendSlice(a, rest[0..from]);
        rest = rest[from + len ..];
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ std.fs.path.dirname(name) orelse ".", to });
        const bytes = if (std.mem.startsWith(u8, to, "../../../resources/")) dir.readFileAlloc(io, path, a, .limited(1 << 26)) catch null else null;
        if (bytes) |b| {
            try out.appendSlice(a, "data:;base64,");
            const e = std.base64.standard.Encoder;
            _ = e.encode(try out.addManyAsSlice(a, e.calcSize(b.len)), b);
        } else try out.appendSlice(a, to);
    }
    try out.appendSlice(a, rest);
    return out.items;
}

fn sheet(io: std.Io, gpa: Allocator, a: Allocator, dir: Dir, fonts: *const svg.Fonts, out: []const u8, names: []const [:0]const u8) !void {
    const across = 4;
    const cell = 200;
    const w = across * (2 * cell + 10);
    const h = ((names.len + across - 1) / across) * (cell + 10);
    var image: zi.Image = .{ .width = w, .height = @intCast(h), .pixels = try a.alloc(u8, w * h * 4) };
    @memset(image.pixels, 200);
    for (names, 0..) |name, i| {
        const left = (i % across) * (2 * cell + 10);
        const top = (i / across) * (cell + 10);
        const png = dir.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}.png", .{name}), a, .limited(1 << 26)) catch null;
        if (png) |p| place(&image, try zi.decode(a, p, .{}), left, top, cell);
        const mine = compare.drawn(a, try load(io, a, dir, name), fonts) catch continue;
        place(&image, try svg.toImage(a, mine), left + cell + 2, top, cell);
    }
    const f = try Dir.cwd().createFile(io, out, .{});
    defer f.close(io);
    var buffer: [4096]u8 = undefined;
    var fw = f.writer(io, &buffer);
    try zi.encode.png(gpa, &fw.interface, image, .{});
    try fw.interface.flush();
}

fn place(to: *zi.Image, from: zi.Image, left: usize, top: usize, cell: usize) void {
    const longest = @max(from.width, from.height);
    for (0..cell) |y| for (0..cell) |x| {
        const sx = x * longest / cell;
        const sy = y * longest / cell;
        if (sx >= from.width or sy >= from.height) continue;
        const p = from.pixels[(sy * from.width + sx) * 4 ..][0..4];
        const q = to.pixels[((top + y) * to.width + left + x) * 4 ..][0..4];
        for (q[0..3], p[0..3]) |*o, c| o.* = @intCast((@as(u32, c) * p[3] + 255 * @as(u32, 255 - p[3])) / 255);
        q[3] = 255;
    };
}
