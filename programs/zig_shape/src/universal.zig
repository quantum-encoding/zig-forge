//! The Universal Shaping Engine: every other script with reordering or stacking, from Tibetan
//! and Sinhala to Kawi, driven by one syllable grammar.
const std = @import("std");
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const GlyphInfo = buf.GlyphInfo;
const Props = buf.Props;
const plan_mod = @import("plan.zig");
const Plan = plan_mod.Plan;
const Builder = plan_mod.Builder;
const shapers = @import("shapers.zig");
const arabic = @import("arabic.zig");
const Font = @import("face.zig").Font;
const syllabic = @import("syllabic.zig");
const ucd = @import("ucd/syllables.zig");
const Use = ucd.Use;
const Kind = ucd.use.Kind;
const data_mod = @import("data.zig");
const Tag = data_mod.Tag;
const tag = data_mod.tag;

pub const shaper: shapers.Shaper = .{
    .collect = collect,
    .create = create,
    .preprocess = syllabic.vowelConstraints,
    .compose = shapers.composeUnlessMark,
    .setup_masks = setupMasks,
    .normalization = .composed_no_short_circuit,
    .zero_marks = .gdef_early,
    .fallback_position = false,
};

pub const Data = struct {
    rphf: u32,
    /// Letters of these scripts join; their forms come from the Arabic shaper's rules.
    arabic: ?arabic.Data = null,
};

/// Forms by place in the word, for scripts whose letters do not join.
const forms = [4]Tag{ tag("isol"), tag("init"), tag("medi"), tag("fina") };
const Form = enum(u2) { isol, init, medi, fina };

fn collect(b: *Builder) Builder.Error!void {
    const zwj: Builder.Flags = .{ .manual_zwj = true, .per_syllable = true };
    try b.pause(setupSyllables);
    for ([_]Tag{ tag("locl"), tag("ccmp"), tag("nukt") }) |t| try b.enable(t, .{ .per_syllable = true });
    try b.enable(tag("akhn"), zwj);
    try b.pause(clearSubstituted);
    try b.add(tag("rphf"), zwj, 1);
    try b.pause(recordRepha);
    try b.pause(clearSubstituted);
    try b.enable(tag("pref"), zwj);
    try b.pause(recordPref);
    for ([_]Tag{ tag("rkrf"), tag("abvf"), tag("blwf"), tag("half"), tag("pstf"), tag("vatu"), tag("cjct") }) |t| try b.enable(t, zwj);
    try b.pause(reorder);
    try b.pause(null);
    for (forms) |t| try b.add(t, .{}, 1);
    try b.pause(null);
    for ([_]Tag{ tag("abvs"), tag("blws"), tag("haln"), tag("pres"), tag("psts") }) |t| try b.enable(t, .{ .manual_zwj = true });
}

fn create(p: *const Plan) Plan.Error!shapers.Data {
    return .{ .universal = .{
        .rphf = p.oneMask(tag("rphf")),
        .arabic = if (arabic.joins(p.props.script)) try arabic.createData(p) else null,
    } };
}

fn setupMasks(p: *const Plan, _: *const Font, b: *Buffer) void {
    if (p.shaper_data.universal.arabic) |*a| arabic.setMasks(p, a, b);
    for (b.text()) |*i| i.category = ucd.use_category.get(i.glyph);
}

/// The grammar does not see CGJ and its like, nor a ZWNJ before a mark.
fn included(b: *const Buffer, i: usize) bool {
    const c = b.info[i].category;
    if (c == Use.CGJ) return false;
    if (c == Use.ZWNJ) {
        for (b.info[i + 1 .. b.len]) |g| {
            if (g.category != Use.CGJ) return !g.isUnicodeMark();
        }
    }
    return true;
}

fn setupSyllables(p: *const Plan, _: *const Font, b: *Buffer) void {
    syllabic.find(b, ucd.use, included);
    syllabic.settle(b);
    repha(p.shaper_data.universal.rphf, b);
    if (p.shaper_data.universal.arabic == null) places(p, b);
}

fn repha(mask: u32, b: *Buffer) void {
    if (mask == 0) return;
    var start: usize = 0;
    while (start < b.len) {
        const end = syllabic.next(b, start);
        const n = if (b.info[start].category == Use.R) 1 else @min(3, end - start);
        for (b.info[start .. start + n]) |*i| i.mask |= mask;
        start = end;
    }
}

