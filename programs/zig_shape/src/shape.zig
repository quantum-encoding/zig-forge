//! Shaping a run: characters in, positioned glyphs out.
const std = @import("std");
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const GlyphInfo = buf.GlyphInfo;
const Flags = buf.Flags;
const Props = buf.Props;
const Font = @import("face.zig").Font;
const Plan = @import("plan.zig").Plan;
const unicode = @import("unicode.zig");
const bidi = @import("bidi.zig");
const normalize = @import("normalize.zig");
const fallback = @import("fallback.zig");
const apply = @import("apply.zig");
const kern = @import("kern.zig");
const variations = @import("variations.zig");
const seg_ucd = @import("ucd/segment.zig");

pub const Error = error{
    OutOfMemory,
    /// The font's rules cost more than the budget for a text of this length allows. The buffer
    /// holds glyphs, but not all lookups ran.
    TooComplex,
};

/// Shape the text in `b`, which must be one run of the plan's script and direction. Glyphs
/// come out left to right (or top to bottom), whatever the direction of the text.
pub fn shape(plan: *const Plan, font: *const Font, b: *Buffer) Error!void {
    b.enter();
    b.script = plan.props.script;
    b.direction = plan.props.direction;
    // Positions exist even for an empty buffer or a failed run.
    if (!b.ensure(b.len)) return error.OutOfMemory;

    setProperties(plan, b);
    insertDottedCircle(font, b);
    if (b.scratch.has_continuations) {
        var start: usize = 0;
        while (start < b.len) {
            const end = b.graphemeEnd(start);
            b.mergeGraphemeClusters(start, end);
            start = end;
        }
    }
    nativeDirection(b);
    if (plan.shaper.preprocess) |f| f(plan, font, b);

    substitute(plan, font, b);
    position(plan, font, b);
    finish(plan, font, b);
    propagateFlags(b);
    b.direction = plan.props.direction;
    if (b.oom) return error.OutOfMemory;
    if (!b.ok) return error.TooComplex;
}

fn isRegionalIndicator(u: u32) bool {
    return u >= 0x1F1E6 and u <= 0x1F1FF;
}

/// Unicode properties, and which characters continue the grapheme before them, so that turning
/// the text around does not take graphemes apart.
fn setProperties(plan: *const Plan, b: *Buffer) void {
    const info = b.text();
    var i: usize = 0;
    while (i < info.len) : (i += 1) {
        const g = &info[i];
        g.mask = plan.global_mask;
        b.setUnicodeProps(g);
        if (g.glyph < 0x80) continue;
        switch (g.gc()) {
            .ll, .lu, .lt, .lo, .zs => continue,
            else => {},
        }
        const u = g.glyph;
        if (g.gc() == .sk and u >= 0x1F3FB and u <= 0x1F3FF) {
            b.setContinuation(g);
        } else if (i > 0 and isRegionalIndicator(u)) {
            if (isRegionalIndicator(info[i - 1].glyph) and !info[i - 1].isContinuation()) b.setContinuation(g);
        } else if (g.isZwj()) {
            b.setContinuation(g);
            if (i + 1 < info.len and seg_ucd.grapheme.get(info[i + 1].glyph).pict) {
                i += 1;
                info[i].mask = plan.global_mask;
                b.setUnicodeProps(&info[i]);
                b.setContinuation(&info[i]);
            }
        } else switch (u) {
            // Halfwidth voicing marks, and the tags of flag sequences.
            0xFF9E, 0xFF9F, 0xE0020...0xE007F => b.setContinuation(g),
            0x2044 => b.scratch.has_fraction_slash = true,
            else => {},
        }
    }
}

fn insertDottedCircle(font: *const Font, b: *Buffer) void {
    if (b.options.do_not_insert_dotted_circle or !b.options.bot or b.pre_context_len > 0) return;
    if (b.len == 0 or !b.info[0].isUnicodeMark() or font.glyph(0x25CC) == null) return;
    b.clearOutput();
    var g: GlyphInfo = .{ .glyph = 0x25CC, .cluster = b.cur().cluster, .mask = b.cur().mask };
    b.setUnicodeProps(&g);
    b.outputInfo(g);
    b.sync();
}

