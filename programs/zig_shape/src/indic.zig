//! Devanagari, Bengali, Gurmukhi, Gujarati, Oriya, Tamil, Telugu, Kannada and Malayalam.
//!
//! The syllable is found, its base consonant with it; characters are sorted into the order the
//! font's features expect; after the basic features have run, the parts that move visually (left
//! vowel signs, reph, the pre-base Ra) go to their final places. What makes a consonant a
//! below-base or post-base one is asked of the font itself. The rules are Microsoft's OpenType
//! specifications for these scripts where fonts follow them, and HarfBuzz's findings about
//! Uniscribe where they do not.
const std = @import("std");
const data_mod = @import("data.zig");
const Tag = data_mod.Tag;
const tag = data_mod.tag;
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const GlyphInfo = buf.GlyphInfo;
const unicode = @import("unicode.zig");
const plan_mod = @import("plan.zig");
const Plan = plan_mod.Plan;
const Builder = plan_mod.Builder;
const shapers = @import("shapers.zig");
const Font = @import("face.zig").Font;
const apply = @import("apply.zig");
const syllabic = @import("syllabic.zig");
const ucd = @import("ucd/syllables.zig");
const Cat = ucd.Cat;
const Pos = ucd.Pos;

pub const shaper: shapers.Shaper = .{
    .collect = collect,
    .override = override,
    .create = create,
    .preprocess = syllabic.vowelConstraints,
    .decompose = decompose,
    .compose = compose,
    .setup_masks = setupMasks,
    .normalization = .composed_no_short_circuit,
    .zero_marks = .none,
    .fallback_position = false,
};

const RephPos = enum { after_main, before_sub, after_sub, before_post, after_post };
const RephMode = enum {
    /// Ra, halant at the start.
    implicit,
    /// Ra, halant, ZWJ.
    explicit,
    /// A character of its own.
    repha,
};

const Config = struct {
    virama: u32,
    reph_pos: RephPos,
    reph_mode: RephMode = .implicit,
    /// Below-base forms apply before the base too.
    below_before_base: bool = true,
};

fn configOf(s: unicode.Script) Config {
    return switch (s) {
        .deva => .{ .virama = 0x094D, .reph_pos = .before_post },
        .beng => .{ .virama = 0x09CD, .reph_pos = .after_sub },
        .guru => .{ .virama = 0x0A4D, .reph_pos = .before_sub },
        .gujr => .{ .virama = 0x0ACD, .reph_pos = .before_post },
        .orya => .{ .virama = 0x0B4D, .reph_pos = .after_main },
        .taml => .{ .virama = 0x0BCD, .reph_pos = .after_post },
        .telu => .{ .virama = 0x0C4D, .reph_pos = .after_post, .reph_mode = .explicit, .below_before_base = false },
        .knda => .{ .virama = 0x0CCD, .reph_pos = .after_post, .below_before_base = false },
        else => .{ .virama = 0x0D4D, .reph_pos = .after_main, .reph_mode = .repha },
    };
}

pub const Data = struct {
    config: Config,
    /// The font follows the first version of the specification (`deva`, not `dev2`).
    old_spec: bool,
    virama: ?u32,
    zero_context: bool,
    rphf: u32,
    pref: u32,
    blwf: u32,
    abvf: u32,
    half: u32,
    pstf: u32,
    init: u32,
};

const joiners: Builder.Flags = .{ .manual_zwnj = true, .manual_zwj = true, .per_syllable = true };

fn collect(b: *Builder) Builder.Error!void {
    var global = joiners;
    global.global = true;
    try b.pause(setupSyllables);
    try b.enable(tag("locl"), .{ .per_syllable = true });
    try b.enable(tag("ccmp"), .{ .per_syllable = true });
    try b.pause(initialReordering);
    // The basic features, one at a time.
    const basic = [_]struct { Tag, Builder.Flags }{
        .{ tag("nukt"), global },  .{ tag("akhn"), global },  .{ tag("rphf"), joiners }, .{ tag("rkrf"), global },
        .{ tag("pref"), joiners }, .{ tag("blwf"), joiners }, .{ tag("abvf"), joiners }, .{ tag("half"), joiners },
        .{ tag("pstf"), joiners }, .{ tag("vatu"), global },  .{ tag("cjct"), global },
    };
    for (basic) |f| {
        try b.add(f[0], f[1], 1);
        try b.pause(null);
    }
    try b.pause(finalReordering);
    // The presentation features, all together.
    try b.add(tag("init"), joiners, 1);
    for ([_]Tag{ tag("pres"), tag("abvs"), tag("blws"), tag("psts"), tag("haln") }) |t| try b.add(t, global, 1);
}

