//! What shaping reads from a font file besides its layout rules: the character map, advances,
//! glyph boxes and the table slices themselves. Outlines stay with zfont.
//!
//! `Face.init` accepts any sfnt, however damaged its tables: a missing or broken table reads as
//! absent (data.zig). Fonts with CFF outlines shape like any other; only their glyph boxes,
//! which fallback mark placement wants, are not available.
const std = @import("std");
const Data = @import("data.zig").Data;
const Tag = @import("data.zig").Tag;
const tag = @import("data.zig").tag;
const variations = @import("variations.zig");

pub const Error = error{NotAFont};

pub const Extents = struct { x_bearing: i32 = 0, y_bearing: i32 = 0, width: i32 = 0, height: i32 = 0 };

pub const Face = struct {
    file: Data,
    /// Offset of this face's table directory (non-zero in a collection).
    directory: u32,
    upem: u16,
    num_glyphs: u32,
    cmap: Cmap,
    hmtx: Metrics,
    vmtx: Metrics,
    /// hhea (or OS/2 with USE_TYPO_METRICS), font units.
    ascender: ?i16,
    descender: i16,
    vorg: Data,
    glyf: Data,
    loca: Data,
    long_loca: bool,
    gdef: Data,
    gsub: Data,
    gpos: Data,
    kern: Data,
    hvar: Data,
    vvar: Data,

    /// Borrows `bytes`. `index` picks a face of a TrueType collection.
    pub fn init(bytes: []const u8, index: u32) Error!Face {
        const file: Data = .{ .b = bytes };
        var dir: u32 = 0;
        if (file.u32At(0) == tag("ttcf")) {
            if (index >= file.u32At(8)) return error.NotAFont;
            dir = file.u32At(12 + @as(usize, index) * 4);
            if (dir == 0) return error.NotAFont;
        } else if (index != 0) return error.NotAFont;
        switch (file.u32At(dir)) {
            0x00010000, tag("OTTO"), tag("true"), tag("typ1") => {},
            else => return error.NotAFont,
        }
        var f: Face = undefined;
        f.file = file;
        f.directory = dir;
        const head = f.table(tag("head"));
        const upem = head.u16At(18);
        f.upem = if (upem < 16 or upem > 16384) 1000 else upem;
        f.long_loca = head.i16At(50) != 0;
        f.num_glyphs = f.table(tag("maxp")).u16At(4);
        const os2 = f.table(tag("OS/2"));
        f.cmap = Cmap.init(f.table(tag("cmap")));
        const hhea = f.table(tag("hhea"));
        const vhea = f.table(tag("vhea"));
        f.hmtx = Metrics.init(hhea, f.table(tag("hmtx")), f.num_glyphs, f.upem / 2);
        f.vmtx = Metrics.init(vhea, f.table(tag("vmtx")), f.num_glyphs, f.upem);
        if (os2.b.len >= 74 and os2.u16At(62) & 0x80 != 0) {
            f.ascender = os2.i16At(68);
            f.descender = os2.i16At(70);
        } else {
            f.ascender = if (hhea.isEmpty()) null else hhea.i16At(4);
            f.descender = hhea.i16At(6);
        }
        f.vorg = f.table(tag("VORG"));
        f.glyf = f.table(tag("glyf"));
        f.loca = f.table(tag("loca"));
        f.gdef = f.table(tag("GDEF"));
        f.gsub = f.table(tag("GSUB"));
        f.gpos = f.table(tag("GPOS"));
        f.kern = f.table(tag("kern"));
        f.hvar = f.table(tag("HVAR"));
        f.vvar = f.table(tag("VVAR"));
        return f;
    }

    pub fn table(f: *const Face, t: Tag) Data {
        const d = f.file.from(f.directory);
        const n = d.clamp(12, d.u16At(4), 16);
        for (0..n) |i| {
            const rec = 12 + i * 16;
            if (d.u32At(rec) == t) return f.file.sub(d.u32At(rec + 8), d.u32At(rec + 12));
        }
        return .empty;
    }

    /// The glyph's box in font units: `x_bearing` is the left side bearing from hmtx (what
    /// rasterizers use), `height` is negative. Null for a glyph without a box here (CFF).
    pub fn extents(f: *const Face, gid: u32) ?Extents {
        if (f.loca.isEmpty() or gid >= f.num_glyphs) return null;
        const g = f.glyphData(gid) orelse return null;
        if (g.b.len < 10) return .{};
        const x0 = @min(g.i16At(2), g.i16At(6));
        const x1 = @max(g.i16At(2), g.i16At(6));
        const y0 = @min(g.i16At(4), g.i16At(8));
        const y1 = @max(g.i16At(4), g.i16At(8));
        return .{
            .x_bearing = f.hmtx.bearing(gid) orelse x0,
            .y_bearing = y1,
            .width = @as(i32, x1) - x0,
            .height = @as(i32, y0) - y1,
        };
    }

    fn glyphData(f: *const Face, gid: u32) ?Data {
        const i: usize = gid;
        const size: usize = if (f.long_loca) 4 else 2;
        if (f.loca.clamp(0, i + 2, size) != i + 2) return null;
        const a: usize = if (f.long_loca) f.loca.u32At(i * 4) else @as(usize, f.loca.u16At(i * 2)) * 2;
        const b: usize = if (f.long_loca) f.loca.u32At(i * 4 + 4) else @as(usize, f.loca.u16At(i * 2 + 2)) * 2;
        if (a > b or b > f.glyf.b.len) return null;
        return f.glyf.sub(a, b - a);
    }
};