/// Lookups expect the direction the script is written in; the glyphs are turned back at the
/// end. Digits in right-to-left scripts are written left to right.
fn nativeDirection(b: *Buffer) void {
    const d = b.direction;
    if (d.horizontal()) {
        var native: buf.Direction = switch (unicode.horizontalDirection(b.script) orelse return) {
            .ltr => .ltr,
            .rtl => .rtl,
        };
        if (native == .rtl and d == .ltr) {
            var number = false;
            const letter = for (b.text()) |i| {
                if (unicode.isLetter(i.gc())) break true;
                if (i.gc() == .nd or isRegionalIndicator(i.glyph)) number = true;
            } else false;
            if (number and !letter) native = .ltr;
        }
        if (d == native) return;
    } else if (d == .ttb) return;
    b.reverseGraphemes();
    b.direction = d.reversed();
}

fn substitute(plan: *const Plan, font: *const Font, b: *Buffer) void {
    // Mirrored characters, or the feature for them; vertical forms.
    if (plan.props.direction.backward()) {
        for (b.text()) |*i| {
            const m = bidi.mirror(i.glyph);
            if (m != null and font.glyph(m.?) != null) i.glyph = m.? else i.mask |= plan.rtlm_mask;
        }
    }
    if (!plan.props.direction.horizontal() and !plan.has_vert) {
        for (b.text()) |*i| {
            const v = unicode.verticalForm(i.glyph) orelse continue;
            if (font.glyph(v) != null) i.glyph = v;
        }
    }
    normalize.normalize(plan, font, b);

    fractions(plan, b);
    if (plan.shaper.setup_masks) |f| f(plan, font, b);
    for (plan.user_features) |f| {
        if (f.start == 0 and f.end == std.math.maxInt(u32)) continue;
        const m = plan.feature(f.tag) orelse continue;
        // A later request for the whole text replaces one for a part.
        if (!m.global) b.setMasks(f.value << m.shift, m.mask, f.start, f.end);
    }
    if (plan.fallback_mark_positioning) fallback.classifyMarks(b);

    for (b.text()) |*i| {
        i.glyph = i.nominal;
        i.lig_props = 0;
        i.glyph_props = if (plan.fallback_glyph_classes)
            // Hidden marks count as bases: lookups that skip marks must not skip them.
            (if (i.gc() == .mn and !(i.unicode_props & 0x20 != 0)) Props.mark else Props.base)
        else
            plan.gdef.glyphProps(i.glyph);
    }
    plan.run(0, font, b);
}

fn fractions(plan: *const Plan, b: *Buffer) void {
    if (!b.scratch.has_fraction_slash or !plan.has_frac) return;
    const forward = !b.direction.backward();
    const num = plan.numr_mask | plan.frac_mask;
    const den = plan.frac_mask | plan.dnom_mask;
    const info = b.text();
    var i: usize = 0;
    while (i < info.len) : (i += 1) {
        if (info[i].glyph != 0x2044) continue;
        var start = i;
        var end = i + 1;
        while (start > 0 and info[start - 1].gc() == .nd) start -= 1;
        while (end < info.len and info[end].gc() == .nd) end += 1;
        if (start == i or end == i + 1) {
            if (start == i) b.unsafeToConcat(start, start + 1);
            if (end == i + 1) b.unsafeToConcat(end - 1, end);
            continue;
        }
        b.unsafeToBreak(start, end);
        for (info[start..i]) |*g| g.mask |= if (forward) num else den;
        info[i].mask |= plan.frac_mask;
        for (info[i + 1 .. end]) |*g| g.mask |= if (forward) den else num;
        i = end - 1;
    }
}