fn override(b: *Builder) Builder.Error!void {
    try b.disable(tag("liga"));
    try b.pause(null);
}

fn create(p: *const Plan) Plan.Error!shapers.Data {
    const config = configOf(p.props.script);
    const old = p.chosen_script[0] & 0xFF != '2';
    return .{
        .indic = .{
            .config = config,
            .old_spec = old,
            .virama = p.face.cmap.glyph(config.virama),
            // New-specification fonts keep context out of the lookups asked about below, except
            // in Malayalam.
            .zero_context = !old and p.props.script != .mlym,
            .rphf = p.oneMask(tag("rphf")),
            .pref = p.oneMask(tag("pref")),
            .blwf = p.oneMask(tag("blwf")),
            .abvf = p.oneMask(tag("abvf")),
            .half = p.oneMask(tag("half")),
            .pstf = p.oneMask(tag("pstf")),
            .init = p.oneMask(tag("init")),
        },
    };
}

fn decompose(cp: u32) ?unicode.Pair {
    return switch (cp) {
        // Fonts have rules for these letters whole.
        0x0931, 0x09DC, 0x09DD, 0x0B94 => null,
        else => unicode.decompose(cp),
    };
}

fn compose(p: *const Plan, a: u32, b: u32) ?u32 {
    if (a == 0x09AF and b == 0x09BC) return 0x09DF; // excluded from composition, wanted here
    return shapers.composeUnlessMark(p, a, b);
}

fn setupMasks(_: *const Plan, _: *const Font, b: *Buffer) void {
    for (b.text()) |*i| {
        i.category = ucd.indic_category.get(i.glyph);
        i.aux = ucd.indic_position.get(i.glyph);
    }
}

fn setupSyllables(_: *const Plan, _: *const Font, b: *Buffer) void {
    syllabic.find(b, ucd.indic, syllabic.includeAll);
    syllabic.settle(b);
}

fn set(comptime cats: []const u8) u64 {
    var m: u64 = 0;
    for (cats) |c| m |= @as(u64, 1) << @intCast(c);
    return m;
}

fn isOneOf(i: GlyphInfo, cats: u64) bool {
    // A ligature is no longer any of these.
    return !i.ligated() and hasCat(i, cats);
}

fn hasCat(i: GlyphInfo, cats: u64) bool {
    return i.category < 64 and cats >> @intCast(i.category) & 1 == 1;
}

fn isConsonant(i: GlyphInfo) bool {
    // Vowels and placeholders stand where a consonant would.
    return isOneOf(i, comptime set(&.{ Cat.C, Cat.CS, Cat.Ra, Cat.CM, Cat.V, Cat.PLACEHOLDER, Cat.DOTTEDCIRCLE }));
}

fn isJoiner(i: GlyphInfo) bool {
    return isOneOf(i, comptime set(&.{ Cat.ZWJ, Cat.ZWNJ }));
}

fn isHalant(i: GlyphInfo) bool {
    return isOneOf(i, comptime set(&.{Cat.H}));
}

const matra = set(&.{ Cat.M, Cat.MPst });

/// Would any lookup of the feature's stage rewrite these glyphs?
fn would(p: *const Plan, b: *Buffer, feature: Tag, glyphs: []const u32) bool {
    for (p.stageLookups(feature)) |l| {
        if (apply.wouldSubstitute(l.lookup, l.digest, glyphs, p.shaper_data.indic.zero_context, b)) return true;
    }
    return false;
}