/// hmtx or vmtx with its header.
pub const Metrics = struct {
    data: Data,
    long: u32,
    count: u32,
    default: u16,

    fn init(header: Data, data: Data, num_glyphs: u32, default: u16) Metrics {
        const long = data.clamp(0, header.u16At(34), 4);
        const short = data.clamp(long * 4, std.math.maxInt(u16), 2);
        return .{
            .data = data,
            .long = @intCast(long),
            .count = if (long == 0) 0 else @intCast(@min(long + short, @max(num_glyphs, long))),
            .default = default,
        };
    }

    pub fn present(m: Metrics) bool {
        return m.count != 0;
    }

    pub fn advance(m: Metrics, gid: u32) u16 {
        if (gid < m.count) return m.data.u16At(@as(usize, @min(gid, m.long - 1)) * 4);
        return if (m.count == 0) m.default else 0;
    }

    pub fn bearing(m: Metrics, gid: u32) ?i16 {
        if (gid < m.long) return m.data.i16At(@as(usize, gid) * 4 + 2);
        if (gid >= m.count) return null;
        return m.data.i16At(@as(usize, m.long) * 4 + @as(usize, gid - m.long) * 2);
    }
};

/// The character map: the best Unicode subtable, a symbol or MacRoman one when that is all
/// there is, and the variation sequences of format 14.
pub const Cmap = struct {
    main: Data = .empty,
    variations: Data = .empty,
    kind: enum { unicode, symbol, mac_roman, ascii } = .unicode,

    fn init(cmap: Data) Cmap {
        var c: Cmap = .{};
        if (find(cmap, 0, 5)) |v| {
            if (v.u16At(0) == 14) c.variations = v;
        }
        // Symbol first: such fonts often carry a wrong Unicode subtable beside it.
        if (find(cmap, 3, 0)) |t| return .{ .main = t, .variations = c.variations, .kind = .symbol };
        for ([_][2]u16{ .{ 3, 10 }, .{ 0, 6 }, .{ 0, 4 }, .{ 3, 1 }, .{ 0, 3 }, .{ 0, 2 }, .{ 0, 1 }, .{ 0, 0 } }) |id| {
            if (find(cmap, id[0], id[1])) |t| return .{ .main = t, .variations = c.variations };
        }
        if (find(cmap, 1, 0)) |t| return .{ .main = t, .variations = c.variations, .kind = .mac_roman };
        if (find(cmap, 1, null)) |t| return .{ .main = t, .variations = c.variations, .kind = .ascii };
        return c;
    }

    fn find(cmap: Data, platform: u16, encoding: ?u16) ?Data {
        for (0..cmap.clamp(4, cmap.u16At(2), 8)) |i| {
            const rec = 4 + i * 8;
            if (cmap.u16At(rec) != platform) continue;
            if (encoding) |e| if (cmap.u16At(rec + 2) != e) continue;
            const t = cmap.at32(rec + 4);
            if (!t.isEmpty()) return t;
        }
        return null;
    }

    /// The glyph for a code point, or null (glyph 0 counts as missing).
    pub fn glyph(c: *const Cmap, cp: u32) ?u32 {
        switch (c.kind) {
            .unicode => return lookup(c.main, cp),
            .symbol => return lookup(c.main, cp) orelse if (cp <= 0xFF) lookup(c.main, 0xF000 + cp) else null,
            .ascii => return if (cp < 0x80) lookup(c.main, cp) else null,
            .mac_roman => {
                if (cp < 0x80) return lookup(c.main, cp);
                for (mac_roman_high, 0x80..) |u, i| {
                    if (u == cp) return lookup(c.main, @intCast(i));
                }
                return null;
            },
        }
    }

    pub const Variation = union(enum) { none, default, glyph: u32 };

    /// The glyph for `cp` followed by `selector`; `.default` when it is the ordinary one.
    pub fn variation(c: *const Cmap, cp: u32, selector: u32) Variation {
        const t = c.variations;
        var lo: usize = 0;
        var hi = t.clamp(10, t.u32At(6), 11);
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const rec = 10 + mid * 11;
            const s: u32 = t.u24At(rec);
            if (s < selector) {
                lo = mid + 1;
            } else if (s > selector) {
                hi = mid;
            } else {
                const def = t.at32(rec + 3);
                if (inRanges(def, cp)) return .default;
                const non = t.at32(rec + 7);
                var a: usize = 0;
                var b = non.clamp(4, non.u32At(0), 5);
                while (a < b) {
                    const m = a + (b - a) / 2;
                    const u: u32 = non.u24At(4 + m * 5);
                    if (u < cp) a = m + 1 else if (u > cp) b = m else {
                        const g = non.u16At(4 + m * 5 + 3);
                        return if (g == 0) .none else .{ .glyph = g };
                    }
                }
                return .none;
            }
        }
        return .none;
    }

    fn inRanges(t: Data, cp: u32) bool {
        var a: usize = 0;
        var b = t.clamp(4, t.u32At(0), 4);
        while (a < b) {
            const m = a + (b - a) / 2;
            const start: u32 = t.u24At(4 + m * 4);
            if (cp < start) b = m else if (cp > start + t.u8At(4 + m * 4 + 3)) a = m + 1 else return true;
        }
        return false;
    }

    fn lookup(t: Data, cp: u32) ?u32 {
        const g = switch (t.u16At(0)) {
            0 => if (cp < 256) @as(u32, t.u8At(6 + @as(usize, cp))) else 0,
            2 => format2(t, cp),
            4 => format4(t, cp),
            6 => if (cp >= t.u16At(6) and cp - t.u16At(6) < t.u16At(8)) @as(u32, t.u16At(10 + @as(usize, cp - t.u16At(6)) * 2)) else 0,
            10 => if (cp >= t.u32At(12) and cp - t.u32At(12) < t.u32At(16)) @as(u32, t.u16At(20 + @as(usize, cp - t.u32At(12)) * 2)) else 0,
            12 => groups(t, cp, false),
            13 => groups(t, cp, true),
            else => 0,
        };
        return if (g == 0) null else g;
    }

    /// Mixed 8/16-bit; only what a 16-bit code can reach.
    fn format2(t: Data, cp: u32) u32 {
        if (cp > 0xFFFF) return 0;
        const high = cp >> 8;
        const low = cp & 0xFF;
        const key: usize = if (high != 0) t.u16At(6 + @as(usize, high) * 2) else 0;
        if (high != 0 and key == 0) return 0;
        // A single byte that is really a lead byte maps to nothing.
        if (high == 0 and t.u16At(6 + @as(usize, low) * 2) != 0) return 0;
        const sub = 518 + key;
        const first = t.u16At(sub);
        if (low < first or low - first >= t.u16At(sub + 2)) return 0;
        const at = sub + 6 + t.u16At(sub + 6) + @as(usize, low - first) * 2;
        const g = t.u16At(at);
        return if (g == 0) 0 else g +% t.u16At(sub + 4);
    }

    fn format4(t: Data, cp: u32) u32 {
        if (cp > 0xFFFF) return 0;
        const n = t.clamp(14, t.u16At(6) / 2, 2);
        const ends = 14;
        const starts = ends + n * 2 + 2;
        const deltas = starts + n * 2;
        const ranges = deltas + n * 2;
        var lo: usize = 0;
        var hi = n;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (t.u16At(ends + mid * 2) < cp) lo = mid + 1 else hi = mid;
        }
        if (lo == n) return 0;
        const start = t.u16At(starts + lo * 2);
        if (cp < start) return 0;
        const delta = t.u16At(deltas + lo * 2);
        const range = t.u16At(ranges + lo * 2);
        const c: u16 = @intCast(cp);
        if (range == 0) return c +% delta;
        if (range == 0xFFFF) return 0;
        const g = t.u16At(ranges + lo * 2 + range + @as(usize, c - start) * 2);
        return if (g == 0) 0 else g +% delta;
    }

    fn groups(t: Data, cp: u32, constant: bool) u32 {
        var lo: usize = 0;
        var hi = t.clamp(16, t.u32At(12), 12);
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const rec = 16 + mid * 12;
            if (cp < t.u32At(rec)) {
                hi = mid;
            } else if (cp > t.u32At(rec + 4)) {
                lo = mid + 1;
            } else {
                const g = t.u32At(rec + 8);
                return if (constant) g else g +| (cp - t.u32At(rec));
            }
        }
        return 0;
    }
};

