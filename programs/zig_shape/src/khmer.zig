//! Khmer: left vowel signs and a subscript Ro go before the base consonant.
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const unicode = @import("unicode.zig");
const plan_mod = @import("plan.zig");
const Plan = plan_mod.Plan;
const Builder = plan_mod.Builder;
const shapers = @import("shapers.zig");
const Font = @import("face.zig").Font;
const syllabic = @import("syllabic.zig");
const ucd = @import("ucd/syllables.zig");
const Cat = ucd.Cat;
const data_mod = @import("data.zig");
const tag = data_mod.tag;

pub const shaper: shapers.Shaper = .{
    .collect = collect,
    .override = override,
    .create = create,
    .decompose = decompose,
    .compose = shapers.composeUnlessMark,
    .setup_masks = setupMasks,
    .normalization = .composed_no_short_circuit,
    .zero_marks = .none,
    .fallback_position = false,
};

pub const Data = struct { pref: u32, cfar: u32, post_base: u32 };

const joiners: Builder.Flags = .{ .manual_zwnj = true, .manual_zwj = true, .per_syllable = true };

fn collect(b: *Builder) Builder.Error!void {
    try b.pause(setupSyllables);
    try b.pause(reorder);
    // All at once: Uniscribe does not pause between these.
    try b.enable(tag("locl"), .{ .per_syllable = true });
    try b.enable(tag("ccmp"), .{ .per_syllable = true });
    for ([_]data_mod.Tag{ tag("pref"), tag("blwf"), tag("abvf"), tag("pstf"), tag("cfar") }) |t| try b.add(t, joiners, 1);
    try b.pause(null);
    for ([_]data_mod.Tag{ tag("pres"), tag("abvs"), tag("blws"), tag("psts") }) |t|
        try b.enable(t, .{ .manual_zwnj = true, .manual_zwj = true });
}

fn override(b: *Builder) Builder.Error!void {
    try b.enable(tag("clig"), .{});
    try b.disable(tag("liga"));
}

fn create(p: *const Plan) Plan.Error!shapers.Data {
    return .{ .khmer = .{
        .pref = p.oneMask(tag("pref")),
        .cfar = p.oneMask(tag("cfar")),
        .post_base = p.oneMask(tag("blwf")) | p.oneMask(tag("abvf")) | p.oneMask(tag("pstf")),
    } };
}

fn decompose(cp: u32) ?unicode.Pair {
    return switch (cp) {
        // Split vowel signs Unicode has no decomposition for: the left part, and the whole
        // character standing for the rest.
        0x17BE, 0x17BF, 0x17C0, 0x17C4, 0x17C5 => .{ .a = 0x17C1, .b = cp },
        else => unicode.decompose(cp),
    };
}

fn setupMasks(_: *const Plan, _: *const Font, b: *Buffer) void {
    for (b.text()) |*i| i.category = ucd.indic_category.get(i.glyph);
}

fn setupSyllables(_: *const Plan, _: *const Font, b: *Buffer) void {
    syllabic.find(b, ucd.khmer, syllabic.includeAll);
    syllabic.settle(b);
}

fn reorder(p: *const Plan, font: *const Font, b: *Buffer) void {
    syllabic.insertDottedCircles(font, b, .{
        .broken = @backingInt(ucd.khmer.Kind.broken_cluster),
        .category = Cat.DOTTEDCIRCLE,
    });
    var start: usize = 0;
    while (start < b.len) {
        const end = syllabic.next(b, start);
        if (b.info[start].syllable & 0x0F != @backingInt(ucd.khmer.other)) syllable(&p.shaper_data.khmer, b, start, end);
        start = end;
    }
}

fn syllable(d: *const Data, b: *Buffer, start: usize, end: usize) void {
    const info = b.info;
    for (info[start + 1 .. end]) |*i| i.mask |= d.post_base;
    var subscripts: usize = 0;
    for (start + 1..end) |i| {
        if (info[i].category == Cat.H and subscripts < 2 and i + 1 < end) {
            subscripts += 1;
            if (info[i + 1].category == Cat.Ra) {
                // Only a Ro among the first two subscripts, and only one.
                info[i].mask |= d.pref;
                info[i + 1].mask |= d.pref;
                b.mergeClusters(start, i + 2);
                const pair = info[i..][0..2].*;
                @memmove(info[start + 2 .. i + 2], info[start..i]);
                info[start..][0..2].* = pair;
                for (info[i + 2 .. end]) |*g| g.mask |= d.cfar;
                subscripts = 2;
            }
        } else if (info[i].category == Cat.VPre) {
            b.mergeClusters(start, i + 1);
            b.rotateRight(start, i);
        }
    }
}