/// Which consonants go below or after the base: those the font has such forms for. Fonts of
/// either specification are asked in both orders, because some copied old lookups unchanged.
fn consonantPosition(p: *const Plan, b: *Buffer, consonant: u32, virama: u32) u8 {
    const before = [2]u32{ virama, consonant };
    const after = [2]u32{ consonant, virama };
    for ([_]Tag{ tag("blwf"), tag("vatu") }) |t| {
        if (would(p, b, t, &before) or would(p, b, t, &after)) return Pos.BELOW_C;
    }
    for ([_]Tag{ tag("pstf"), tag("pref") }) |t| {
        if (would(p, b, t, &before) or would(p, b, t, &after)) return Pos.POST_C;
    }
    return Pos.BASE_C;
}

fn initialReordering(p: *const Plan, font: *const Font, b: *Buffer) void {
    if (p.shaper_data.indic.virama) |virama| {
        for (b.text()) |*i| {
            if (i.aux == Pos.BASE_C) i.aux = consonantPosition(p, b, i.glyph, virama);
        }
    }
    syllabic.insertDottedCircles(font, b, .{
        .broken = @backingInt(ucd.indic.Kind.broken_cluster),
        .category = Cat.DOTTEDCIRCLE,
        .repha = Cat.Repha,
        .position = Pos.END,
    });
    var start: usize = 0;
    while (start < b.len) {
        const end = syllabic.next(b, start);
        syllabic.recordCut(b, start, end);
        const kind: ucd.indic.Kind = @fromBackingInt(@intCast(b.info[start].syllable & 0x0F));
        switch (kind) {
            .consonant_syllable, .vowel_syllable, .standalone_cluster, .broken_cluster => initialSyllable(p, b, start, end),
            .symbol_cluster, .non_indic_cluster => {},
        }
        start = end;
    }
}

