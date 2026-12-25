//! Myanmar: the kinzi goes after the base, medial Ra and left vowel signs before it, and signs
//! below sort against signs above. Fonts for the Zawgyi encoding are not handled.
const std = @import("std");
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const GlyphInfo = buf.GlyphInfo;
const plan_mod = @import("plan.zig");
const Plan = plan_mod.Plan;
const Builder = plan_mod.Builder;
const shapers = @import("shapers.zig");
const Font = @import("face.zig").Font;
const syllabic = @import("syllabic.zig");
const ucd = @import("ucd/syllables.zig");
const Cat = ucd.Cat;
const Pos = ucd.Pos;
const data_mod = @import("data.zig");
const tag = data_mod.tag;

pub const shaper: shapers.Shaper = .{
    .collect = collect,
    .setup_masks = setupMasks,
    .normalization = .composed_no_short_circuit,
    .zero_marks = .gdef_early,
    .fallback_position = false,
};

fn collect(b: *Builder) Builder.Error!void {
    try b.pause(setupSyllables);
    try b.enable(tag("locl"), .{ .per_syllable = true });
    try b.enable(tag("ccmp"), .{ .per_syllable = true });
    try b.pause(reorder);
    for ([_]data_mod.Tag{ tag("rphf"), tag("pref"), tag("blwf"), tag("pstf") }) |t| {
        try b.enable(t, .{ .manual_zwj = true, .per_syllable = true });
        try b.pause(null);
    }
    try b.pause(null);
    for ([_]data_mod.Tag{ tag("pres"), tag("abvs"), tag("blws"), tag("psts") }) |t| try b.enable(t, .{ .manual_zwj = true });
}

fn setupMasks(_: *const Plan, _: *const Font, b: *Buffer) void {
    for (b.text()) |*i| i.category = ucd.indic_category.get(i.glyph);
}

fn setupSyllables(_: *const Plan, _: *const Font, b: *Buffer) void {
    syllabic.find(b, ucd.myanmar, syllabic.includeAll);
    syllabic.settle(b);
}

fn reorder(_: *const Plan, font: *const Font, b: *Buffer) void {
    syllabic.insertDottedCircles(font, b, .{
        .broken = @backingInt(ucd.myanmar.Kind.broken_cluster),
        .category = Cat.DOTTEDCIRCLE,
    });
    var start: usize = 0;
    while (start < b.len) {
        const end = syllabic.next(b, start);
        if (b.info[start].syllable & 0x0F != @backingInt(ucd.myanmar.other)) syllable(b, start, end);
        start = end;
    }
}

fn isConsonant(i: GlyphInfo) bool {
    return !i.ligated() and switch (i.category) {
        Cat.C, Cat.CS, Cat.Ra, Cat.IV, Cat.GB, Cat.DOTTEDCIRCLE => true,
        else => false,
    };
}

fn syllable(b: *Buffer, start: usize, end: usize) void {
    const info = b.info;
    const kinzi = end - start >= 3 and info[start].category == Cat.Ra and
        info[start + 1].category == Cat.As and info[start + 2].category == Cat.H;
    const limit = if (kinzi) start + 3 else start;
    var base = if (kinzi) start else limit;
    for (limit..end) |i| if (isConsonant(info[i])) {
        base = i;
        break;
    };

    var i = start;
    while (i < limit) : (i += 1) info[i].aux = Pos.AFTER_MAIN;
    while (i < base) : (i += 1) info[i].aux = Pos.PRE_C;
    if (i < end) {
        info[i].aux = Pos.BASE_C;
        i += 1;
    }
    var pos: u8 = Pos.AFTER_MAIN;
    while (i < end) : (i += 1) {
        const c = info[i].category;
        info[i].aux = switch (c) {
            Cat.MR => Pos.PRE_C,
            Cat.VPre => Pos.PRE_M,
            Cat.VS => info[i - 1].aux,
            else => at: {
                if (pos == Pos.AFTER_MAIN and c == Cat.VBlw) {
                    pos = Pos.BELOW_C;
                } else if (pos == Pos.BELOW_C and c == Cat.A) {
                    // An anusvara after a sign below goes before it.
                    break :at Pos.BEFORE_SUB;
                } else if (pos == Pos.BELOW_C and c != Cat.VBlw) {
                    pos = Pos.AFTER_SUB;
                }
                break :at pos;
            },
        };
    }
    b.sort(start, end, struct {
        fn key(g: GlyphInfo) u8 {
            return g.aux;
        }
    }.key);

    // Left vowel signs swap sides, each keeping the selector after it.
    var first = end;
    var last = end;
    for (start..end) |k| if (info[k].aux == Pos.PRE_M) {
        if (first == end) first = k;
        last = k;
    };
    if (first < last) {
        b.reverseRange(first, last + 1);
        var from = first;
        for (first..last + 1) |k| if (info[k].category == Cat.VPre) {
            b.reverseRange(from, k + 1);
            from = k + 1;
        };
    }
}
