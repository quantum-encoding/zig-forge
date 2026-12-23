//! Text for the page: which font a character is drawn with, advances, kerning, and glyph
//! bitmaps. Three families (serif, sans-serif, monospace) in four styles are bundled; names
//! pages ask for are mapped onto them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zfont = @import("zfont");
const bundled = @import("zfont_bundled");
const more = @import("fonts");
const tt = zfont.truetype;
const Font = tt.Font;

pub const Family = enum(u2) { serif, sans, mono };

/// One of the bundled fonts, the fallback font, a font a page brought, or a choice: several of
/// a page's fonts tried in turn for each character, with a bundled one behind them.
pub const FontId = u16;
const bundled_count = 12;
const fallback_id: FontId = bundled_count;
const first_web = bundled_count + 1;
const first_choice: FontId = 0x8000;

pub const Range = [2]u21;

/// A font of a page and the characters it is for; none means all.
pub const Part = struct { font: FontId, ranges: []const Range = &.{} };
const Choice = struct { parts: []const Part, base: FontId };

pub fn fontId(f: Family, bold: bool, italic: bool) FontId {
    return @as(FontId, @intFromEnum(f)) * 4 + @as(FontId, @intFromBool(bold)) + 2 * @as(FontId, @intFromBool(italic));
}

/// The bundled family closest to the first name in `names` that is known; serif, as in every
/// browser, when none is.
pub fn familyOf(names: []const []const u8) Family {
    for (names) |n| if (known(n)) |f| return f;
    return .serif;
}

/// Whether a font, or the first of a choice, came from a page.
pub fn isOwn(id: FontId) bool {
    return id >= first_web;
}

/// Width of `0` and height of `x` in a font a page brought, in ems.
pub fn unitsIn(f: *const Fonts, id: FontId) Units {
    const l = f.loaded(id);
    const em: f32 = @floatFromInt(l.font.units_per_em);
    var out: Units = .{ .zero = 0.5, .x = 0.5 };
    if (l.glyph['0'] != 0) out.zero = @as(f32, @floatFromInt(l.advance['0'])) / em;
    var o = zfont.truetype.Outline.init(f.gpa) catch return out;
    defer o.deinit(f.gpa);
    if (l.glyph['x'] != 0) if (l.font.outline(l.glyph['x'], &o)) {
        if (o.bounds()) |b| out.x = b[3] / em;
    } else |_| {};
    return out;
}

/// Whether a name stands for one of the bundled families.
pub fn isBundled(name: []const u8) bool {
    return known(name) != null;
}

pub const Units = struct { zero: f32, x: f32 };

/// Width of `0` and height of `x` in the regular font of a family, in ems, for the units `ch`
/// and `ex`.
pub fn unitsOf(f: Family) Units {
    return switch (f) {
        .serif => .{ .zero = 0.5, .x = 0.459 },
        .sans => .{ .zero = 0.6303, .x = 0.546 },
        .mono => .{ .zero = 0.6, .x = 0.55 },
    };
}

fn known(n: []const u8) ?Family {
    const exact = .{
        .{ "serif", .serif },                .{ "ui-serif", .serif },         .{ "times", .serif },                 .{ "times new roman", .serif },
        .{ "georgia", .serif },              .{ "cambria", .serif },          .{ "charter", .serif },               .{ "bitstream charter", .serif },
        .{ "iowan old style", .serif },      .{ "palatino", .serif },         .{ "palatino linotype", .serif },     .{ "book antiqua", .serif },
        .{ "garamond", .serif },             .{ "baskerville", .serif },      .{ "linux libertine", .serif },       .{ "sans-serif", .sans },
        .{ "ui-sans-serif", .sans },         .{ "ui-rounded", .sans },        .{ "system-ui", .sans },              .{ "-apple-system", .sans },
        .{ "blinkmacsystemfont", .sans },    .{ "arial", .sans },             .{ "helvetica", .sans },              .{ "helvetica neue", .sans },
        .{ "verdana", .sans },               .{ "geneva", .sans },            .{ "tahoma", .sans },                 .{ "trebuchet ms", .sans },
        .{ "segoe ui", .sans },              .{ "roboto", .sans },            .{ "inter", .sans },                  .{ "lucida grande", .sans },
        .{ "calibri", .sans },               .{ "cantarell", .sans },         .{ "ubuntu", .sans },                 .{ "oxygen", .sans },
        .{ "open sans", .sans },             .{ "lato", .sans },              .{ "cursive", .sans },                .{ "fantasy", .sans },
        .{ "monospace", .mono },             .{ "ui-monospace", .mono },      .{ "courier", .mono },                .{ "courier new", .mono },
        .{ "menlo", .mono },                 .{ "monaco", .mono },            .{ "consolas", .mono },               .{ "andale mono", .mono },
        .{ "lucida console", .mono },
    };
    inline for (exact) |e| if (std.mem.eql(u8, n, e[0])) return e[1];
    if (std.mem.indexOf(u8, n, "mono") != null or std.mem.startsWith(u8, n, "source code")) return .mono;
    if (std.mem.indexOf(u8, n, "sans") != null) return .sans;
    if (std.mem.indexOf(u8, n, "serif") != null) return .serif;
    return null;
}

