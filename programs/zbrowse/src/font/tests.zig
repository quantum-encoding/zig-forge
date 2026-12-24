//! Web fonts against what fontTools reads from the same files, and damaged ones.

const std = @import("std");
const zfont = @import("zfont");
const webfont = @import("webfont.zig");
const testing = std.testing;

fn read(a: std.mem.Allocator, name: []const u8) ![]u8 {
    var buf: [200]u8 = undefined;
    return std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fmt.bufPrint(&buf, "testdata/webfonts/{s}", .{name}), a, .limited(8 << 20));
}

/// Largest difference allowed in bounds, and in sums for each point.
fn compare(file: []const u8, weight: u16, slack: f32) !void {
    const gpa = testing.allocator;
    const bytes = try read(gpa, file);
    defer gpa.free(bytes);
    var buf: [200]u8 = undefined;
    const want = try read(gpa, try std.fmt.bufPrint(&buf, "{s}@{d}.txt", .{ file, weight }));
    defer gpa.free(want);
    const ttf = try webfont.convert(gpa, bytes, if (weight == 0) 400 else @floatFromInt(weight));
    defer gpa.free(ttf);
    const font = try zfont.truetype.Font.init(ttf);
    var o = try zfont.truetype.Outline.init(gpa);
    defer o.deinit(gpa);
    var lines = std.mem.tokenizeScalar(u8, want, '\n');
    var g: u16 = 0;
    var off: usize = 0;
    while (lines.next()) |l| : (g += 1) {
        var it = std.mem.tokenizeScalar(u8, l, ' ');
        var v: [9]f32 = undefined;
        for (&v) |*x| x.* = try std.fmt.parseFloat(f32, it.next().?);
        o.clear();
        try font.outline(g, &o);
        const p = o.pointSlice();
        var sum: [2]f32 = .{ 0, 0 };
        var on: f32 = 0;
        for (p) |q| {
            sum[0] += q.x;
            sum[1] += q.y;
            on += @floatFromInt(@intFromBool(q.on));
        }
        const b = o.bounds() orelse [4]f32{ 0, 0, 0, 0 };
        const n: f32 = @floatFromInt(p.len);
        const near = struct {
            fn f(x: f32, y: f32, d: f32) bool {
                return @abs(x - y) <= d + 0.01;
            }
        }.f;
        const ok = near(@floatFromInt(font.advance(g)), v[0], slack) and n == v[1] and on == v[8] and
            near(sum[0], v[2], 1 + slack * n) and near(sum[1], v[3], 1 + slack * n) and
            near(b[0], v[4], slack) and near(b[1], v[5], slack) and near(b[2], v[6], slack) and near(b[3], v[7], slack);
        if (!ok) {
            off += 1;
            if (off < 6) std.debug.print("{s}@{d} glyph {d}: want {any} got {d} {d} {d} {d} {any}\n", .{ file, weight, g, v, font.advance(g), n, sum[0], sum[1], b });
        }
    }
    std.debug.print("{s} at {d}: {d} glyphs, {d} wrong\n", .{ file, weight, g, off });
    try testing.expectEqual(font.num_glyphs, g);
    try testing.expectEqual(@as(usize, 0), off);
}

test "WOFF2 and WOFF outlines and advances agree with fontTools" {
    try compare("lora-latin-400-normal.woff2", 0, 0);
    try compare("lora-latin-400-normal.woff", 0, 0);
    try compare("inter-latin-wght-normal.woff2", 0, 0);
}

test "a variable font at other weights agrees with fontTools" {
    try compare("inter-latin-wght-normal.woff2", 700, 0);
    try compare("inter-latin-wght-normal.woff2", 250, 0);
    const bytes = try read(testing.allocator, "inter-latin-wght-normal.woff2");
    defer testing.allocator.free(bytes);
    try testing.expectEqual([2]f32{ 100, 900 }, (try webfont.weights(testing.allocator, bytes)).?);
}

test "a WOFF table cut off anywhere, or with a wrong checksum, is refused" {
    const gpa = testing.allocator;
    const good = try read(gpa, "lora-latin-400-normal.woff");
    defer gpa.free(good);
    const bad = try gpa.dupe(u8, good);
    defer gpa.free(bad);
    var checked: usize = 0;
    for (0..std.mem.readInt(u16, good[12..14], .big)) |i| {
        const entry = 44 + 20 * i;
        const at = std.mem.readInt(u32, good[entry + 4 ..][0..4], .big);
        const size = std.mem.readInt(u32, good[entry + 8 ..][0..4], .big);
        if (size == std.mem.readInt(u32, good[entry + 12 ..][0..4], .big)) continue;
        checked += 1;
        bad[at + size - 1] ^= 1;
        try testing.expectError(error.BadFont, webfont.convert(gpa, bad, 400));
        bad[at + size - 1] ^= 1;
        var n: u32 = 0;
        while (n < size) : (n += 1 + size / 60) {
            std.mem.writeInt(u32, bad[entry + 8 ..][0..4], n, .big);
            try testing.expectError(error.BadFont, webfont.convert(gpa, bad, 400));
        }
        std.mem.writeInt(u32, bad[entry + 8 ..][0..4], size, .big);
    }
    try testing.expect(checked > 5);
    gpa.free(try webfont.convert(gpa, bad, 400));
}

test "damaged web fonts are refused or read" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(11);
    const r = prng.random();
    var o = try zfont.truetype.Outline.init(gpa);
    defer o.deinit(gpa);
    for ([_][]const u8{ "lora-latin-400-normal.woff2", "lora-latin-400-normal.woff", "inter-latin-wght-normal.woff2" }) |name| {
        const good = try read(gpa, name);
        defer gpa.free(good);
        // Damage before packing reaches further than damage after, so do both.
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const plain = try webfont.unpacked(arena_state.allocator(), good);
        for (0..250) |k| {
            const from = if (k % 5 == 0) good else plain;
            const bad = try gpa.dupe(u8, from[0..if (r.uintLessThan(u8, 5) == 0) r.uintLessThan(usize, from.len) else from.len]);
            defer gpa.free(bad);
            for (0..r.uintLessThan(usize, 6) + 1) |_| if (bad.len > 0) {
                const at = r.uintLessThan(usize, if (r.boolean()) @min(bad.len, 2000) else bad.len);
                if (r.boolean()) bad[at] = r.int(u8) else bad[at] ^= @as(u8, 1) << r.int(u3);
            };
            const ttf = webfont.convert(gpa, bad, 650) catch continue;
            defer gpa.free(ttf);
            const font = zfont.truetype.Font.init(ttf) catch continue;
            for (0..@min(font.num_glyphs, 300)) |g| {
                o.clear();
                font.outline(@intCast(g), &o) catch {};
                _ = font.advance(@intCast(g));
            }
        }
    }
}
