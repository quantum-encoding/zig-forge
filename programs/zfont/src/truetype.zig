//! A hardened TrueType reader (GUI_SPEC §3.5), ported from
//! programs/zig_pdf_engine/src/render/font/truetype.zig.
//!
//! The font is untrusted input. Every read is bounds-checked and alignment-safe
//! (`std.mem.readInt` on byte slices, never `@alignCast`), and each table and glyph is read only
//! through its own slice. Compound glyphs nest at most 8 deep; points, contours and components
//! are capped, so neither memory nor time grows with a hostile file. CFF and `OTTO` fonts are
//! rejected, never half-parsed.

const std = @import("std");

pub const Error = error{
    Truncated,
    NotTrueType,
    CffOutlines,
    MissingTable,
    BadTable,
    NoUnicodeCmap,
    BadGlyph,
    TooComplex,
};

pub const limits = struct {
    pub const max_points = 4096;
    pub const max_contours = 512;
    pub const max_depth = 8;
    pub const max_components = 256;
};

// ---- bounds-checked big-endian reads --------------------------------------------------

pub fn u16At(d: []const u8, off: usize) Error!u16 {
    if (off > d.len or d.len - off < 2) return error.Truncated;
    return std.mem.readInt(u16, d[off..][0..2], .big);
}

pub fn i16At(d: []const u8, off: usize) Error!i16 {
    return @bitCast(try u16At(d, off));
}

pub fn u32At(d: []const u8, off: usize) Error!u32 {
    if (off > d.len or d.len - off < 4) return error.Truncated;
    return std.mem.readInt(u32, d[off..][0..4], .big);
}

/// `d[off .. off + len]`, or `Truncated` when it does not fit.
pub fn sub(d: []const u8, off: usize, len: usize) Error![]const u8 {
    if (off > d.len or len > d.len - off) return error.Truncated;
    return d[off..][0..len];
}

const Reader = struct {
    d: []const u8,
    pos: usize,

    fn byte(r: *Reader) Error!u8 {
        if (r.pos >= r.d.len) return error.Truncated;
        r.pos += 1;
        return r.d[r.pos - 1];
    }
    fn word(r: *Reader) Error!u16 {
        const v = try u16At(r.d, r.pos);
        r.pos += 2;
        return v;
    }
    fn sword(r: *Reader) Error!i16 {
        return @bitCast(try r.word());
    }
    fn skip(r: *Reader, n: usize) Error!void {
        if (n > r.d.len - @min(r.pos, r.d.len)) return error.Truncated;
        r.pos += n;
    }
};

// ---- outlines -------------------------------------------------------------------------

pub const Point = struct { x: f32, y: f32, on: bool };

/// Glyph points in font units (y up) and the index of each contour's last point. Capacity is
/// fixed at `limits`, allocated once.
pub const Outline = struct {
    points: []Point,
    ends: []u16,
    flags: []u8,
    np: usize = 0,
    nc: usize = 0,

    pub fn init(allocator: std.mem.Allocator) !Outline {
        const points = try allocator.alloc(Point, limits.max_points);
        errdefer allocator.free(points);
        const ends = try allocator.alloc(u16, limits.max_contours);
        errdefer allocator.free(ends);
        const flags = try allocator.alloc(u8, limits.max_points);
        return .{ .points = points, .ends = ends, .flags = flags };
    }

    pub fn deinit(self: *Outline, allocator: std.mem.Allocator) void {
        allocator.free(self.points);
        allocator.free(self.ends);
        allocator.free(self.flags);
        self.* = undefined;
    }

    pub fn clear(self: *Outline) void {
        self.np = 0;
        self.nc = 0;
    }

    pub fn pointSlice(self: *const Outline) []const Point {
        return self.points[0..self.np];
    }

    pub fn contourEnds(self: *const Outline) []const u16 {
        return self.ends[0..self.nc];
    }

    /// x0, y0, x1, y1 over every point, on-curve or not; null when empty.
    pub fn bounds(self: *const Outline) ?[4]f32 {
        if (self.np == 0) return null;
        var b = [4]f32{ self.points[0].x, self.points[0].y, self.points[0].x, self.points[0].y };
        for (self.pointSlice()) |p| {
            b[0] = @min(b[0], p.x);
            b[1] = @min(b[1], p.y);
            b[2] = @max(b[2], p.x);
            b[3] = @max(b[3], p.y);
        }
        return b;
    }
};

// ---- the font -------------------------------------------------------------------------

const Cmap = struct {
    format: u16 = 0,
    table: []const u8 = &.{},
};