fn initialSyllable(p: *const Plan, b: *Buffer, start: usize, end: usize) void {
    const d = &p.shaper_data.indic;
    const info = b.info;
    const n = end - start;

    // Older Kannada text writes Ra, halant, ZWJ for what is now Ra, ZWJ, halant.
    if (b.script == .knda and n >= 3 and isOneOf(info[start], comptime set(&.{Cat.Ra})) and
        isHalant(info[start + 1]) and isOneOf(info[start + 2], comptime set(&.{Cat.ZWJ})))
    {
        b.mergeClusters(start + 1, start + 3);
        std.mem.swap(GlyphInfo, &info[start + 1], &info[start + 2]);
    }

    // 1. The base: the last consonant without a below-base or post-base form (below-base ones
    // come before post-base ones), or else the first. A Ra that becomes reph is no candidate.
    var base = end;
    var has_reph = false;
    {
        var limit = start;
        const mode = d.config.reph_mode;
        if (d.rphf != 0 and n >= 3 and
            ((mode == .implicit and !isJoiner(info[start + 2])) or (mode == .explicit and info[start + 2].category == Cat.ZWJ)))
        {
            const g = [3]u32{ info[start].glyph, info[start + 1].glyph, info[start + 2].glyph };
            if (would(p, b, tag("rphf"), g[0..2]) or (mode == .explicit and would(p, b, tag("rphf"), &g))) {
                limit += 2;
                while (limit < end and isJoiner(info[limit])) limit += 1;
                base = start;
                has_reph = true;
            }
        } else if (mode == .repha and info[start].category == Cat.Repha) {
            limit += 1;
            while (limit < end and isJoiner(info[limit])) limit += 1;
            base = start;
            has_reph = true;
        }
        var i = end;
        var seen_below = false;
        while (true) {
            i -= 1;
            if (isConsonant(info[i])) {
                if (info[i].aux != Pos.BELOW_C and (info[i].aux != Pos.POST_C or seen_below)) {
                    base = i;
                    break;
                }
                if (info[i].aux == Pos.BELOW_C) seen_below = true;
                base = i;
            } else if (start < i and info[i].category == Cat.ZWJ and info[i - 1].category == Cat.H) {
                // Halant, ZWJ asks for a half form: what is before it is not the base.
                break;
            }
            if (i <= limit) break;
        }
        // A Ra with nothing to sit on stays a letter.
        if (has_reph and base == start and limit - base <= 2) has_reph = false;
    }

    // 2-3. Vowel signs were taken apart and marks ordered by the normalizer.
    for (info[start..base]) |*i| i.aux = @min(Pos.PRE_C, i.aux);
    if (base < end) info[base].aux = Pos.BASE_C;
    if (has_reph) info[start].aux = Pos.RA_TO_BECOME_REPH;

    // Old fonts want the first halant after the base behind the last consonant.
    if (d.old_spec) {
        const single_halant = b.script == .knda;
        for (base + 1..@max(end, base + 1)) |i| {
            if (info[i].category != Cat.H) continue;
            var j = end - 1;
            while (j > i) : (j -= 1) {
                if (isConsonant(info[j]) or (single_halant and info[j].category == Cat.H)) break;
            }
            if (info[j].category != Cat.H and j > i) b.rotateLeft(i, j);
            break;
        }
    }

    // Marks that modify the character before them move with it.
    {
        var last: u8 = Pos.START;
        for (start..end) |i| {
            if (hasCat(info[i], comptime set(&.{ Cat.ZWJ, Cat.ZWNJ, Cat.N, Cat.RS, Cat.CM, Cat.H }))) {
                info[i].aux = last;
                if (info[i].category == Cat.H and last == Pos.PRE_M) {
                    // A halant does not go left with a left vowel sign.
                    var j = i;
                    while (j > start) : (j -= 1) if (info[j - 1].aux != Pos.PRE_M) {
                        info[i].aux = info[j - 1].aux;
                        break;
                    };
                }
            } else if (info[i].aux != Pos.SMVD) {
                if (info[i].category == Cat.MPst and i > start and info[i - 1].category == Cat.SM) info[i - 1].aux = info[i].aux;
                last = info[i].aux;
            }
        }
    }
    // Consonants after the base own what stands before them.
    {
        var last = base;
        for (base + 1..@max(end, base + 1)) |i| {
            if (isConsonant(info[i])) {
                for (info[last + 1 .. i]) |*g| if (g.aux < Pos.SMVD) {
                    g.aux = info[i].aux;
                };
                last = i;
            } else if (hasCat(info[i], matra)) last = i;
        }
    }

    base = sortSyllable(b, start, end, d.old_spec);

    // Which features go where.
    for (info[start..end]) |*i| {
        if (i.aux != Pos.RA_TO_BECOME_REPH) break;
        i.mask |= d.rphf;
    }
    const pre = d.half | if (!d.old_spec and d.config.below_before_base) d.blwf else 0;
    for (info[start..base]) |*i| i.mask |= pre;
    if (base + 1 < end) for (info[base + 1 .. end]) |*i| {
        i.mask |= d.blwf | d.abvf | d.pstf;
    };

    if (d.old_spec and b.script == .deva) {
        // Ra under a half form takes the below-base form, unless a ZWJ asks for the eyelash.
        var i = start;
        while (i + 1 < base) : (i += 1) {
            if (info[i].category == Cat.Ra and info[i + 1].category == Cat.H and
                (i + 2 == base or info[i + 2].category != Cat.ZWJ))
            {
                info[i].mask |= d.blwf;
                info[i + 1].mask |= d.blwf;
            }
        }
    }

    if (d.pref != 0 and base + 2 < end) {
        // A halant and Ra that the font reorders before the base.
        var i = base + 1;
        while (i + 1 < end) : (i += 1) {
            if (would(p, b, tag("pref"), &.{ info[i].glyph, info[i + 1].glyph })) {
                info[i].mask |= d.pref;
                info[i + 1].mask |= d.pref;
                break;
            }
        }
    }

    // ZWNJ keeps the consonant before it from taking a half form.
    for (start + 1..end) |i| {
        if (!isJoiner(info[i]) or info[i].category != Cat.ZWNJ) continue;
        var j = i;
        while (true) {
            j -= 1;
            info[j].mask &= ~d.half;
            if (j <= start or isConsonant(info[j])) break;
        }
    }
}

