//! Test-only: assemble small TrueType fonts table by table, to reach the parser's error paths
//! and to give `kern` something to read (the bundled fonts have no `kern` table).

const std = @import("std");

pub const Table = struct { tag: *const [4]u8, bytes: []const u8 };

/// An sfnt with `tables` (any order), each 4-byte aligned, the directory sorted by tag.
pub fn sfnt(allocator: std.mem.Allocator, version: u32, tables: []const Table) ![]u8 {
    var sorted: [32]Table = undefined;
    @memcpy(sorted[0..tables.len], tables);
    std.mem.sort(Table, sorted[0..tables.len], {}, struct {
        fn lt(_: void, a: Table, b: Table) bool {
            return std.mem.order(u8, a.tag, b.tag) == .lt;
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try put32(&out, allocator, version);
    try put16(&out, allocator, @intCast(tables.len));
    try put16(&out, allocator, 0);
    try put16(&out, allocator, 0);
    try put16(&out, allocator, 0);
    var off: u32 = @intCast(12 + 16 * tables.len);
    for (sorted[0..tables.len]) |t| {
        try out.appendSlice(allocator, t.tag);
        try put32(&out, allocator, 0);
        try put32(&out, allocator, off);
        try put32(&out, allocator, @intCast(t.bytes.len));
        off += @intCast((t.bytes.len + 3) & ~@as(usize, 3));
    }
    for (sorted[0..tables.len]) |t| {
        try out.appendSlice(allocator, t.bytes);
        while (out.items.len % 4 != 0) try out.append(allocator, 0);
    }
    return out.toOwnedSlice(allocator);
}

pub fn put16(out: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .big);
    try out.appendSlice(allocator, &b);
}

pub fn put32(out: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .big);
    try out.appendSlice(allocator, &b);
}

pub fn puti16(out: *std.ArrayList(u8), allocator: std.mem.Allocator, v: i16) !void {
    try put16(out, allocator, @bitCast(v));
}

/// Glyph outlines for `Mini`: index 0 is empty (.notdef).
pub const Glyph = union(enum) {
    empty,
    /// Contours of on-curve points (font units).
    simple: []const []const [2]i16,
    /// Components: glyph index and x/y offset; `scale` in F2Dot14 when not 0x4000.
    compound: []const struct { glyph: u16, dx: i16, dy: i16, scale: i16 = 0x4000 },
    raw: []const u8,
};

pub const Options = struct {
    upm: u16 = 1000,
    glyphs: []const Glyph,
    advances: []const u16,
    /// cmap format 4 mappings (code point, glyph).
    map: []const [2]u16,
    /// (left, right, value) kerning pairs; empty: no `kern` table.
    kern: []const struct { u16, u16, i16 } = &.{},
    loca_long: bool = true,
    /// `numberOfHMetrics`; glyphs past it share the last advance. Default: one per glyph.
    hmetrics: ?u16 = null,
};

pub fn simpleGlyph(out: *std.ArrayList(u8), a: std.mem.Allocator, contours: []const []const [2]i16) !void {
    var n: usize = 0;
    for (contours) |c| n += c.len;
    try puti16(out, a, @intCast(contours.len));
    var x0: i16 = std.math.maxInt(i16);
    var y0: i16 = std.math.maxInt(i16);
    var x1: i16 = std.math.minInt(i16);
    var y1: i16 = std.math.minInt(i16);
    for (contours) |c| for (c) |p| {
        x0 = @min(x0, p[0]);
        y0 = @min(y0, p[1]);
        x1 = @max(x1, p[0]);
        y1 = @max(y1, p[1]);
    };
    for ([_]i16{ x0, y0, x1, y1 }) |v| try puti16(out, a, v);
    var end: usize = 0;
    for (contours) |c| {
        end += c.len;
        try put16(out, a, @intCast(end - 1));
    }
    try put16(out, a, 0); // no instructions
    for (0..n) |_| try out.append(a, 0x01); // on curve, 2-byte x and y
    var px: i16 = 0;
    for (contours) |c| for (c) |p| {
        try puti16(out, a, p[0] - px);
        px = p[0];
    };
    var py: i16 = 0;
    for (contours) |c| for (c) |p| {
        try puti16(out, a, p[1] - py);
        py = p[1];
    };
}

/// A complete small font.
pub fn mini(allocator: std.mem.Allocator, o: Options) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const n: u16 = @intCast(o.glyphs.len);

    var glyf: std.ArrayList(u8) = .empty;
    var loca: std.ArrayList(u8) = .empty;
    for (o.glyphs) |g| {
        if (o.loca_long) try put32(&loca, a, @intCast(glyf.items.len)) else try put16(&loca, a, @intCast(glyf.items.len / 2));
        switch (g) {
            .empty => {},
            .simple => |cs| try simpleGlyph(&glyf, a, cs),
            .raw => |r| try glyf.appendSlice(a, r),
            .compound => |comps| {
                try puti16(&glyf, a, -1);
                for (0..4) |_| try puti16(&glyf, a, 0);
                for (comps, 0..) |c, i| {
                    var flags: u16 = 0x0001 | 0x0002; // words, xy values
                    if (i + 1 < comps.len) flags |= 0x0020;
                    if (c.scale != 0x4000) flags |= 0x0008;
                    try put16(&glyf, a, flags);
                    try put16(&glyf, a, c.glyph);
                    try puti16(&glyf, a, c.dx);
                    try puti16(&glyf, a, c.dy);
                    if (c.scale != 0x4000) try puti16(&glyf, a, c.scale);
                }
            },
        }
        while (glyf.items.len % 2 != 0) try glyf.append(a, 0);
    }
    if (o.loca_long) try put32(&loca, a, @intCast(glyf.items.len)) else try put16(&loca, a, @intCast(glyf.items.len / 2));

    var head: std.ArrayList(u8) = .empty;
    try put32(&head, a, 0x00010000);
    try put32(&head, a, 0x00010000);
    try put32(&head, a, 0); // checksum adjustment
    try put32(&head, a, 0x5F0F3CF5);
    try put16(&head, a, 0); // flags
    try put16(&head, a, o.upm);
    for (0..16) |_| try head.append(a, 0); // created, modified
    for (0..4) |_| try puti16(&head, a, 0); // bbox
    try put16(&head, a, 0); // macStyle
    try put16(&head, a, 8); // lowestRecPPEM
    try puti16(&head, a, 2); // fontDirectionHint
    try puti16(&head, a, if (o.loca_long) 1 else 0);
    try puti16(&head, a, 0);

    var hhea: std.ArrayList(u8) = .empty;
    try put32(&hhea, a, 0x00010000);
    try puti16(&hhea, a, 800);
    try puti16(&hhea, a, -200);
    try puti16(&hhea, a, 0);
    for (0..12) |_| try put16(&hhea, a, 0);
    try put16(&hhea, a, o.hmetrics orelse n); // numberOfHMetrics

    var maxp: std.ArrayList(u8) = .empty;
    try put32(&maxp, a, 0x00005000);
    try put16(&maxp, a, n);

    var hmtx: std.ArrayList(u8) = .empty;
    for (o.advances, 0..) |adv, i| {
        if (i < (o.hmetrics orelse n)) {
            try put16(&hmtx, a, adv);
            try puti16(&hmtx, a, 0);
        } else {
            try puti16(&hmtx, a, @intCast(i)); // left side bearing only
        }
    }

    // cmap: one (3,1) format 4 subtable, one segment per mapping plus the 0xFFFF end.
    var cmap: std.ArrayList(u8) = .empty;
    const segs: u16 = @intCast(o.map.len + 1);
    try put16(&cmap, a, 0);
    try put16(&cmap, a, 1);
    try put16(&cmap, a, 3);
    try put16(&cmap, a, 1);
    try put32(&cmap, a, 12);
    try put16(&cmap, a, 4);
    try put16(&cmap, a, 16 + 8 * segs);
    try put16(&cmap, a, 0);
    try put16(&cmap, a, segs * 2);
    for (0..3) |_| try put16(&cmap, a, 0);
    for (o.map) |m| try put16(&cmap, a, m[0]);
    try put16(&cmap, a, 0xFFFF);
    try put16(&cmap, a, 0);
    for (o.map) |m| try put16(&cmap, a, m[0]);
    try put16(&cmap, a, 0xFFFF);
    for (o.map) |m| try put16(&cmap, a, m[1] -% m[0]);
    try put16(&cmap, a, 1);
    for (0..segs) |_| try put16(&cmap, a, 0);

    var tables: [10]Table = undefined;
    var nt: usize = 0;
    tables[nt] = .{ .tag = "head", .bytes = head.items };
    nt += 1;
    tables[nt] = .{ .tag = "hhea", .bytes = hhea.items };
    nt += 1;
    tables[nt] = .{ .tag = "maxp", .bytes = maxp.items };
    nt += 1;
    tables[nt] = .{ .tag = "hmtx", .bytes = hmtx.items };
    nt += 1;
    tables[nt] = .{ .tag = "loca", .bytes = loca.items };
    nt += 1;
    tables[nt] = .{ .tag = "glyf", .bytes = glyf.items };
    nt += 1;
    tables[nt] = .{ .tag = "cmap", .bytes = cmap.items };
    nt += 1;
    if (o.kern.len != 0) {
        var kern: std.ArrayList(u8) = .empty;
        try put16(&kern, a, 0);
        try put16(&kern, a, 1);
        try put16(&kern, a, 0);
        try put16(&kern, a, @intCast(14 + 6 * o.kern.len));
        try put16(&kern, a, 0x0001); // horizontal, format 0
        try put16(&kern, a, @intCast(o.kern.len));
        for (0..3) |_| try put16(&kern, a, 0);
        for (o.kern) |k| {
            try put16(&kern, a, k[0]);
            try put16(&kern, a, k[1]);
            try puti16(&kern, a, k[2]);
        }
        tables[nt] = .{ .tag = "kern", .bytes = kern.items };
        nt += 1;
    }
    return sfnt(allocator, 0x00010000, tables[0..nt]);
}