pub const Font = struct {
    data: []const u8,
    head: []const u8 = &.{},
    hhea: []const u8 = &.{},
    maxp: []const u8 = &.{},
    hmtx: []const u8 = &.{},
    loca: []const u8 = &.{},
    glyf: []const u8 = &.{},
    cmap_table: []const u8 = &.{},
    cmap: Cmap = .{},
    /// Format-0 kerning pairs, 6 bytes each, sorted by (left, right).
    kern_pairs: []const u8 = &.{},
    units_per_em: u16 = 0,
    num_glyphs: u16 = 0,
    num_hmetrics: u16 = 0,
    loca_long: bool = false,
    ascender: i16 = 0,
    descender: i16 = 0,
    line_gap: i16 = 0,

    pub fn init(data: []const u8) Error!Font {
        switch (try u32At(data, 0)) {
            0x00010000, 0x74727565 => {}, // TrueType, Apple 'true'
            0x4F54544F => return error.CffOutlines, // 'OTTO'
            else => return error.NotTrueType,
        }
        const n = try u16At(data, 4);
        _ = try sub(data, 12, @as(usize, n) * 16);
        var f: Font = .{ .data = data };
        var kern: []const u8 = &.{};
        for (0..n) |i| {
            const rec = 12 + i * 16;
            const tag = data[rec..][0..4];
            const t = try sub(data, try u32At(data, rec + 8), try u32At(data, rec + 12));
            if (std.mem.eql(u8, tag, "CFF ") or std.mem.eql(u8, tag, "CFF2")) return error.CffOutlines;
            inline for (.{ "head", "hhea", "maxp", "hmtx", "loca", "glyf", "cmap" }, .{ "head", "hhea", "maxp", "hmtx", "loca", "glyf", "cmap_table" }) |name, field| {
                if (std.mem.eql(u8, tag, name)) @field(f, field) = t;
            }
            if (std.mem.eql(u8, tag, "kern")) kern = t;
        }
        inline for (.{ "head", "hhea", "maxp", "hmtx", "loca", "glyf", "cmap_table" }) |field| {
            if (@field(f, field).len == 0) return error.MissingTable;
        }

        if (f.head.len < 54 or try u32At(f.head, 12) != 0x5F0F3CF5) return error.BadTable;
        f.units_per_em = try u16At(f.head, 18);
        if (f.units_per_em < 16 or f.units_per_em > 16384) return error.BadTable;
        f.loca_long = switch (try i16At(f.head, 50)) {
            0 => false,
            1 => true,
            else => return error.BadTable,
        };
        f.num_glyphs = try u16At(f.maxp, 4);
        if (f.num_glyphs == 0) return error.BadTable;
        if (f.hhea.len < 36) return error.BadTable;
        f.ascender = try i16At(f.hhea, 4);
        f.descender = try i16At(f.hhea, 6);
        f.line_gap = try i16At(f.hhea, 8);
        f.num_hmetrics = try u16At(f.hhea, 34);
        if (f.num_hmetrics == 0 or f.num_hmetrics > f.num_glyphs) return error.BadTable;
        if (f.hmtx.len < @as(usize, f.num_hmetrics) * 4) return error.BadTable;
        if (f.loca.len < (@as(usize, f.num_glyphs) + 1) * @as(usize, if (f.loca_long) 4 else 2)) return error.BadTable;
        f.cmap = try selectCmap(f.cmap_table);
        f.kern_pairs = kernPairs(kern);
        return f;
    }

    /// Glyph for `cp`, 0 (.notdef) when the font has none.
    pub fn glyphIndex(self: *const Font, cp: u21) u16 {
        const g: u32 = switch (self.cmap.format) {
            4 => cmap4(self.cmap.table, cp),
            12 => cmap12(self.cmap.table, cp),
            else => 0,
        };
        return if (g < self.num_glyphs) @intCast(g) else 0;
    }

    /// Advance width in font units.
    pub fn advance(self: *const Font, gid: u16) u16 {
        if (gid >= self.num_glyphs) return 0;
        const i = @min(gid, self.num_hmetrics - 1);
        return u16At(self.hmtx, @as(usize, i) * 4) catch 0;
    }

    pub fn leftSideBearing(self: *const Font, gid: u16) i16 {
        if (gid >= self.num_glyphs) return 0;
        if (gid < self.num_hmetrics) return i16At(self.hmtx, @as(usize, gid) * 4 + 2) catch 0;
        const off = @as(usize, self.num_hmetrics) * 4 + (@as(usize, gid) - self.num_hmetrics) * 2;
        return i16At(self.hmtx, off) catch 0;
    }

    /// `kern` adjustment for the pair, in font units; 0 without a `kern` table.
    pub fn kerning(self: *const Font, left: u16, right: u16) i16 {
        const key = @as(u32, left) << 16 | right;
        var lo: usize = 0;
        var hi: usize = self.kern_pairs.len / 6;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const k = u32At(self.kern_pairs, mid * 6) catch return 0;
            if (k == key) return i16At(self.kern_pairs, mid * 6 + 4) catch 0;
            if (k < key) lo = mid + 1 else hi = mid;
        }
        return 0;
    }

    /// The glyph's bytes in `glyf`, empty for a glyph with no outline.
    pub fn glyphData(self: *const Font, gid: u16) Error![]const u8 {
        if (gid >= self.num_glyphs) return error.BadGlyph;
        const start: usize, const end: usize = if (self.loca_long)
            .{ try u32At(self.loca, @as(usize, gid) * 4), try u32At(self.loca, @as(usize, gid) * 4 + 4) }
        else
            .{ @as(usize, try u16At(self.loca, @as(usize, gid) * 2)) * 2, @as(usize, try u16At(self.loca, @as(usize, gid) * 2 + 2)) * 2 };
        if (start > end or end > self.glyf.len) return error.BadGlyph;
        return self.glyf[start..end];
    }

    /// Replace `out` with the glyph's outline, compound glyphs flattened.
    pub fn outline(self: *const Font, gid: u16, out: *Outline) Error!void {
        out.clear();
        var components: usize = 0;
        self.glyphInto(gid, out, 0, &components) catch |e| {
            out.clear();
            return e;
        };
    }

    fn glyphInto(self: *const Font, gid: u16, out: *Outline, depth: usize, components: *usize) Error!void {
        const g = try self.glyphData(gid);
        if (g.len == 0) return;
        const nc = try i16At(g, 0);
        if (nc >= 0) return simpleInto(g, @intCast(nc), out);
        if (depth >= limits.max_depth) return error.TooComplex;
        return self.compoundInto(g, out, depth, components);
    }

    fn compoundInto(self: *const Font, g: []const u8, out: *Outline, depth: usize, components: *usize) Error!void {
        const ARG_1_AND_2_ARE_WORDS = 0x0001;
        const ARGS_ARE_XY_VALUES = 0x0002;
        const WE_HAVE_A_SCALE = 0x0008;
        const MORE_COMPONENTS = 0x0020;
        const WE_HAVE_AN_X_AND_Y_SCALE = 0x0040;
        const WE_HAVE_A_TWO_BY_TWO = 0x0080;
        const SCALED_COMPONENT_OFFSET = 0x0800;
        const UNSCALED_COMPONENT_OFFSET = 0x1000;

        const first = out.np;
        var r = Reader{ .d = g, .pos = 10 };
        while (true) {
            components.* += 1;
            if (components.* > limits.max_components) return error.TooComplex;
            const flags = try r.word();
            const child = try r.word();
            if (child >= self.num_glyphs) return error.BadGlyph;
            var arg1: i32 = undefined;
            var arg2: i32 = undefined;
            const xy = flags & ARGS_ARE_XY_VALUES != 0;
            if (flags & ARG_1_AND_2_ARE_WORDS != 0) {
                arg1 = if (xy) try r.sword() else try r.word();
                arg2 = if (xy) try r.sword() else try r.word();
            } else {
                const b1 = try r.byte();
                const b2 = try r.byte();
                arg1 = if (xy) @as(i8, @bitCast(b1)) else b1;
                arg2 = if (xy) @as(i8, @bitCast(b2)) else b2;
            }
            var a: f32 = 1;
            var b: f32 = 0;
            var c: f32 = 0;
            var d: f32 = 1;
            if (flags & WE_HAVE_A_SCALE != 0) {
                a = f2dot14(try r.sword());
                d = a;
            } else if (flags & WE_HAVE_AN_X_AND_Y_SCALE != 0) {
                a = f2dot14(try r.sword());
                d = f2dot14(try r.sword());
            } else if (flags & WE_HAVE_A_TWO_BY_TWO != 0) {
                a = f2dot14(try r.sword());
                b = f2dot14(try r.sword());
                c = f2dot14(try r.sword());
                d = f2dot14(try r.sword());
            }

            const base = out.np;
            try self.glyphInto(child, out, depth + 1, components);
            for (out.points[base..out.np]) |*p| {
                const x = p.x;
                p.x = a * x + c * p.y;
                p.y = b * x + d * p.y;
            }
            var dx: f32 = 0;
            var dy: f32 = 0;
            if (xy) {
                dx = @floatFromInt(arg1);
                dy = @floatFromInt(arg2);
                if (flags & SCALED_COMPONENT_OFFSET != 0 and flags & UNSCALED_COMPONENT_OFFSET == 0) {
                    const ex = dx;
                    dx = a * ex + c * dy;
                    dy = b * ex + d * dy;
                }
            } else {
                // Point matching: the parent's point arg1 meets the child's point arg2.
                const pi = first + @as(usize, @intCast(arg1));
                const ci = base + @as(usize, @intCast(arg2));
                if (pi >= base or ci >= out.np) return error.BadGlyph;
                dx = out.points[pi].x - out.points[ci].x;
                dy = out.points[pi].y - out.points[ci].y;
            }
            for (out.points[base..out.np]) |*p| {
                p.x += dx;
                p.y += dy;
            }
            if (flags & MORE_COMPONENTS == 0) break;
        }
    }
};