/// Mac OS Roman 0x80..0xFF as Unicode (the euro replaces the currency sign).
const mac_roman_high = [128]u16{
    0x00C4, 0x00C5, 0x00C7, 0x00C9, 0x00D1, 0x00D6, 0x00DC, 0x00E1, 0x00E0, 0x00E2, 0x00E4, 0x00E3, 0x00E5, 0x00E7, 0x00E9, 0x00E8,
    0x00EA, 0x00EB, 0x00ED, 0x00EC, 0x00EE, 0x00EF, 0x00F1, 0x00F3, 0x00F2, 0x00F4, 0x00F6, 0x00F5, 0x00FA, 0x00F9, 0x00FB, 0x00FC,
    0x2020, 0x00B0, 0x00A2, 0x00A3, 0x00A7, 0x2022, 0x00B6, 0x00DF, 0x00AE, 0x00A9, 0x2122, 0x00B4, 0x00A8, 0x2260, 0x00C6, 0x00D8,
    0x221E, 0x00B1, 0x2264, 0x2265, 0x00A5, 0x00B5, 0x2202, 0x2211, 0x220F, 0x03C0, 0x222B, 0x00AA, 0x00BA, 0x03A9, 0x00E6, 0x00F8,
    0x00BF, 0x00A1, 0x00AC, 0x221A, 0x0192, 0x2248, 0x2206, 0x00AB, 0x00BB, 0x2026, 0x00A0, 0x00C0, 0x00C3, 0x00D5, 0x0152, 0x0153,
    0x2013, 0x2014, 0x201C, 0x201D, 0x2018, 0x2019, 0x00F7, 0x25CA, 0x00FF, 0x0178, 0x2044, 0x20AC, 0x2039, 0x203A, 0xFB01, 0xFB02,
    0x2021, 0x00B7, 0x201A, 0x201E, 0x2030, 0x00C2, 0x00CA, 0x00C1, 0x00CB, 0x00C8, 0x00CD, 0x00CE, 0x00CF, 0x00CC, 0x00D3, 0x00D4,
    0xF8FF, 0x00D2, 0x00DA, 0x00DB, 0x00D9, 0x0131, 0x02C6, 0x02DC, 0x00AF, 0x02D8, 0x02D9, 0x02DA, 0x00B8, 0x02DD, 0x02DB, 0x02C7,
};