/// Give each syllable the form for its place in the word.
fn places(p: *const Plan, b: *Buffer) void {
    var masks: [4]u32 = undefined;
    var all: u32 = 0;
    for (&masks, forms) |*m, t| {
        m.* = p.oneMask(t);
        // On every glyph by the caller's wish: not ours to place.
        if (m.* == p.global_mask) m.* = 0;
        all |= m.*;
    }
    if (all == 0) return;
    const info = b.info;
    var last_start: usize = 0;
    var last: ?Form = null;
    var start: usize = 0;
    while (start < b.len) {
        const end = syllabic.next(b, start);
        defer start = end;
        var kind: Kind = @fromBackingInt(@intCast(info[start].syllable & 0x0F));
        var base = start;
        if (info[base].category == Use.R or info[base].category == Use.CS) base += 1;
        // A generic base takes marks but is no part of a word.
        if (base < end and info[base].category == Use.GB) kind = .non_cluster;
        switch (kind) {
            .hieroglyph_cluster, .non_cluster, .symbol_cluster => {
                if (last != null) b.unsafeToConcat(last_start, end);
                last = null;
            },
            else => {
                const follows = last == .fina or last == .isol;
                b.unsafeToConcat(last_start, end);
                if (follows) {
                    b.unsafeToBreak(last_start, end);
                    const f: Form = if (last == .fina) .medi else .init;
                    for (info[last_start..start]) |*i| i.mask = (i.mask & ~all) | masks[@backingInt(f)];
                }
                last = if (follows) .fina else .isol;
                for (info[start..end]) |*i| i.mask = (i.mask & ~all) | masks[@backingInt(last.?)];
            },
        }
        last_start = start;
        for (info[start..end]) |i| if (i.category == Use.ZWNJ) {
            last = null;
            break;
        };
    }
}

fn clearSubstituted(_: *const Plan, _: *const Font, b: *Buffer) void {
    for (b.text()) |*i| i.glyph_props &= ~Props.substituted;
}

/// Whatever `rphf` made is a repha from here on.
fn recordRepha(p: *const Plan, _: *const Font, b: *Buffer) void {
    const mask = p.shaper_data.universal.rphf;
    if (mask == 0) return;
    var start: usize = 0;
    while (start < b.len) {
        const end = syllabic.next(b, start);
        for (b.info[start..end]) |*i| {
            if (i.mask & mask == 0) break;
            if (i.substituted()) {
                i.category = Use.R;
                break;
            }
        }
        start = end;
    }
}

/// Whatever `pref` made behaves like a left vowel sign.
fn recordPref(_: *const Plan, _: *const Font, b: *Buffer) void {
    var start: usize = 0;
    while (start < b.len) {
        const end = syllabic.next(b, start);
        for (b.info[start..end]) |*i| if (i.substituted()) {
            i.category = Use.VPre;
            break;
        };
        start = end;
    }
}

fn reorder(_: *const Plan, font: *const Font, b: *Buffer) void {
    syllabic.insertDottedCircles(font, b, .{
        .broken = @backingInt(Kind.broken_cluster),
        .category = Use.B,
        .repha = Use.R,
    });
    var start: usize = 0;
    while (start < b.len) {
        const end = syllabic.next(b, start);
        syllable(b, start, end);
        start = end;
    }
}

fn isHalant(i: GlyphInfo) bool {
    return !i.ligated() and (i.category == Use.H or i.category == Use.HVM or i.category == Use.IS);
}

fn isPostBase(i: GlyphInfo) bool {
    return switch (i.category) {
        Use.FAbv, Use.FBlw, Use.FPst, Use.FMAbv, Use.FMBlw, Use.FMPst, Use.MAbv, Use.MBlw, Use.MPst, Use.MPre => true,
        Use.VAbv, Use.VBlw, Use.VPst, Use.VPre, Use.VMAbv, Use.VMBlw, Use.VMPst, Use.VMPre => true,
        else => isHalant(i),
    };
}

fn syllable(b: *Buffer, start: usize, end: usize) void {
    const info = b.info;
    const kind: Kind = @fromBackingInt(@intCast(info[start].syllable & 0x0F));
    switch (kind) {
        .virama_terminated_cluster, .sakot_terminated_cluster, .standard_cluster, .symbol_cluster, .broken_cluster => {},
        else => return,
    }
    // A repha goes back, to just before the first glyph after the base.
    if (info[start].category == Use.R and end - start > 1) {
        for (start + 1..end) |i| {
            const post = isPostBase(info[i]);
            if (!post and i != end - 1) continue;
            const to = if (post) i - 1 else i;
            b.mergeClusters(start, to + 1);
            b.rotateLeft(start, to);
            break;
        }
    }
    // Left signs go forward, to the start or to just after the last halant.
    var to = start;
    for (start..end) |i| {
        if (isHalant(info[i])) {
            to = i + 1;
        } else if ((info[i].category == Use.VPre or info[i].category == Use.VMPre) and info[i].ligComp() == 0 and to < i) {
            // Of a sign split in pieces only the first one moves.
            b.mergeClusters(to, i + 1);
            b.rotateRight(to, i);
        }
    }
}