/// Glyphs and advances of the characters below this are kept in a table per font.
const table_len = 0x250;
const first_pair = 0x20;
const pair_len = 0x5F;
const no_pair = std.math.minInt(i16);

const Loaded = struct {
    font: Font,
    kern: Kerning = .{},
    glyph: [table_len]u16 = @splat(0),
    advance: [table_len]u16 = @splat(0),
    /// Kerning between printable ASCII characters, filled in as pairs come up.
    pairs: []i16 = &.{},
    /// The file itself, when it is not bundled.
    owned: []u8 = &.{},
};

pub const Glyph = struct { font: FontId, gid: u16 };

pub const Metrics = struct { ascent: f32, descent: f32, gap: f32 };

pub const Fonts = struct {
    gpa: Allocator,
    list: [bundled_count + 1]?*Loaded = @splat(null),
    /// Fonts of pages. A place is never used twice, since drawn glyphs are kept under it.
    web: std.ArrayList(?*Loaded) = .empty,
    choices: std.ArrayList(?Choice) = .empty,
    cache: zfont.cache.GlyphCache,

    pub fn init(gpa: Allocator) !*Fonts {
        const f = try gpa.create(Fonts);
        errdefer gpa.destroy(f);
        f.* = .{ .gpa = gpa, .cache = try zfont.cache.GlyphCache.init(gpa, 1024, 12) };
        errdefer f.deinitFonts();
        const data = [bundled_count][]const u8{
            more.serif_regular,             more.serif_bold, more.serif_italic, more.serif_bold_italic,
            bundled.inter_regular,          more.inter_bold, more.inter_italic, more.inter_bold_italic,
            bundled.jetbrains_mono_regular, more.mono_bold,  more.mono_italic,  more.mono_bold_italic,
        };
        for (data, 0..) |d, i| f.list[i] = try load(gpa, d);
        return f;
    }

    fn load(gpa: Allocator, data: []const u8) !*Loaded {
        const l = try gpa.create(Loaded);
        errdefer gpa.destroy(l);
        l.* = .{ .font = try Font.init(data) };
        l.kern = Kerning.init(data);
        l.pairs = try gpa.alloc(i16, pair_len * pair_len);
        @memset(l.pairs, no_pair);
        for (0..table_len) |cp| {
            const g = l.font.glyphIndex(@intCast(cp));
            l.glyph[cp] = g;
            l.advance[cp] = l.font.advance(g);
        }
        return l;
    }

    fn deinitFonts(f: *Fonts) void {
        f.cache.deinit();
        for (f.list) |l| if (l) |x| f.unload(x);
        for (f.web.items) |l| if (l) |x| f.unload(x);
        f.web.deinit(f.gpa);
        f.choices.deinit(f.gpa);
    }

    fn unload(f: *Fonts, x: *Loaded) void {
        f.gpa.free(x.pairs);
        f.gpa.free(x.owned);
        f.gpa.destroy(x);
    }

    /// Take a TrueType file a page brought, which now belongs to the fonts.
    pub fn add(f: *Fonts, data: []u8) !FontId {
        if (f.web.items.len >= first_choice - first_web) return error.TooManyFonts;
        const l = try load(f.gpa, data);
        errdefer {
            l.owned = &.{};
            f.unload(l);
        }
        l.owned = data;
        try f.web.append(f.gpa, l);
        return @intCast(first_web + f.web.items.len - 1);
    }

    pub fn remove(f: *Fonts, id: FontId) void {
        const slot = &f.web.items[id - first_web];
        if (slot.*) |x| f.unload(x);
        slot.* = null;
    }

    /// `parts` must outlive the choice.
    pub fn choose(f: *Fonts, parts: []const Part, base: FontId) !FontId {
        const c: Choice = .{ .parts = parts, .base = base };
        for (f.choices.items, 0..) |*x, i| if (x.* == null) {
            x.* = c;
            return @intCast(first_choice + i);
        };
        if (f.choices.items.len >= first_choice) return error.TooManyFonts;
        try f.choices.append(f.gpa, c);
        return @intCast(first_choice + f.choices.items.len - 1);
    }

    pub fn unchoose(f: *Fonts, id: FontId) void {
        f.choices.items[id - first_choice] = null;
    }

    fn choiceOf(f: *const Fonts, id: FontId) ?Choice {
        return if (id < first_choice) null else f.choices.items[id - first_choice];
    }

    /// The font itself; for a choice, the one its spaces and height come from.
    fn loaded(f: *const Fonts, id_in: FontId) *Loaded {
        var id = id_in;
        if (f.choiceOf(id)) |c| {
            id = c.base;
            for (c.parts) |p| if (covers(p.ranges, ' ')) {
                id = p.font;
                break;
            };
        }
        return if (id < first_web) f.list[id].? else f.web.items[id - first_web].?;
    }

    fn covers(ranges: []const Range, cp: u21) bool {
        if (ranges.len == 0) return true;
        for (ranges) |r| if (cp >= r[0] and cp <= r[1]) return true;
        return false;
    }

    pub fn deinit(f: *Fonts) void {
        f.deinitFonts();
        const gpa = f.gpa;
        gpa.destroy(f);
    }

    /// Use `data` (which must outlive the fonts) for characters the bundled fonts lack.
    pub fn setFallback(f: *Fonts, data: []const u8) !void {
        if (f.list[fallback_id] == null) f.list[fallback_id] = try load(f.gpa, data);
    }

    /// The glyph for `cp` in `id`, or in the first other font that has one. Glyph 0 of `id`,
    /// the empty box, when none does.
    pub fn glyphFor(f: *const Fonts, id: FontId, cp: u21) Glyph {
        if (f.choiceOf(id)) |c| {
            for (c.parts) |p| if (covers(p.ranges, cp)) {
                const l = f.loaded(p.font);
                const g = if (cp < table_len) l.glyph[cp] else l.font.glyphIndex(cp);
                if (g != 0) return .{ .font = p.font, .gid = g };
            };
            return f.glyphFor(c.base, cp);
        }
        const l = f.loaded(id);
        const g = if (cp < table_len) l.glyph[cp] else l.font.glyphIndex(cp);
        if (g != 0 or cp < 0x20) return .{ .font = id, .gid = g };
        const style = id % 4;
        for ([_]FontId{ 4 + style, 8 + style, style, fallback_id }) |o| {
            if (o == id) continue;
            const x = f.list[o] orelse continue;
            const og = x.font.glyphIndex(cp);
            if (og != 0) return .{ .font = o, .gid = og };
        }
        return .{ .font = id, .gid = 0 };
    }

    /// The outlines of one of the fonts, for drawing letters at any size and angle.
    pub fn outlines(f: *const Fonts, id: FontId) ?*const Font {
        return &f.loaded(id).font;
    }

    pub fn has(f: *const Fonts, id: FontId, cp: u21) bool {
        return f.glyphFor(id, cp).gid != 0;
    }

    pub fn advanceOf(f: *const Fonts, g: Glyph, px: f32) f32 {
        const l = f.loaded(g.font);
        return @as(f32, @floatFromInt(l.font.advance(g.gid))) * px / @as(f32, @floatFromInt(l.font.units_per_em));
    }

    /// Kerning between two characters drawn in the same font, in pixels.
    pub fn kerning(f: *const Fonts, a_cp: u21, a: Glyph, b_cp: u21, b: Glyph, px: f32) f32 {
        if (a.font != b.font) return 0;
        const l = f.loaded(a.font);
        const upm: f32 = @floatFromInt(l.font.units_per_em);
        if (inPairs(a_cp) and inPairs(b_cp)) {
            const at = (a_cp - first_pair) * pair_len + (b_cp - first_pair);
            if (l.pairs[at] == no_pair) l.pairs[at] = pairValue(l, a.gid, b.gid);
            return if (l.pairs[at] == 0) 0 else @as(f32, @floatFromInt(l.pairs[at])) * px / upm;
        }
        return @as(f32, @floatFromInt(pairValue(l, a.gid, b.gid))) * px / upm;
    }

    fn inPairs(cp: u21) bool {
        return cp >= first_pair and cp < first_pair + pair_len;
    }

    fn pairValue(l: *const Loaded, a: u16, b: u16) i16 {
        const v = if (l.kern.count > 0) l.kern.pair(a, b) else l.font.kerning(a, b);
        return if (v == no_pair) 0 else v;
    }

    pub fn metrics(f: *const Fonts, id: FontId, px: f32) Metrics {
        const font = &f.loaded(id).font;
        const s = px / @as(f32, @floatFromInt(font.units_per_em));
        return .{
            .ascent = @as(f32, @floatFromInt(font.ascender)) * s,
            .descent = @as(f32, @floatFromInt(-@as(i32, font.descender))) * s,
            .gap = @as(f32, @floatFromInt(font.line_gap)) * s,
        };
    }

    /// Width of `s` at `px` pixels per em, with `spacing` after each character.
    pub fn width(f: *const Fonts, id: FontId, px: f32, s: []const u8, spacing: f32) f32 {
        var it: Iterator = .init(f, id, px, s, spacing);
        while (it.next()) |_| {}
        return it.x;
    }

    pub fn bitmap(f: *Fonts, g: Glyph, px: f32, subpx: u2) !zfont.atlas.Entry {
        const face: zfont.text.Face = .{ .font = &f.loaded(g.font).font, .px = px };
        return f.cache.glyph(g.font, face, g.gid, subpx);
    }

    pub fn page(f: *const Fonts, n: u16) []const u8 {
        return f.cache.atlas.pageData(n);
    }

    pub fn pageStride(f: *const Fonts) u32 {
        return f.cache.atlas.page_size;
    }
};