/// A face at a size. Positions come out in units of `x_scale` and `y_scale` per em, so a scale
/// of `face.upem` gives font units and 64 * pixels gives 26.6 fixed point.
pub const Font = struct {
    face: *const Face,
    x_scale: i32,
    y_scale: i32,
    /// Pixels per em for hinted Device tables; 0 turns them off.
    x_ppem: u16 = 0,
    y_ppem: u16 = 0,
    /// Normalised variation coordinates (variations.normalize); empty for the default instance.
    coords: []const i32 = &.{},

    pub fn init(face: *const Face) Font {
        return .{ .face = face, .x_scale = face.upem, .y_scale = face.upem };
    }

    fn mult(f: *const Font, scale: i32) i64 {
        return @divTrunc(@as(i64, scale) << 16, f.face.upem);
    }

    /// Font units to positions, rounded.
    pub fn scaleX(f: *const Font, v: i32) i32 {
        return saturate((v *| f.mult(f.x_scale) +| 32768) >> 16);
    }

    pub fn scaleY(f: *const Font, v: i32) i32 {
        return saturate((v *| f.mult(f.y_scale) +| 32768) >> 16);
    }

    pub fn scaleXf(f: *const Font, v: i32) f32 {
        return @as(f32, @floatFromInt(v)) * (@as(f32, @floatFromInt(f.x_scale)) / @as(f32, @floatFromInt(f.face.upem)));
    }

    pub fn scaleYf(f: *const Font, v: i32) f32 {
        return @as(f32, @floatFromInt(v)) * (@as(f32, @floatFromInt(f.y_scale)) / @as(f32, @floatFromInt(f.face.upem)));
    }

    fn varied(f: *const Font, advance: u16, table: Data, gid: u32, work: *usize) i32 {
        const d = variations.advanceDelta(table, gid, f.coords, work);
        return @max(0, @as(i32, advance) +| round(d));
    }

    pub fn glyph(f: *const Font, cp: u32) ?u32 {
        return f.face.cmap.glyph(cp);
    }

    pub fn hAdvance(f: *const Font, gid: u32) i32 {
        var work: usize = 0;
        return f.hAdvanceCounted(gid, &work);
    }

    /// `work` grows by what reading the variation data took (variations.delta).
    pub fn hAdvanceCounted(f: *const Font, gid: u32, work: *usize) i32 {
        return f.scaleX(f.varied(f.face.hmtx.advance(gid), f.face.hvar, gid, work));
    }

    /// Negative: vertical text runs down.
    pub fn vAdvance(f: *const Font, gid: u32) i32 {
        var work: usize = 0;
        return f.vAdvanceCounted(gid, &work);
    }

    pub fn vAdvanceCounted(f: *const Font, gid: u32, work: *usize) i32 {
        if (f.face.vmtx.present()) return f.scaleY(-f.varied(f.face.vmtx.advance(gid), f.face.vvar, gid, work));
        const e = f.ascDesc();
        return e[1] -| e[0];
    }

    fn ascDesc(f: *const Font) [2]i32 {
        const a = f.face.ascender orelse {
            const asc: i32 = @intFromFloat(@as(f32, @floatFromInt(f.y_scale)) * 0.8);
            return .{ asc, asc -| f.y_scale };
        };
        return .{ round(f.scaleYf(a)), round(f.scaleYf(f.face.descender)) };
    }

    /// Where the vertical origin sits, seen from the horizontal one.
    pub fn vOrigin(f: *const Font, gid: u32) [2]i32 {
        const x = @divTrunc(f.hAdvance(gid), 2);
        const vorg = f.face.vorg;
        if (!vorg.isEmpty()) {
            var y = vorg.i16At(4);
            var lo: usize = 0;
            var hi = vorg.clamp(8, vorg.u16At(6), 4);
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const g = vorg.u16At(8 + mid * 4);
                if (g < gid) lo = mid + 1 else if (g > gid) hi = mid else {
                    y = vorg.i16At(8 + mid * 4 + 2);
                    break;
                }
            }
            return .{ x, round(f.scaleYf(y)) };
        }
        const e = f.ascDesc();
        if (f.face.vmtx.present() and !f.face.loca.isEmpty()) {
            const box = f.face.extents(gid) orelse return .{ x, e[0] };
            return .{ x, round(f.scaleYf(box.y_bearing + (f.face.vmtx.bearing(gid) orelse 0))) };
        }
        const box = f.extents(gid) orelse return .{ x, e[0] };
        const advance = @as(i64, e[0]) - e[1];
        return .{ x, saturate(@as(i64, box.y_bearing) + ((advance + box.height) >> 1)) };
    }

    /// The glyph's box, scaled and rounded outward.
    pub fn extents(f: *const Font, gid: u32) ?Extents {
        const e = f.face.extents(gid) orelse return null;
        const x1 = f.scaleXf(e.x_bearing);
        const y1 = f.scaleYf(e.y_bearing);
        const x2 = f.scaleXf(e.x_bearing + e.width);
        const y2 = f.scaleYf(e.y_bearing + e.height);
        const xb = if (x1 <= x2) @floor(x1) else @ceil(x1);
        const yb = if (y1 >= y2) @ceil(y1) else @floor(y1);
        return .{
            .x_bearing = toInt(xb),
            .y_bearing = toInt(yb),
            .width = toInt((if (x1 <= x2) @ceil(x2) else @floor(x2)) - xb),
            .height = toInt((if (y1 >= y2) @floor(y2) else @ceil(y2)) - yb),
        };
    }
};

pub fn saturate(v: i64) i32 {
    return @intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// Round halves up, as HarfBuzz does: the same step everywhere, whatever the sign.
pub fn round(v: f32) i32 {
    return toInt(@floor(v + 0.5));
}

fn toInt(v: f32) i32 {
    if (std.math.isNan(v)) return 0;
    if (v >= 2147483648.0) return std.math.maxInt(i32);
    if (v <= -2147483648.0) return std.math.minInt(i32);
    return @intFromFloat(v);
}