/// Sort by position, put left vowel signs in visual order, merge the clusters of what moved
/// past the base. Returns the base's new place.
fn sortSyllable(b: *Buffer, start: usize, end: usize, old_spec: bool) usize {
    const info = b.info;
    // `syllable` holds each glyph's old place meanwhile.
    const syllable = info[start].syllable;
    for (info[start..end], 0..) |*i, k| i.syllable = @truncate(k);
    std.sort.insertion(GlyphInfo, info[start..end], {}, struct {
        fn less(_: void, x: GlyphInfo, y: GlyphInfo) bool {
            return x.aux < y.aux;
        }
    }.less);

    var base = end;
    var first_left = end;
    var last_left = end;
    for (start..end) |i| {
        if (info[i].aux == Pos.BASE_C) {
            base = i;
            break;
        }
        if (info[i].aux == Pos.PRE_M) {
            if (first_left == end) first_left = i;
            last_left = i;
        }
    }
    if (first_left < last_left) {
        // The signs swap sides; each keeps the marks that follow it.
        b.reverseRange(first_left, last_left + 1);
        var i = first_left;
        for (first_left..last_left + 1) |j| if (hasCat(info[j], matra)) {
            b.reverseRange(i, j + 1);
            i = j + 1;
        };
    }
    if (old_spec or end - start > 127) {
        b.mergeClusters(base, end);
    } else {
        // Follow each cycle of the permutation and merge its extent.
        for (base..end) |i| {
            if (info[i].syllable == 255) continue;
            var lo = i;
            var hi = i;
            var j = start + info[i].syllable;
            while (j != i) {
                lo = @min(lo, j);
                hi = @max(hi, j);
                const following = start + info[j].syllable;
                info[j].syllable = 255;
                j = following;
            }
            b.mergeClusters(@max(base, lo), hi + 1);
        }
    }
    for (info[start..end]) |*i| i.syllable = syllable;
    return base;
}

fn finalReordering(p: *const Plan, _: *const Font, b: *Buffer) void {
    var start: usize = 0;
    while (start < b.len) {
        const end = syllabic.next(b, start);
        finalSyllable(p, b, start, end);
        start = end;
    }
}

fn finalSyllable(p: *const Plan, b: *Buffer, start: usize, end: usize) void {
    const d = &p.shaper_data.indic;
    const info = b.info;

    // A halant that was ligated and split again is a halant after all.
    if (d.virama) |virama| for (info[start..end]) |*i| {
        if (i.glyph == virama and i.ligated() and i.multiplied()) {
            i.category = Cat.H;
            i.glyph_props &= ~(buf.Props.ligated | buf.Props.multiplied);
        }
    };

    var try_pref = d.pref != 0;
    var base = findBase(p, b, start, end, &try_pref);

    // Left vowel signs move right, up to the last halant that is still standing: past the
    // consonants that did not form a cluster with the base. Malayalam and Tamil have no half
    // forms, so there they go next to the base.
    if (start + 1 < end and start < base) {
        var at = if (base == end) base - 2 else base - 1;
        if (b.script != .mlym and b.script != .taml) {
            while (true) {
                while (at > start and !isOneOf(info[at], comptime matra | set(&.{Cat.H}))) at -= 1;
                if (!isHalant(info[at]) or info[at].aux == Pos.PRE_M) {
                    at = start;
                } else if (at + 1 < end and info[at + 1].category == Cat.ZWJ and at > start) {
                    // Halant, ZWJ is a requested half form: keep looking.
                    at -= 1;
                    continue;
                }
                break;
            }
        }
        if (start < at and info[at].aux != Pos.PRE_M) {
            var i = at;
            while (i > start) : (i -= 1) {
                if (info[i - 1].aux != Pos.PRE_M) continue;
                const old = i - 1;
                if (old < base and base <= at) base -= 1;
                b.rotateLeft(old, at);
                b.mergeClusters(at, @min(end, base + 1));
                at -= 1;
            }
        } else for (start..base) |i| if (info[i].aux == Pos.PRE_M) {
            b.mergeClusters(i, @min(end, base + 1));
            break;
        };
    }

    // The reph moves if it formed; one encoded as a character moves if it did not ligate.
    if (start + 1 < end and info[start].aux == Pos.RA_TO_BECOME_REPH and
        (info[start].category == Cat.Repha) != info[start].ligatedNotMultiplied())
    {
        const at = rephTarget(d, info, start, end, base);
        b.mergeClusters(start, at + 1);
        b.rotateLeft(start, at);
        if (start < base and base <= at) base -= 1;
    }

    // The pre-base Ra moves before the base, if its form was made.
    if (try_pref and base + 1 < end) {
        for (base + 1..end) |i| {
            if (info[i].mask & d.pref == 0) continue;
            if (info[i].ligatedNotMultiplied()) {
                var at = base;
                if (b.script != .mlym and b.script != .taml) {
                    while (at > start and !isOneOf(info[at - 1], comptime matra | set(&.{Cat.H}))) at -= 1;
                }
                if (at > start and isHalant(info[at - 1]) and at < end and isJoiner(info[at])) at += 1;
                b.mergeClusters(at, i + 1);
                b.rotateRight(at, i);
                if (at <= base and base < i) base += 1;
            }
            break;
        }
    }

    // A left vowel sign that starts a word takes its initial form.
    if (info[start].aux == Pos.PRE_M) {
        const before: unicode.Gc = if (start > 0)
            info[start - 1].gc()
        else if (b.pre_context_len > 0) unicode.category(b.pre_context[0]) else .zs;
        const in_word = switch (before) {
            .cf, .cn, .co, .cs, .ll, .lm, .lo, .lt, .lu, .mc, .me, .mn => true,
            else => false,
        };
        if (!in_word) {
            info[start].mask |= d.init;
        } else if (start > 0) b.unsafeToBreak(start - 1, start + 1);
    }
}