/// Walks text glyph by glyph, keeping the pen.
pub const Iterator = struct {
    f: *const Fonts,
    id: FontId,
    px: f32,
    spacing: f32,
    utf8: zfont.text.Utf8,
    /// Pen after everything returned so far.
    x: f32 = 0,
    prev: ?struct { cp: u21, g: Glyph } = null,

    pub const Item = struct { cp: u21, g: Glyph, x: f32, at: usize };

    pub fn init(f: *const Fonts, id: FontId, px: f32, s: []const u8, spacing: f32) Iterator {
        return .{ .f = f, .id = id, .px = px, .spacing = spacing, .utf8 = .init(s) };
    }

    pub fn next(it: *Iterator) ?Item {
        const at = it.utf8.i;
        const cp = it.utf8.next() orelse return null;
        if (invisible(cp)) return .{ .cp = cp, .g = it.f.glyphFor(it.id, ' '), .x = it.x, .at = at };
        const g = it.f.glyphFor(it.id, cp);
        if (it.prev) |p| it.x += it.f.kerning(p.cp, p.g, cp, g, it.px);
        const x = it.x;
        const l = it.f.loaded(g.font);
        const adv = if (cp < table_len and l.glyph[cp] == g.gid) l.advance[cp] else l.font.advance(g.gid);
        // A combining mark sits on the character before it and takes no room.
        const mark = zfont.text.cellWidth(cp) == 0 and cp >= 0x300;
        if (!mark) it.x += @as(f32, @floatFromInt(adv)) * it.px / @as(f32, @floatFromInt(l.font.units_per_em)) + it.spacing;
        it.prev = .{ .cp = cp, .g = g };
        return .{ .cp = cp, .g = g, .x = x, .at = at };
    }
};