fn f2dot14(v: i16) f32 {
    return @as(f32, @floatFromInt(v)) / 16384.0;
}

fn simpleInto(g: []const u8, nc: usize, out: *Outline) Error!void {
    if (nc > limits.max_contours or out.nc + nc > out.ends.len) return error.TooComplex;
    var r = Reader{ .d = g, .pos = 10 };
    const base = out.np;
    var last: i32 = -1;
    for (0..nc) |k| {
        const end = try r.word();
        if (end <= last) return error.BadGlyph;
        last = end;
        out.ends[out.nc + k] = undefined;
    }
    const npts: usize = @intCast(last + 1);
    if (npts > limits.max_points or base + npts > out.points.len) return error.TooComplex;
    try r.skip(try r.word()); // instructions: zfont does not hint

    const flags = out.flags[0..npts];
    var i: usize = 0;
    while (i < npts) {
        const f = try r.byte();
        flags[i] = f;
        i += 1;
        if (f & 0x08 != 0) {
            var rep = try r.byte();
            while (rep > 0 and i < npts) : (rep -= 1) {
                flags[i] = f;
                i += 1;
            }
        }
    }
    const pts = out.points[base..][0..npts];
    var x: i32 = 0;
    for (pts, flags) |*p, f| {
        if (f & 0x02 != 0) {
            const dx: i32 = try r.byte();
            x += if (f & 0x10 != 0) dx else -dx;
        } else if (f & 0x10 == 0) {
            x += try r.sword();
        }
        p.* = .{ .x = @floatFromInt(x), .y = 0, .on = f & 0x01 != 0 };
    }
    var y: i32 = 0;
    for (pts, flags) |*p, f| {
        if (f & 0x04 != 0) {
            const dy: i32 = try r.byte();
            y += if (f & 0x20 != 0) dy else -dy;
        } else if (f & 0x20 == 0) {
            y += try r.sword();
        }
        p.y = @floatFromInt(y);
    }
    // Contour ends, made absolute in the flattened outline.
    r.pos = 10;
    for (0..nc) |k| out.ends[out.nc + k] = @intCast(base + try r.word());
    out.np += npts;
    out.nc += nc;
}