fn position(plan: *const Plan, font: *const Font, b: *Buffer) void {
    b.clearPositions();
    const horizontal = b.direction.horizontal();
    var sized = font.*;
    for (b.text(), b.positions()) |i, *p| {
        // With the budget gone, advances are those of the default instance.
        if (b.ops < 0) sized.coords = &.{};
        var work: usize = 0;
        defer b.charge(work / variations.work_per_unit);
        if (horizontal) {
            p.x_advance = sized.hAdvanceCounted(i.glyph, &work);
        } else {
            p.y_advance = sized.vAdvanceCounted(i.glyph, &work);
            const o = font.vOrigin(i.glyph);
            p.x_offset = 0 -| o[0];
            p.y_offset = 0 -| o[1];
        }
    }
    if (b.scratch.has_space_fallback) fallback.spaces(font, b);

    const adjust = plan.adjust_mark_positioning_when_zeroing and !b.direction.backward();
    if (plan.zero_marks and plan.shaper.zero_marks == .gdef_early) zeroMarks(b, adjust);
    if (plan.apply_gpos) plan.run(1, font, b);
    if (plan.apply_kern) kern.Kern.init(plan.face.kern).apply(font, b, plan.kern_mask, plan.apply_gpos);
    if (plan.zero_marks and plan.shaper.zero_marks == .gdef_late) zeroMarks(b, adjust);

    if (b.scratch.has_default_ignorables and !b.options.preserve_default_ignorables and !b.options.remove_default_ignorables) {
        for (b.text(), b.positions()) |i, *p| if (i.isIgnorable()) {
            p.x_advance = 0;
            p.y_advance = 0;
            if (horizontal) p.x_offset = 0 else p.y_offset = 0;
        };
    }
    apply.finishOffsets(b);
    if (plan.fallback_mark_positioning) fallback.placeMarks(font, b, adjust);
    if (b.direction.backward()) b.reverse();
}

fn zeroMarks(b: *Buffer, adjust: bool) void {
    for (b.text(), b.positions()) |i, *p| if (i.isMark()) {
        if (adjust) {
            p.x_offset -|= p.x_advance;
            p.y_offset -|= p.y_advance;
        }
        p.x_advance = 0;
        p.y_advance = 0;
    };
}

fn ignorable(i: GlyphInfo) bool {
    return i.isIgnorable();
}

fn finish(plan: *const Plan, font: *const Font, b: *Buffer) void {
    if (b.scratch.has_variation_fallback) if (b.not_found_variation_selector) |g| {
        for (b.text(), b.positions()) |*i, *p| if (i.isStraySelector()) {
            i.glyph = g;
            p.* = .{};
            i.setStraySelector(false);
        };
    };
    if (b.scratch.has_default_ignorables and !b.options.preserve_default_ignorables) {
        const invisible = b.invisible orelse font.glyph(' ');
        if (!b.options.remove_default_ignorables and invisible != null) {
            for (b.text()) |*i| if (i.isIgnorable()) {
                i.glyph = invisible.?;
            };
        } else b.deleteInPlace(ignorable);
    }
    if (plan.shaper.postprocess) |f| f(plan, font, b);
}

/// Give every glyph of a cluster the same flags.
fn propagateFlags(b: *Buffer) void {
    var keep = Flags.all;
    if (!b.options.produce_unsafe_to_concat) keep &= ~Flags.unsafe_to_concat;
    const tatweel = b.options.produce_safe_to_insert_tatweel;
    const info = b.text();
    var start: usize = 0;
    while (start < info.len) {
        var end = start;
        var mask: u32 = 0;
        while (end < info.len and info[end].cluster == info[start].cluster) : (end += 1) mask |= info[end].mask;
        if (tatweel) {
            // Where the text must not be broken nothing can be inserted, and where a tatweel
            // can go the text is not safe to break.
            if (mask & Flags.unsafe_to_break != 0) mask &= ~Flags.safe_to_insert_tatweel;
            if (mask & Flags.safe_to_insert_tatweel != 0) mask |= Flags.unsafe_to_break | Flags.unsafe_to_concat;
        }
        for (info[start..end]) |*i| i.mask = mask & keep;
        start = end;
    }
}
