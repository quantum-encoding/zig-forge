//! SVG pictures against the reference images of the resvg project, which other people drew and
//! checked, and damaged SVG through the same path.

const std = @import("std");
const zr = @import("zraster");
const core = @import("zbrowse_core");
const decode = core.decode;
const path = core.path;
const text = core.text;
const svg = core.svg;
const testing = std.testing;
const options = @import("build_options");

/// Read `sub` from the test data.
fn read(a: std.mem.Allocator, sub: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, sub, a, .limited(16 << 20));
}

const root = "testdata/resvg";

fn far(a: zr.Pixel, b: zr.Pixel) bool {
    // Curves flattened and edges softened in another way differ a little along outlines.
    const limit = 48;
    for ([_]u5{ 24, 16, 8, 0 }) |s| {
        const x: i32 = @intCast((a >> s) & 255);
        const y: i32 = @intCast((b >> s) & 255);
        if (@abs(x - y) > limit) return true;
    }
    return false;
}

test "SVG against resvg's reference pictures" {
    const T = struct {
        fn run(failed: *?anyerror) void {
            all() catch |e| {
                failed.* = e;
            };
        }
        fn all() !void {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            const gpa = testing.allocator;
            const fonts = try text.Fonts.init(gpa);
            defer fonts.deinit();
            var raster: path.Raster = .{};
            defer raster.deinit(gpa);
            var embedded: svg.Embedded = .{};
            defer embedded.deinit(gpa);
            // One name a line: pictures known to differ, each group under the reason.
            var known: std.StringHashMapUnmanaged(bool) = .empty;
            var lines = std.mem.tokenizeScalar(u8, try read(a, root ++ "/known.txt"), '\n');
            while (lines.next()) |l| if (l[0] != '#') try known.put(a, l, false);

            var dir = try std.Io.Dir.cwd().openDir(testing.io, root, .{ .iterate = true });
            defer dir.close(testing.io);
            var names: std.ArrayList([]const u8) = .empty;
            var walker = try dir.walk(a);
            while (try walker.next(testing.io)) |e| {
                if (e.kind == .file and std.mem.endsWith(u8, e.path, ".svg")) try names.append(a, try a.dupe(u8, e.path[0 .. e.path.len - 4]));
            }
            std.mem.sort([]const u8, names.items, {}, struct {
                fn less(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.less);
            var bad: usize = 0;
            var wrong: usize = 0;
            var stale: usize = 0;
            for (names.items) |name| {
                const ok = try agrees(gpa, name, fonts, &raster, &embedded);
                const expected = !known.contains(name);
                if (!ok) bad += 1;
                if (ok == expected) continue;
                if (ok) stale += 1 else wrong += 1;
                std.debug.print("{s} {s}\n", .{ if (ok) "NOW-RIGHT" else "WRONG", name });
            }
            std.debug.print("resvg pictures: {d} compared, {d} right, {d} known to differ\n", .{ names.items.len, names.items.len - bad, known.count() });
            if (names.items.len < 900) return error.PicturesMissing;
            if (wrong + stale > 0) return error.PicturesDiffer;
        }

        fn agrees(gpa: std.mem.Allocator, name: []const u8, fonts: *text.Fonts, raster: *path.Raster, embedded: *svg.Embedded) !bool {
            var buf: [400]u8 = undefined;
            const source = try read(gpa, try std.fmt.bufPrint(&buf, root ++ "/{s}.svg", .{name}));
            defer gpa.free(source);
            const png = try read(gpa, try std.fmt.bufPrint(&buf, root ++ "/{s}.png", .{name}));
            defer gpa.free(png);
            var want = try decode.decode(gpa, png);
            defer want.deinit(gpa);
            var img = decode.decode(gpa, source) catch return false;
            defer img.deinit(gpa);
            const v = img.vector orelse return false;
            defer embedded.clear(gpa);
            var got = try v.draw(gpa, fonts, raster, embedded, want.surface.width, want.surface.height);
            defer got.deinit(gpa);
            var off: usize = 0;
            for (got.pixels, want.surface.pixels) |x, y| off += @intFromBool(far(x, y));
            return off * 200 < got.pixels.len;
        }
    };
    var failed: ?anyerror = null;
    const t = try std.Thread.spawn(.{ .stack_size = 256 << 20 }, T.run, .{&failed});
    t.join();
    if (failed) |e| return e;
}

const scraps = [_][]const u8{
    "<g>",                 "</g>",               "<use href='#a'/>",     "<use href='#b' width='1e9'/>",             "<svg viewBox='0 0 1e-9 1e9'>", "<symbol id='a'><use href='#b'/></symbol>",
    "<g id='b'><use href='#a'/><use href='#a'/></g>", " d='M0 0L1e38 1e38A1 1 0 1 1 9e9 0z'", " transform='matrix(1e9 1 1 1e-9 9 9)'", " transform='rotate(45) scale(0)'",
    " stroke='red' stroke-width='1e9'", " stroke-dasharray='1e-9 1e-9'", " stroke='url(#p)' stroke-dasharray='0 1'", " fill='url(#p)'", " mask='url(#m)'", " clip-path='url(#c)'",
    "<pattern id='p' width='1e-6' height='1e-6'><use href='#a'/></pattern>", "<pattern id='p' width='1' height='1e9' patternTransform='skewX(89.9)'><rect width='9' height='9' fill='url(#p)'/></pattern>",
    "<mask id='m'><rect width='1e9' height='1e9' mask='url(#m)'/></mask>", "<clipPath id='c' clip-path='url(#c)'><text>x</text></clipPath>", " filter='url(#f)'", " style='filter:blur(1e9px);opacity:.5'",
    "<style>*{opacity:.9;mix-blend-mode:hue}</style>", "<style>*{marker:url(#k)}</style>", "<marker id='k' markerWidth='1e9'><path d='M0 0 9 9'/></marker>", "<text font-size='1e9'>MMMM</text>",
    "<image width='99' height='99' href='data:image/svg+xml,<svg xmlns=\"http://www.w3.org/2000/svg\"><rect width=\"9\" height=\"9\"/></svg>'/>", "<image width='1e9' height='1' href='data:image/gif;base64,R0lGODlhAQABAAAAACw='/>",
    "<linearGradient id='p' href='#p'/>", "<radialGradient id='p' r='1e-9' fx='9'><stop offset='9'/><stop offset='-9'/></radialGradient>", "<!DOCTYPE svg [<!ENTITY a \"&a;&a;\">]>", "&a;", "\x00", "]]>",
};

test "damaged SVG is drawn or refused, within its limits" {
    const T = struct {
        fn run(failed: *?anyerror) void {
            all() catch |e| {
                failed.* = e;
            };
        }
        fn all() !void {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            const gpa = testing.allocator;
            const fonts = try text.Fonts.init(gpa);
            defer fonts.deinit();
            var raster: path.Raster = .{};
            defer raster.deinit(gpa);
            var embedded: svg.Embedded = .{};
            defer embedded.deinit(gpa);
            var dir = try std.Io.Dir.cwd().openDir(testing.io, root, .{ .iterate = true });
            defer dir.close(testing.io);
            var files: std.ArrayList([]const u8) = .empty;
            var walker = try dir.walk(a);
            while (try walker.next(testing.io)) |e| {
                if (e.kind == .file and std.mem.endsWith(u8, e.path, ".svg")) try files.append(a, try dir.readFileAlloc(testing.io, e.path, a, .limited(1 << 20)));
            }
            var prng = std.Random.DefaultPrng.init(options.seed);
            const r = prng.random();
            var slowest: i96 = 0;
            for (0..options.rounds * 4) |round| {
                var bad: std.ArrayList(u8) = .empty;
                defer bad.deinit(gpa);
                try bad.appendSlice(gpa, files.items[r.uintLessThan(usize, files.items.len)]);
                for (0..r.uintLessThan(usize, 8) + 1) |_| {
                    const at = r.uintLessThan(usize, bad.items.len);
                    switch (r.uintLessThan(u8, 5)) {
                        0 => bad.items[at] = r.int(u8),
                        // After a tag's name or a space, where attributes and elements may stand.
                        1, 2 => {
                            const place = std.mem.indexOfScalarPos(u8, bad.items, at, if (r.boolean()) ' ' else '>') orelse at;
                            try bad.insertSlice(gpa, @min(bad.items.len, place + @intFromBool(bad.items[place] == '>')), scraps[r.uintLessThan(usize, scraps.len)]);
                        },
                        3 => bad.replaceRangeAssumeCapacity(at, @min(bad.items.len - at, r.uintLessThan(usize, 30)), ""),
                        else => {
                            const piece = try gpa.dupe(u8, bad.items[at..][0..@min(bad.items.len - at, r.uintLessThan(usize, 200))]);
                            defer gpa.free(piece);
                            for (0..r.uintLessThan(usize, 20)) |_| try bad.insertSlice(gpa, at, piece);
                        },
                    }
                    if (bad.items.len < 10) break;
                }
                const start = std.Io.Timestamp.now(testing.io, .awake);
                var img = decode.decode(gpa, bad.items) catch continue;
                defer img.deinit(gpa);
                const v = img.vector orelse continue;
                var got = try v.draw(gpa, fonts, &raster, &embedded, 1 + r.uintLessThan(u32, 300), 1 + r.uintLessThan(u32, 300));
                got.deinit(gpa);
                embedded.clear(gpa);
                const took = start.durationTo(std.Io.Timestamp.now(testing.io, .awake)).nanoseconds;
                slowest = @max(slowest, took);
                if (took > 15 * std.time.ns_per_s) {
                    std.debug.print("round {d} took {d} ms:\n{s}\n", .{ round, @divTrunc(took, std.time.ns_per_ms), bad.items[0..@min(bad.items.len, 3000)] });
                    return error.TooSlow;
                }
            }
            std.debug.print("damaged SVG: {d} rounds, slowest {d} ms\n", .{ options.rounds * 4, @divTrunc(slowest, std.time.ns_per_ms) });
        }
    };
    var failed: ?anyerror = null;
    const t = try std.Thread.spawn(.{ .stack_size = 64 << 20 }, T.run, .{&failed});
    t.join();
    if (failed) |e| return e;
}
