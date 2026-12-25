//! One round of shaping with a damaged font, from a seed.
const std = @import("std");
const shape = @import("zig_shape");

const layout_tables = [_]*const [4]u8{ "GSUB", "GSUB", "GSUB", "GPOS", "GPOS", "GPOS", "GDEF", "cmap", "kern", "hmtx", "hhea", "loca", "glyf", "maxp", "head", "HVAR", "fvar", "avar", "vmtx", "VORG" };

/// Offset and length of a table in an undamaged font.
fn tableOf(font: []const u8, tag: *const [4]u8) ?[2]usize {
    if (font.len < 12) return null;
    const n = std.mem.readInt(u16, font[4..6], .big);
    for (0..n) |i| {
        const rec = 12 + i * 16;
        if (rec + 16 > font.len) return null;
        if (!std.mem.eql(u8, font[rec..][0..4], tag)) continue;
        const off = std.mem.readInt(u32, font[rec + 8 ..][0..4], .big);
        const len = std.mem.readInt(u32, font[rec + 12 ..][0..4], .big);
        if (off > font.len or len > font.len - off) return null;
        return .{ off, len };
    }
    return null;
}

fn damage(r: std.Random, b: []u8, donor: []const u8) []u8 {
    const words = [_]u16{ 0, 1, 2, 3, 4, 6, 8, 0x10, 0x7FFF, 0x8000, 0xFFFE, 0xFFFF };
    for (0..r.uintLessThan(usize, 12)) |_| {
        const tag = layout_tables[r.uintLessThan(usize, layout_tables.len)];
        const t = tableOf(b, tag) orelse continue;
        if (t[1] < 4) continue;
        // Headers matter most: half the time stay near the start.
        const at = t[0] + if (r.boolean()) r.uintLessThan(usize, @min(t[1], 256)) else r.uintLessThan(usize, t[1]);
        switch (r.uintLessThan(u8, 6)) {
            0, 1 => b[at] = r.int(u8),
            2, 3 => if (at + 2 <= b.len) std.mem.writeInt(u16, b[at & ~@as(usize, 1) ..][0..2], words[r.uintLessThan(usize, words.len)], .big),
            4 => {
                // An offset back to somewhere else in the table: shared and cyclic structures.
                if (at + 2 <= b.len) std.mem.writeInt(u16, b[at & ~@as(usize, 1) ..][0..2], @intCast(r.uintLessThan(usize, @min(t[1], 65536))), .big);
            },
            else => {
                const d = tableOf(donor, tag) orelse continue;
                const n = @min(t[1], d[1], r.uintLessThan(usize, 512));
                @memcpy(b[t[0]..][0..n], donor[d[0]..][0..n]);
            },
        }
    }
    if (r.uintLessThan(u8, 16) == 0) {
        const n = @max(1, std.mem.readInt(u16, b[4..6], .big));
        const rec = 12 + r.uintLessThan(usize, n) * 16 + 8;
        if (rec + 8 <= b.len) b[rec + r.uintLessThan(usize, 8)] = r.int(u8);
    }
    return if (r.uintLessThan(u8, 24) == 0) b[0..r.uintLessThan(usize, b.len)] else b;
}

const interesting = [_]u32{ 0x20, 0xA0, 0x34F, 0x200C, 0x200D, 0x25CC, 0x2060, 0x2044, 0xFE0F, 0x180B, 0x2011, 0x2003, 0x302E, 0x1100, 0x1161, 0x11A8, 0xAC00, 0x1F1E6, 0x1F468, 0x1F3FB, 0xE33, 0x651, 0x644, 0x627, 0x94D, 0x930, 0x93F, 0x17D2, 0x179A, 0x1039, 0x110000, 0xFFFFFFFF, 0xD800 };