/// Characters that take no room and draw nothing.
fn invisible(cp: u21) bool {
    return switch (cp) {
        0x00AD, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFE00...0xFE0F, 0xFEFF => true,
        else => cp < 0x20,
    };
}

// ---- GPOS kerning ----------------------------------------------------------------------------------

/// Pair kerning from a font's GPOS table: the `kern` feature's pair-adjustment lookups. Every
/// read is bounds-checked; a table that runs out gives no kerning.
pub const Kerning = struct {
    gpos: []const u8 = &.{},
    /// Pair-adjustment subtables, in lookup order. `last` marks the end of a lookup.
    subs: [32]struct { off: u32, last: bool } = undefined,
    count: usize = 0,

    fn at16(d: []const u8, off: usize) u16 {
        return if (off + 2 <= d.len) std.mem.readInt(u16, d[off..][0..2], .big) else 0;
    }

    fn at32(d: []const u8, off: usize) u32 {
        return if (off + 4 <= d.len) std.mem.readInt(u32, d[off..][0..4], .big) else 0;
    }

    pub fn init(data: []const u8) Kerning {
        var k: Kerning = .{};
        for (0..at16(data, 4)) |i| {
            const rec = 12 + i * 16;
            if (rec + 16 > data.len) return k;
            if (!std.mem.eql(u8, data[rec..][0..4], "GPOS")) continue;
            const off = at32(data, rec + 8);
            const len = at32(data, rec + 12);
            if (off > data.len or len > data.len - off) return k;
            k.gpos = data[off..][0..len];
        }
        const d = k.gpos;
        if (d.len < 10) return k;
        const scripts = at16(d, 4);
        const features = at16(d, 6);
        const lookups = at16(d, 8);
        // The Latin script's default language, or the default script's.
        var script: usize = 0;
        for (0..at16(d, scripts)) |i| {
            const rec = @as(usize, scripts) + 2 + i * 6;
            if (rec + 6 > d.len) return k;
            const tag = d[rec..][0..4];
            const latin = std.mem.eql(u8, tag, "latn");
            if (latin or (script == 0 and std.mem.eql(u8, tag, "DFLT"))) script = @as(usize, scripts) + at16(d, rec + 4);
        }
        if (script == 0 or at16(d, script) == 0) return k;
        const lang = script + at16(d, script);
        for (0..at16(d, lang + 4)) |i| {
            const feature = at16(d, lang + 6 + i * 2);
            const rec = @as(usize, features) + 2 + @as(usize, feature) * 6;
            if (rec + 6 > d.len or !std.mem.eql(u8, d[rec..][0..4], "kern")) continue;
            const f = @as(usize, features) + at16(d, rec + 4);
            for (0..at16(d, f + 2)) |j| {
                const index = at16(d, f + 4 + j * 2);
                const lookup = @as(usize, lookups) + at16(d, @as(usize, lookups) + 2 + @as(usize, index) * 2);
                k.addLookup(lookup);
            }
        }
        return k;
    }

    fn addLookup(k: *Kerning, lookup: usize) void {
        const d = k.gpos;
        const kind = at16(d, lookup);
        const before = k.count;
        for (0..at16(d, lookup + 4)) |i| {
            if (k.count == k.subs.len) break;
            var sub = lookup + at16(d, lookup + 6 + i * 2);
            var t = kind;
            if (t == 9) {
                t = at16(d, sub + 2);
                sub += at32(d, sub + 4);
            }
            if (t != 2 or sub >= d.len) continue;
            k.subs[k.count] = .{ .off = @intCast(sub), .last = false };
            k.count += 1;
        }
        if (k.count > before) k.subs[k.count - 1].last = true;
    }

    pub fn pair(k: *const Kerning, a: u16, b: u16) i16 {
        var total: i32 = 0;
        var i: usize = 0;
        while (i < k.count) : (i += 1) {
            if (k.subtable(k.subs[i].off, a, b)) |v| {
                total += v;
                // One subtable of a lookup applies; move on to the next lookup.
                while (!k.subs[i].last) i += 1;
            }
        }
        return @intCast(std.math.clamp(total, -20000, 20000));
    }

    /// The advance change this subtable gives, or null when it says nothing about the pair.
    fn subtable(k: *const Kerning, off: usize, a: u16, b: u16) ?i16 {
        const d = k.gpos;
        const cov = coverage(d, off + at16(d, off + 2), a) orelse return null;
        const vf1 = at16(d, off + 4);
        const vf2 = at16(d, off + 6);
        const size1 = 2 * @as(usize, @popCount(vf1));
        const size2 = 2 * @as(usize, @popCount(vf2));
        // Where the x advance sits among the fields the format names.
        const adv: ?usize = if (vf1 & 4 != 0) 2 * @as(usize, @popCount(vf1 & 3)) else null;
        switch (at16(d, off)) {
            1 => {
                if (cov >= at16(d, off + 8)) return null;
                const set = off + at16(d, off + 10 + @as(usize, cov) * 2);
                const rec = 2 + size1 + size2;
                var lo: usize = 0;
                var hi: usize = at16(d, set);
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    const g = at16(d, set + 2 + mid * rec);
                    if (g == b) return if (adv) |x| @bitCast(at16(d, set + 2 + mid * rec + 2 + x)) else 0;
                    if (g < b) lo = mid + 1 else hi = mid;
                }
                return null;
            },
            2 => {
                const c1 = class(d, off + at16(d, off + 8), a);
                const c2 = class(d, off + at16(d, off + 10), b);
                const n1 = at16(d, off + 12);
                const n2 = at16(d, off + 14);
                if (c1 >= n1 or c2 >= n2) return null;
                const rec = off + 16 + (@as(usize, c1) * n2 + c2) * (size1 + size2);
                return if (adv) |x| @bitCast(at16(d, rec + x)) else 0;
            },
            else => return null,
        }
    }

    fn coverage(d: []const u8, off: usize, g: u16) ?u16 {
        const n = at16(d, off + 2);
        const ranges = at16(d, off) == 2;
        var lo: usize = 0;
        var hi: usize = n;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (ranges) {
                const r = off + 4 + mid * 6;
                if (g < at16(d, r)) {
                    hi = mid;
                } else if (g > at16(d, r + 2)) {
                    lo = mid + 1;
                } else return at16(d, r + 4) +% (g - at16(d, r));
            } else {
                const v = at16(d, off + 4 + mid * 2);
                if (v == g) return @intCast(mid);
                if (v < g) lo = mid + 1 else hi = mid;
            }
        }
        return null;
    }

    fn class(d: []const u8, off: usize, g: u16) u16 {
        if (at16(d, off) == 1) {
            const start = at16(d, off + 2);
            if (g < start or g - start >= at16(d, off + 4)) return 0;
            return at16(d, off + 6 + @as(usize, g - start) * 2);
        }
        var lo: usize = 0;
        var hi: usize = at16(d, off + 2);
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const r = off + 4 + mid * 6;
            if (g < at16(d, r)) {
                hi = mid;
            } else if (g > at16(d, r + 2)) {
                lo = mid + 1;
            } else return at16(d, r + 4);
        }
        return 0;
    }
};