/// The best Unicode subtable: format 12 (full repertoire) over format 4 (BMP).
fn selectCmap(t: []const u8) Error!Cmap {
    const n = try u16At(t, 2);
    var best: Cmap = .{};
    var best_score: u8 = 0;
    for (0..n) |i| {
        const rec = 4 + i * 8;
        const platform = try u16At(t, rec);
        const encoding = try u16At(t, rec + 2);
        const off = try u32At(t, rec + 4);
        const format = u16At(t, off) catch continue;
        const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
        if (!unicode) continue;
        const score: u8 = switch (format) {
            12 => 2,
            4 => 1,
            else => 0,
        };
        if (score <= best_score) continue;
        const table = validateSubtable(t, off, format) catch continue;
        best = .{ .format = format, .table = table };
        best_score = score;
    }
    if (best_score == 0) return error.NoUnicodeCmap;
    return best;
}

/// The subtable's bytes, cut to its declared length and checked to hold its arrays.
fn validateSubtable(t: []const u8, off: usize, format: u16) Error![]const u8 {
    switch (format) {
        4 => {
            const len = @min(try u16At(t, off + 2), t.len - off);
            const st = try sub(t, off, len);
            const seg_x2 = try u16At(st, 6);
            if (seg_x2 == 0 or seg_x2 % 2 != 0) return error.BadTable;
            _ = try sub(st, 0, 16 + 4 * @as(usize, seg_x2));
            return st;
        },
        12 => {
            const len = @min(try u32At(t, off + 4), t.len - off);
            const st = try sub(t, off, len);
            const groups = try u32At(st, 12);
            _ = try sub(st, 16, std.math.mul(usize, groups, 12) catch return error.BadTable);
            return st;
        },
        else => return error.BadTable,
    }
}