fn findBase(p: *const Plan, b: *Buffer, start: usize, end: usize, try_pref: *bool) usize {
    const d = &p.shaper_data.indic;
    const info = b.info;
    var base = start;
    while (base < end and info[base].aux < Pos.BASE_C) base += 1;
    if (base < end) found: {
        if (try_pref.* and base + 1 < end) {
            for (base + 1..end) |i| {
                if (info[i].mask & d.pref == 0) continue;
                if (!(info[i].substituted() and info[i].ligatedNotMultiplied())) {
                    // The pair did not form a pre-base Ra: the base is around here.
                    base = i;
                    while (base < end and isHalant(info[base])) base += 1;
                    if (base < end) info[base].aux = Pos.BASE_C;
                    try_pref.* = false;
                }
                break;
            }
            if (base == end) break :found;
        }
        if (b.script == .mlym) {
            // Below-base consonants that did not form stay in line, and the last is the base.
            var i = base + 1;
            while (i < end) : (i += 1) {
                while (i < end and isJoiner(info[i])) i += 1;
                if (i == end or !isHalant(info[i])) break;
                i += 1;
                while (i < end and isJoiner(info[i])) i += 1;
                if (i < end and isConsonant(info[i]) and info[i].aux == Pos.BELOW_C) {
                    base = i;
                    info[base].aux = Pos.BASE_C;
                }
            }
        }
        if (start < base and info[base].aux > Pos.BASE_C) base -= 1;
    }
    if (base == end and start < base and isOneOf(info[base - 1], comptime set(&.{Cat.ZWJ}))) base -= 1;
    if (base < end) {
        while (start < base and isOneOf(info[base], comptime set(&.{ Cat.N, Cat.H }))) base -= 1;
    }
    return base;
}

/// The glyph the reph goes after.
fn rephTarget(d: *const Data, info: []const GlyphInfo, start: usize, end: usize, base: usize) usize {
    // After the first halant still standing before the base (and a joiner after it).
    var at = start + 1;
    while (at < base and !isHalant(info[at])) at += 1;
    if (at < base) {
        if (at + 1 < base and isJoiner(info[at + 1])) at += 1;
        return at;
    }
    switch (d.config.reph_pos) {
        .after_main => {
            at = base;
            while (at + 1 < end and info[at + 1].aux <= Pos.AFTER_MAIN) at += 1;
            if (at < end) return at;
        },
        .after_sub => {
            at = base;
            while (at + 1 < end) : (at += 1) switch (info[at + 1].aux) {
                Pos.POST_C, Pos.AFTER_POST, Pos.SMVD => break,
                else => {},
            };
            if (at < end) return at;
        },
        else => {},
    }
    // The end of the syllable, before signs that belong to the syllable as a whole.
    at = end - 1;
    while (at > start and info[at].aux == Pos.SMVD) at -= 1;
    // Vowel sign, halant: before the halant, so that it can interact with the vowel sign.
    if (isHalant(info[at])) {
        var i = base + 1;
        while (i < at) : (i += 1) if (hasCat(info[i], matra)) {
            at -= 1;
        };
    }
    return at;
}
