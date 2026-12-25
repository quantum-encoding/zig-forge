//! Characters to glyphs, choosing between composed and decomposed forms by what the font has.
//!
//! Like Unicode normalization in three passes (decompose, order marks, compose), but a step is
//! only taken when the font can show the result. Canonically equivalent texts come out alike
//! wherever the font allows it.
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const GlyphInfo = buf.GlyphInfo;
const Font = @import("face.zig").Font;
const Plan = @import("plan.zig").Plan;
const unicode = @import("unicode.zig");

/// A longer run of marks is left in the order it came: sorting is quadratic.
const max_combining = 32;

const Context = struct {
    plan: *const Plan,
    font: *const Font,
    b: *Buffer,

    fn setGlyph(c: *const Context, i: *GlyphInfo) void {
        i.nominal = c.font.glyph(i.glyph) orelse c.b.not_found;
    }

    fn output(c: *const Context, cp: u32, glyph: u32) void {
        const b = c.b;
        b.cur().nominal = glyph;
        b.outputGlyph(cp);
        if (b.ok) b.setUnicodeProps(b.prev());
    }

    fn pass(c: *const Context, glyph: u32) void {
        c.b.cur().nominal = glyph;
        c.b.nextGlyph();
    }

    /// Output the decomposition of `cp` as far as the font goes; false if it has none of it.
    /// Recursion ends because canonical decompositions do (at most four steps).
    fn decompose(c: *const Context, cp: u32, shortest: bool) bool {
        const d = c.plan.shaper.decompose(cp) orelse return false;
        const b_glyph = if (d.b != 0) c.font.glyph(d.b) orelse return false else 0;
        const a_glyph = c.font.glyph(d.a);
        if (!(shortest and a_glyph != null) and d.a != cp and c.decompose(d.a, shortest)) {
            if (d.b != 0) c.output(d.b, b_glyph);
            return true;
        }
        c.output(d.a, a_glyph orelse return false);
        if (d.b != 0) c.output(d.b, b_glyph);
        return true;
    }

    fn decomposeCurrent(c: *const Context, shortest: bool) void {
        const b = c.b;
        const cp = b.cur().glyph;
        const own = c.font.glyph(cp);
        if (shortest) if (own) |g| return c.pass(g);
        if (c.decompose(cp, shortest)) return b.skipGlyph();
        if (own) |g| return c.pass(g);
        if (b.cur().isSpace()) {
            const kind = unicode.spaceKind(cp);
            if (kind != .none) if (c.font.glyph(' ') orelse b.invisible) |g| {
                b.cur().setSpaceKind(kind);
                c.pass(g);
                b.scratch.has_space_fallback = true;
                return;
            };
        }
        // The one no-break character besides the spaces: show the hyphen it is.
        if (cp == 0x2011) if (c.font.glyph(0x2010)) |g| return c.pass(g);
        c.pass(b.not_found);
    }

    /// A cluster with variation selectors is mapped as it stands.
    fn selectors(c: *const Context, end: usize) void {
        const b = c.b;
        while (b.idx + 1 < end and b.ok) {
            const selector = b.info[b.idx + 1].glyph;
            if (!unicode.isVariationSelector(selector)) {
                c.setGlyph(b.cur());
                b.nextGlyph();
                continue;
            }
            const cp = b.cur().glyph;
            const g: ?u32 = switch (c.font.face.cmap.variation(cp, selector)) {
                .glyph => |g| g,
                .default => c.font.glyph(cp),
                .none => null,
            };
            if (g) |v| {
                b.cur().nominal = v;
                b.replaceGlyphs(2, &.{cp});
            } else {
                // The font's rules may still know what to do with the pair.
                c.setGlyph(b.cur());
                b.nextGlyph();
                b.scratch.has_variation_fallback = true;
                b.cur().setStraySelector(true);
                if (b.not_found_variation_selector != null) b.cur().clearIgnorable();
                c.setGlyph(b.cur());
                b.nextGlyph();
            }
            while (b.idx < end and b.ok and unicode.isVariationSelector(b.cur().glyph)) {
                c.setGlyph(b.cur());
                b.nextGlyph();
            }
        }
        if (b.idx < end and b.ok) {
            c.setGlyph(b.cur());
            b.nextGlyph();
        }
    }
};

fn classKey(i: GlyphInfo) u8 {
    return i.cc();
}

pub fn normalize(plan: *const Plan, font: *const Font, b: *Buffer) void {
    if (b.len == 0) return;
    const c: Context = .{ .plan = plan, .font = font, .b = b };
    const mode = plan.shaper.normalization;
    const always_short = mode == .none;
    const may_short = mode != .composed_no_short_circuit;

    // 1. Decompose.
    var simple = true;
    b.clearOutput();
    const count = b.len;
    while (b.idx < count and b.ok) {
        var end = b.idx + 1;
        while (end < count and !b.info[end].isUnicodeMark()) end += 1;
        // Leave the marks a base.
        if (end < count) end -= 1;
        while (b.idx < end and b.ok) c.decomposeCurrent(may_short);
        if (b.idx == count or !b.ok) break;
        simple = false;
        end = b.idx + 1;
        while (end < count and b.info[end].isUnicodeMark()) end += 1;
        const has_selector = for (b.info[b.idx..end]) |i| {
            if (unicode.isVariationSelector(i.glyph)) break true;
        } else false;
        if (has_selector) c.selectors(end) else while (b.idx < end and b.ok) c.decomposeCurrent(always_short);
    }
    if (b.ok and b.out_len != count) simple = false;
    b.sync();
    if (!b.ok) return;

    // 2. Order marks.
    if (!simple) {
        var i: usize = 0;
        while (i < b.len) : (i += 1) {
            if (b.info[i].cc() == 0) continue;
            var end = i + 1;
            while (end < b.len and b.info[end].cc() != 0) end += 1;
            if (end - i <= max_combining) {
                b.sort(i, end, classKey);
                if (plan.shaper.reorder_marks) |f| f(b, i, end);
            }
            i = end;
        }
    }
    if (b.scratch.has_cgj and b.len > 2) {
        // A CGJ that kept no marks apart can be skipped by lookups like other ignorables.
        for (1..b.len - 1) |i| {
            if (b.info[i].glyph != 0x034F) continue;
            const after = b.info[i + 1].cc();
            if (after == 0 or b.info[i - 1].cc() <= after) b.info[i].unhide();
        }
    }

    // 3. Compose.
    if (simple or mode == .none) return;
    b.clearOutput();
    const len = b.len;
    var starter: usize = 0;
    b.nextGlyph();
    while (b.idx < len and b.ok) {
        const o = b.out();
        const cur = b.cur().*;
        // Only marks are composed: Hangul fonts do not mean jamo and syllables to mix.
        if (cur.isUnicodeMark() and (starter == b.out_len - 1 or b.prev().cc() < cur.cc())) {
            if (plan.shaper.compose(plan, o[starter].glyph, cur.glyph)) |whole| {
                if (font.glyph(whole)) |g| {
                    b.nextGlyph();
                    if (!b.ok) break;
                    b.mergeOutClusters(starter, b.out_len);
                    b.out_len -= 1;
                    const s = &b.out()[starter];
                    s.glyph = whole;
                    s.nominal = g;
                    b.setUnicodeProps(s);
                    continue;
                }
            }
        }
        b.nextGlyph();
        if (!b.ok) break;
        if (b.prev().cc() == 0) starter = b.out_len - 1;
    }
    b.sync();
}