fn cmap4(st: []const u8, cp: u21) u32 {
    if (cp > 0xFFFF) return 0;
    const c: u16 = @intCast(cp);
    const seg_x2: usize = u16At(st, 6) catch return 0;
    const segs = seg_x2 / 2;
    const ends = 14;
    const starts = 16 + seg_x2;
    const deltas = 16 + 2 * seg_x2;
    const ranges = 16 + 3 * seg_x2;
    var lo: usize = 0;
    var hi: usize = segs;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const end = u16At(st, ends + 2 * mid) catch return 0;
        if (end < c) lo = mid + 1 else hi = mid;
    }
    if (lo >= segs) return 0;
    const start = u16At(st, starts + 2 * lo) catch return 0;
    if (c < start) return 0;
    const delta = u16At(st, deltas + 2 * lo) catch return 0;
    const ro = u16At(st, ranges + 2 * lo) catch return 0;
    // idDelta arithmetic is modulo 65536.
    if (ro == 0) return c +% delta;
    const at = ranges + 2 * lo + ro + 2 * @as(usize, c - start);
    const g = u16At(st, at) catch return 0;
    return if (g == 0) 0 else g +% delta;
}

fn cmap12(st: []const u8, cp: u21) u32 {
    const groups = u32At(st, 12) catch return 0;
    var lo: usize = 0;
    var hi: usize = groups;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const g = 16 + mid * 12;
        const start = u32At(st, g) catch return 0;
        const end = u32At(st, g + 4) catch return 0;
        if (cp < start) {
            hi = mid;
        } else if (cp > end) {
            lo = mid + 1;
        } else {
            const glyph = @as(u64, u32At(st, g + 8) catch return 0) + (cp - start);
            return if (glyph > 0xFFFF) 0 else @intCast(glyph);
        }
    }
    return 0;
}

/// The pairs of the first horizontal format-0 subtable of a Microsoft (version 0) or Apple
/// (version 1.0) `kern` table; empty when there is none or it does not fit.
fn kernPairs(t: []const u8) []const u8 {
    if (t.len < 4) return &.{};
    const apple = (u32At(t, 0) catch return &.{}) == 0x00010000;
    const n_tables: u32 = if (apple) u32At(t, 4) catch return &.{} else u16At(t, 2) catch return &.{};
    var off: usize = if (apple) 8 else 4;
    var i: u32 = 0;
    while (i < n_tables and i < 64) : (i += 1) {
        const len: usize, const format: u16, const horizontal: bool, const hdr: usize = if (apple) blk: {
            const cov = u16At(t, off + 4) catch return &.{};
            break :blk .{ u32At(t, off) catch return &.{}, cov & 0xFF, cov & 0xE000 == 0, 8 };
        } else blk: {
            const cov = u16At(t, off + 4) catch return &.{};
            break :blk .{ u16At(t, off + 2) catch return &.{}, cov >> 8, cov & 0x0007 == 0x0001, 6 };
        };
        if (format == 0 and horizontal) {
            const n_pairs = u16At(t, off + hdr) catch return &.{};
            const first = off + hdr + 8;
            if (first > t.len) return &.{};
            // A table over 64 KiB overflows its 16-bit length; trust the pair count, bounded.
            const fit = @min(@as(usize, n_pairs), (t.len - first) / 6);
            return t[first..][0 .. fit * 6];
        }
        if (len == 0) return &.{};
        off += len;
    }
    return &.{};
}

// ---- tests ----------------------------------------------------------------------------

const testing = std.testing;
const testfont = @import("testfont.zig");

fn bundledFonts() [2][]const u8 {
    const b = @import("bundled");
    return .{ b.inter_regular, b.jetbrains_mono_regular };
}

test "the bundled fonts parse: metrics, cmap, outlines" {
    for (bundledFonts()) |data| {
        const f = try Font.init(data);
        try testing.expect(f.units_per_em >= 1000);
        try testing.expect(f.num_glyphs > 500);
        try testing.expect(f.ascender > 0 and f.descender < 0);
        const a = f.glyphIndex('A');
        try testing.expect(a != 0);
        try testing.expect(f.advance(a) > 0);
        try testing.expectEqual(@as(u16, 0), f.glyphIndex(0x10FFFF));
        var o = try Outline.init(testing.allocator);
        defer o.deinit(testing.allocator);
        try f.outline(a, &o);
        try testing.expect(o.nc >= 2 and o.np >= 8);
        try f.outline(f.glyphIndex(' '), &o);
        try testing.expectEqual(@as(usize, 0), o.np);
    }
}