pub fn case(gpa: std.mem.Allocator, seed: u64, fonts: []const []const u8) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const original = fonts[r.uintLessThan(usize, fonts.len)];
    const copy = try gpa.dupe(u8, original);
    defer gpa.free(copy);
    // A script the font is made for, most of the time: take one of its characters' scripts.
    const intact = shape.Face.init(original, 0) catch return;
    var known: [64]u32 = undefined;
    var n: usize = 0;
    var script: shape.Script = .zyyy;
    for (0..4000) |_| {
        const cp = if (r.boolean()) r.uintLessThan(u32, 0x3000) else r.uintLessThan(u32, 0x20000);
        if (intact.cmap.glyph(cp) == null) continue;
        const s = shape.script.of(cp);
        if (s != .zyyy and s != .zinh and s != .latn) script = s;
        known[n] = cp;
        n += 1;
        if (n == known.len) break;
    }
    if (r.uintLessThan(u8, 8) == 0) script = @fromBackingInt(@intCast(r.uintLessThan(u8, 170)));
    try shapeWith(gpa, r, damage(r, copy, fonts[r.uintLessThan(usize, fonts.len)]), script, known[0..n]);
}

pub fn shapeWith(gpa: std.mem.Allocator, r: std.Random, bytes: []const u8, script: shape.Script, known: []const u32) !void {
    const face = shape.Face.init(bytes, 0) catch return;
    var font: shape.Font = .init(&face);
    if (r.uintLessThan(u8, 4) == 0) {
        font.x_scale = r.int(i32);
        font.y_scale = r.int(i32);
    }
    if (r.uintLessThan(u8, 4) == 0) {
        font.x_ppem = r.uintLessThan(u16, 40);
        font.y_ppem = r.uintLessThan(u16, 40);
    }
    var coords: [4]i32 = undefined;
    for (&coords) |*c| c.* = r.intRangeAtMost(i32, -65536, 65536);
    if (r.uintLessThan(u8, 4) == 0) font.coords = &coords;
    var axes: [8]i32 = undefined;
    _ = shape.variations.normalize(face.table(shape.tag("fvar")), face.table(shape.tag("avar")), &.{.{ .tag = shape.tag("wght"), .value = 700 }}, &axes);

    const directions = [_]shape.Direction{ .ltr, .rtl, .ltr, .rtl, .ttb, .btt };
    const features = [_]shape.Feature{
        .{ .tag = shape.tag("salt"), .value = r.uintLessThan(u32, 300) },
        .{ .tag = shape.tag("liga"), .value = 0, .start = 1, .end = 3 },
        .{ .tag = shape.tag("vkrn") },
        .{ .tag = r.int(u32), .value = r.int(u32) },
    };
    var plan: shape.Plan = try .init(gpa, &face, .{
        .script = script,
        .direction = directions[r.uintLessThan(usize, directions.len)],
        .language = if (r.boolean()) "" else "ur-x-hbot-55524420",
    }, features[0..r.uintAtMost(usize, features.len)], font.coords);
    defer plan.deinit();
    var b: shape.Buffer = .init(gpa);
    defer b.deinit();
    for (0..3) |_| {
        b.clear();
        const len = if (r.uintLessThan(u8, 10) == 0) r.uintLessThan(u32, 400) else r.uintLessThan(u32, 24);
        for (0..len) |i| {
            const cp = if (known.len > 0 and r.uintLessThan(u8, 5) != 0) known[r.uintLessThan(usize, known.len)] else interesting[r.uintLessThan(usize, interesting.len)];
            try b.add(cp, if (r.uintLessThan(u8, 20) == 0) r.int(u32) else @intCast(i));
        }
        b.cluster_level = @fromBackingInt(r.int(u2));
        b.options = @bitCast(r.int(u8) & 0x7F);
        b.invisible = if (r.boolean()) null else r.int(u16);
        shape.shape(&plan, &font, &b) catch |e| switch (e) {
            error.TooComplex => {},
            error.OutOfMemory => return e,
        };
        if (b.text().len != b.positions().len) return error.Mismatch;
    }
}