// ---- tests -------------------------------------------------------------------------------------------

const testing = std.testing;

test "family names map onto the bundled fonts" {
    try testing.expectEqual(Family.sans, familyOf(&.{ "no such font", "helvetica neue", "serif" }));
    try testing.expectEqual(Family.mono, familyOf(&.{"ibm plex mono"}));
    try testing.expectEqual(Family.serif, familyOf(&.{"no such font"}));
    try testing.expectEqual(Family.sans, familyOf(&.{"noto sans"}));
}

test "widths, kerning and fallback" {
    const f = try Fonts.init(testing.allocator);
    defer f.deinit();
    const serif = fontId(.serif, false, false);
    // Liberation Serif has the advances of Times New Roman: 'a' 909, 'V' 1479 of 2048.
    try testing.expectApproxEqAbs(@as(f32, 909.0 / 128.0), f.width(serif, 16, "a", 0), 0.001);
    const sans = fontId(.sans, false, false);
    const apart = f.width(sans, 100, "A", 0) + f.width(sans, 100, "V", 0);
    try testing.expect(f.width(sans, 100, "AV", 0) < apart - 2);
    try testing.expect(f.width(serif, 100, "AV", 0) < f.width(serif, 100, "A", 0) + f.width(serif, 100, "V", 0) - 2);
    try testing.expectApproxEqAbs(f.width(sans, 10, "ab", 0) + 6, f.width(sans, 10, "ab", 3), 0.001);
    // Monospace never kerns.
    const mono = fontId(.mono, false, false);
    try testing.expectApproxEqAbs(4 * f.width(mono, 10, "A", 0), f.width(mono, 10, "AVA.", 0), 0.001);
    inline for (.{ Family.serif, Family.sans, Family.mono }) |k| {
        try testing.expectApproxEqAbs(unitsOf(k).zero * 1000, f.width(fontId(k, false, false), 1000, "0", 0), 1);
    }
    // A zero-width space and a soft hyphen take no room.
    try testing.expectApproxEqAbs(f.width(mono, 10, "ab", 0), f.width(mono, 10, "a\u{200B}\u{AD}b", 0), 0.001);
    // The command-key sign is not in the serif font.
    try testing.expect(f.glyphFor(serif, 0x2318).font != serif);
}