test "odd offsets: a font that is not 4-byte aligned parses the same" {
    const data = bundledFonts()[0];
    const buf = try testing.allocator.alloc(u8, data.len + 1);
    defer testing.allocator.free(buf);
    @memcpy(buf[1..], data);
    const a = try Font.init(data);
    const b = try Font.init(buf[1..]);
    var oa = try Outline.init(testing.allocator);
    defer oa.deinit(testing.allocator);
    var ob = try Outline.init(testing.allocator);
    defer ob.deinit(testing.allocator);
    for ("Hag&é") |c| {
        const g = a.glyphIndex(c);
        try testing.expectEqual(g, b.glyphIndex(c));
        try a.outline(g, &oa);
        try b.outline(g, &ob);
        try testing.expectEqualSlices(Point, oa.pointSlice(), ob.pointSlice());
    }
}

const square = [_][2]i16{ .{ 100, 0 }, .{ 100, 500 }, .{ 600, 500 }, .{ 600, 0 } };
const tri = [_][2]i16{ .{ 0, 0 }, .{ 0, 300 }, .{ 300, 0 } };

fn miniFont(glyphs: []const testfont.Glyph) ![]u8 {
    var adv: [16]u16 = undefined;
    for (adv[0..glyphs.len], 0..) |*a, i| a.* = @intCast(500 + i * 10);
    return testfont.mini(testing.allocator, .{
        .glyphs = glyphs,
        .advances = adv[0..glyphs.len],
        .map = &.{ .{ 'A', 1 }, .{ 'B', 2 }, .{ 'C', 3 }, .{ 0xF000, 2 } },
        .kern = &.{ .{ 1, 3, -50 }, .{ 2, 1, 25 }, .{ 3, 3, 7 } },
    });
}

test "a small font: cmap, advances, kern pairs, simple and compound outlines" {
    const data = try miniFont(&.{
        .empty,
        .{ .simple = &.{&square} },
        .{ .compound = &.{ .{ .glyph = 1, .dx = 10, .dy = -20 }, .{ .glyph = 3, .dx = 0, .dy = 0, .scale = 0x2000 } } },
        .{ .simple = &.{&tri} },
    });
    defer testing.allocator.free(data);
    const f = try Font.init(data);
    try testing.expectEqual(@as(u16, 1), f.glyphIndex('A'));
    try testing.expectEqual(@as(u16, 3), f.glyphIndex('C'));
    try testing.expectEqual(@as(u16, 2), f.glyphIndex(0xF000)); // delta wraps modulo 65536
    try testing.expectEqual(@as(u16, 0), f.glyphIndex('D'));
    try testing.expectEqual(@as(u16, 510), f.advance(1));
    try testing.expectEqual(@as(u16, 530), f.advance(3));
    try testing.expectEqual(@as(u16, 0), f.advance(99));
    try testing.expectEqual(@as(i16, -50), f.kerning(1, 3));
    try testing.expectEqual(@as(i16, 25), f.kerning(2, 1));
    try testing.expectEqual(@as(i16, 7), f.kerning(3, 3));
    try testing.expectEqual(@as(i16, 0), f.kerning(3, 1));
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    try f.outline(1, &o);
    try testing.expectEqual(@as(usize, 4), o.np);
    try testing.expectEqualSlices(u16, &.{3}, o.contourEnds());
    try testing.expectEqual(Point{ .x = 100, .y = 500, .on = true }, o.points[1]);
    try f.outline(2, &o);
    try testing.expectEqual(@as(usize, 7), o.np);
    try testing.expectEqualSlices(u16, &.{ 3, 6 }, o.contourEnds());
    try testing.expectEqual(Point{ .x = 110, .y = 480, .on = true }, o.points[1]);
    // Scaled by 0.5: (0, 300) -> (0, 150).
    try testing.expectEqual(Point{ .x = 0, .y = 150, .on = true }, o.points[5]);
}

test "rejects: OTTO, collections, CFF tables, truncation, bad headers" {
    try testing.expectError(error.Truncated, Font.init("\x00\x01\x00\x00\x00"));
    try testing.expectError(error.CffOutlines, Font.init("OTTO\x00\x00\x00\x00\x00\x00\x00\x00"));
    try testing.expectError(error.NotTrueType, Font.init("ttcf\x00\x01\x00\x00\x00\x00\x00\x00"));
    try testing.expectError(error.NotTrueType, Font.init("wOFF\x00\x01\x00\x00\x00\x00\x00\x00"));
    // A directory that claims more tables than the file holds.
    try testing.expectError(error.Truncated, Font.init("\x00\x01\x00\x00\x00\x09\x00\x00\x00\x00\x00\x00"));
    const cff = try testfont.sfnt(testing.allocator, 0x00010000, &.{.{ .tag = "CFF ", .bytes = "x" }});
    defer testing.allocator.free(cff);
    try testing.expectError(error.CffOutlines, Font.init(cff));
    const none = try testfont.sfnt(testing.allocator, 0x00010000, &.{.{ .tag = "name", .bytes = "x" }});
    defer testing.allocator.free(none);
    try testing.expectError(error.MissingTable, Font.init(none));
    // A table record pointing past the end of the file.
    const good = try miniFont(&.{ .empty, .{ .simple = &.{&square} } });
    defer testing.allocator.free(good);
    const bad = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(bad);
    std.mem.writeInt(u32, bad[12 + 8 ..][0..4], @intCast(bad.len - 2), .big);
    try testing.expectError(error.Truncated, Font.init(bad));
}

fn patchedHead(good: []const u8, field: usize, v: u16) ![]u8 {
    const bad = try testing.allocator.dupe(u8, good);
    const f = try Font.init(good);
    const off = @intFromPtr(f.head.ptr) - @intFromPtr(good.ptr);
    std.mem.writeInt(u16, bad[off + field ..][0..2], v, .big);
    return bad;
}

test "rejects head fields out of range" {
    const good = try miniFont(&.{ .empty, .{ .simple = &.{&square} } });
    defer testing.allocator.free(good);
    const zero_upm = try patchedHead(good, 18, 0);
    defer testing.allocator.free(zero_upm);
    try testing.expectError(error.BadTable, Font.init(zero_upm));
    const loc_fmt = try patchedHead(good, 50, 2);
    defer testing.allocator.free(loc_fmt);
    try testing.expectError(error.BadTable, Font.init(loc_fmt));
    const magic = try patchedHead(good, 12, 0x1234);
    defer testing.allocator.free(magic);
    try testing.expectError(error.BadTable, Font.init(magic));
}

test "compound glyphs nest at most 8 deep, and never through themselves" {
    // Glyph i+1 is a compound of glyph i; glyph 1 is a square. Depth of glyph k is k-1.
    var glyphs: [12]testfont.Glyph = undefined;
    glyphs[0] = .empty;
    glyphs[1] = .{ .simple = &.{&square} };
    const comps = [_][1]@typeInfo(@FieldType(testfont.Glyph, "compound")).pointer.child{
        .{.{ .glyph = 1, .dx = 1, .dy = 0 }}, .{.{ .glyph = 2, .dx = 1, .dy = 0 }}, .{.{ .glyph = 3, .dx = 1, .dy = 0 }},
        .{.{ .glyph = 4, .dx = 1, .dy = 0 }}, .{.{ .glyph = 5, .dx = 1, .dy = 0 }}, .{.{ .glyph = 6, .dx = 1, .dy = 0 }},
        .{.{ .glyph = 7, .dx = 1, .dy = 0 }}, .{.{ .glyph = 8, .dx = 1, .dy = 0 }}, .{.{ .glyph = 9, .dx = 1, .dy = 0 }},
        .{.{ .glyph = 11, .dx = 0, .dy = 0 }},
    };
    for (2..12) |i| glyphs[i] = .{ .compound = &comps[i - 2] };
    const data = try miniFont(&glyphs);
    defer testing.allocator.free(data);
    const f = try Font.init(data);
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    try f.outline(9, &o); // 8 compound levels
    try testing.expectEqual(Point{ .x = 108, .y = 0, .on = true }, o.points[0]);
    try testing.expectError(error.TooComplex, f.outline(10, &o)); // 9 levels
    try testing.expectError(error.TooComplex, f.outline(11, &o)); // itself
}

test "glyphs past numberOfHMetrics share the last advance and keep their own bearing" {
    const data = try testfont.mini(testing.allocator, .{
        .glyphs = &.{ .empty, .{ .simple = &.{&square} }, .{ .simple = &.{&tri} }, .{ .simple = &.{&tri} } },
        .advances = &.{ 500, 600, 0, 0 },
        .map = &.{.{ 'A', 1 }},
        .hmetrics = 2,
    });
    defer testing.allocator.free(data);
    const f = try Font.init(data);
    try testing.expectEqual(@as(u16, 600), f.advance(1));
    try testing.expectEqual(@as(u16, 600), f.advance(3));
    try testing.expectEqual(@as(i16, 3), f.leftSideBearing(3));
}

test "a compound of too many components is refused even under the point cap" {
    const Comp = @typeInfo(@FieldType(testfont.Glyph, "compound")).pointer.child;
    var comps: [300]Comp = undefined;
    for (&comps) |*c| c.* = .{ .glyph = 1, .dx = 0, .dy = 0 };
    const data = try miniFont(&.{ .empty, .{ .simple = &.{&tri} }, .{ .compound = &comps } });
    defer testing.allocator.free(data);
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    try testing.expectError(error.TooComplex, (try Font.init(data)).outline(2, &o));
}

fn rawGlyph(bytes: []const u8) ![]u8 {
    return miniFont(&.{ .empty, .{ .raw = bytes } });
}

test "hostile simple glyphs: caps, decreasing contour ends, runaway repeats, i16 overflow" {
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    // 600 contours: over the cap.
    const many = try rawGlyph("\x02\x58\x00\x00\x00\x00\x00\x00\x00\x00");
    defer testing.allocator.free(many);
    try testing.expectError(error.TooComplex, (try Font.init(many)).outline(1, &o));
    // One contour ending at point 5000: over the point cap.
    const pts = try rawGlyph("\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x13\x88\x00\x00");
    defer testing.allocator.free(pts);
    try testing.expectError(error.TooComplex, (try Font.init(pts)).outline(1, &o));
    // Contour ends 4 then 2.
    const dec = try rawGlyph("\x00\x02\x00\x00\x00\x00\x00\x00\x00\x00\x00\x04\x00\x02\x00\x00");
    defer testing.allocator.free(dec);
    try testing.expectError(error.BadGlyph, (try Font.init(dec)).outline(1, &o));
    // Two points; the flag repeats 200 times: the extra repeats are ignored, then x and y run
    // off the end of the glyph.
    const rep = try rawGlyph("\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x09\xc8");
    defer testing.allocator.free(rep);
    try testing.expectError(error.Truncated, (try Font.init(rep)).outline(1, &o));
    // x deltas of +30000 twice: past i16, kept exact.
    const big = try rawGlyph("\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x01\x01\x75\x30\x75\x30\x00\x00\x00\x00");
    defer testing.allocator.free(big);
    try (try Font.init(big)).outline(1, &o);
    try testing.expectEqual(@as(f32, 60000), o.points[1].x);
}

test "loca that runs backwards or past glyf is a bad glyph" {
    const good = try miniFont(&.{ .empty, .{ .simple = &.{&square} }, .{ .simple = &.{&tri} } });
    defer testing.allocator.free(good);
    const f = try Font.init(good);
    const loca_off = @intFromPtr(f.loca.ptr) - @intFromPtr(good.ptr);
    const back = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(back);
    std.mem.writeInt(u32, back[loca_off + 4 ..][0..4], 0x100, .big); // glyph 1 starts after it ends
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    try testing.expectError(error.BadGlyph, (try Font.init(back)).outline(1, &o));
    const past = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(past);
    std.mem.writeInt(u32, past[loca_off + 12 ..][0..4], 0x7fff_fff0, .big);
    try testing.expectError(error.BadGlyph, (try Font.init(past)).outline(2, &o));
}

test "cmap format 12" {
    // A cmap with one (3,10) format 12 subtable: U+1F600..U+1F602 -> glyphs 1..3, and a group
    // whose glyphs run past numGlyphs.
    var cm: std.ArrayList(u8) = .empty;
    defer cm.deinit(testing.allocator);
    const a = testing.allocator;
    for ([_]u16{ 0, 1, 3, 10 }) |v| try testfont.put16(&cm, a, v);
    try testfont.put32(&cm, a, 12);
    try testfont.put16(&cm, a, 12);
    try testfont.put16(&cm, a, 0);
    try testfont.put32(&cm, a, 16 + 24);
    try testfont.put32(&cm, a, 0);
    try testfont.put32(&cm, a, 2);
    for ([_]u32{ 0x1F600, 0x1F602, 1, 0x20000, 0x2FFFF, 3 }) |v| try testfont.put32(&cm, a, v);
    const base = try miniFont(&.{ .empty, .{ .simple = &.{&square} }, .{ .simple = &.{&tri} }, .{ .simple = &.{&tri} } });
    defer testing.allocator.free(base);
    const f0 = try Font.init(base);
    var tables: [7]testfont.Table = .{
        .{ .tag = "head", .bytes = f0.head },  .{ .tag = "hhea", .bytes = f0.hhea }, .{ .tag = "maxp", .bytes = f0.maxp },
        .{ .tag = "hmtx", .bytes = f0.hmtx },  .{ .tag = "loca", .bytes = f0.loca }, .{ .tag = "glyf", .bytes = f0.glyf },
        .{ .tag = "cmap", .bytes = cm.items },
    };
    const data = try testfont.sfnt(testing.allocator, 0x00010000, &tables);
    defer testing.allocator.free(data);
    const f = try Font.init(data);
    try testing.expectEqual(@as(u16, 12), f.cmap.format);
    try testing.expectEqual(@as(u16, 1), f.glyphIndex(0x1F600));
    try testing.expectEqual(@as(u16, 3), f.glyphIndex(0x1F602));
    try testing.expectEqual(@as(u16, 0), f.glyphIndex(0x1F603));
    try testing.expectEqual(@as(u16, 3), f.glyphIndex(0x20000));
    try testing.expectEqual(@as(u16, 0), f.glyphIndex(0x20001)); // past numGlyphs
}
