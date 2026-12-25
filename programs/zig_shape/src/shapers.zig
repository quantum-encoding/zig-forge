//! What differs between scripts, as a table of hooks, and which table a script uses.
const std = @import("std");
const data_mod = @import("data.zig");
const Tag = data_mod.Tag;
const tag = data_mod.tag;
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const unicode = @import("unicode.zig");
const Script = unicode.Script;
const plan_mod = @import("plan.zig");
const Plan = plan_mod.Plan;
const Builder = plan_mod.Builder;
const Font = @import("face.zig").Font;
const arabic = @import("arabic.zig");
const hangul = @import("hangul.zig");
const hebrew = @import("hebrew.zig");
const indic = @import("indic.zig");
const khmer = @import("khmer.zig");
const myanmar = @import("myanmar.zig");
const thai = @import("thai.zig");
const universal = @import("universal.zig");

/// A shaper's own part of a plan.
pub const Data = union(enum) {
    none,
    arabic: arabic.Data,
    hangul: hangul.Data,
    indic: indic.Data,
    khmer: khmer.Data,
    universal: universal.Data,

    pub fn deinit(d: *Data, gpa: std.mem.Allocator) void {
        switch (d.*) {
            .arabic => |*a| a.deinit(gpa),
            .universal => |*u| if (u.arabic) |*a| a.deinit(gpa),
            else => {},
        }
    }
};

pub const Shaper = struct {
    /// Add features before and after the common ones.
    collect: ?*const fn (*Builder) Builder.Error!void = null,
    override: ?*const fn (*Builder) Builder.Error!void = null,
    create: ?*const fn (*const Plan) Plan.Error!Data = null,
    /// Change the characters before anything else.
    preprocess: ?*const fn (*const Plan, *const Font, *Buffer) void = null,
    /// Change glyphs and positions after everything else.
    postprocess: ?*const fn (*const Plan, *const Font, *Buffer) void = null,
    decompose: *const fn (u32) ?unicode.Pair = unicode.decompose,
    compose: *const fn (*const Plan, u32, u32) ?u32 = composeDefault,
    setup_masks: ?*const fn (*const Plan, *const Font, *Buffer) void = null,
    reorder_marks: ?*const fn (*Buffer, usize, usize) void = null,
    /// GPOS counts only if it was found under this script tag.
    gpos_tag: Tag = 0,
    normalization: enum {
        none,
        /// Compose marks onto letters where the font has the result; letters it has are not
        /// taken apart.
        composed,
        /// The same, but take everything apart first.
        composed_no_short_circuit,
    } = .composed,
    zero_marks: enum { none, gdef_early, gdef_late } = .gdef_late,
    /// Place marks and kern without GPOS, from glyph boxes and the kern table.
    fallback_position: bool = true,
};

fn composeDefault(_: *const Plan, a: u32, b: u32) ?u32 {
    return unicode.compose(a, b);
}

/// Do not put back together the halves of a split vowel sign.
pub fn composeUnlessMark(_: *const Plan, a: u32, b: u32) ?u32 {
    if (unicode.isMark(unicode.category(a))) return null;
    return unicode.compose(a, b);
}

pub const default: Shaper = .{};

pub fn choose(script: Script, direction: buf.Direction, gsub_script: Tag) *const Shaper {
    // A font that files its rules under DFLT or latn was not made for the script's shaper.
    const generic = gsub_script == tag("DFLT") or gsub_script == tag("latn");
    return switch (script) {
        .arab, .syrc => if ((gsub_script != tag("DFLT") or script == .arab) and direction.horizontal())
            &arabic.shaper
        else
            &default,
        .thai, .laoo => &thai.shaper,
        .hang => &hangul.shaper,
        .hebr => &hebrew.shaper,
        .beng, .deva, .gujr, .guru, .knda, .mlym, .orya, .taml, .telu => if (generic)
            &default
        else if (gsub_script & 0xFF == '3')
            &universal.shaper
        else
            &indic.shaper,
        .khmr => &khmer.shaper,
        // The tag mymr predates the shaping specification; mym2 is the one that follows it.
        .mymr => if (generic or gsub_script == tag("mymr")) &default else &myanmar.shaper,
        .tibt, .mong, .sinh, .buhd, .hano, .tglg, .tagb, .limb, .tale, .bugi, .khar, .sylo, .tfng, .bali, .nkoo, .phag, .cham, .kali, .lepc, .rjng, .saur, .sund, .egyp, .java, .kthi, .mtei, .lana, .tavt, .batk, .brah, .mand, .cakm, .plrd, .shrd, .takr, .dupl, .gran, .khoj, .sind, .mahj, .mani, .modi, .hmng, .phlp, .sidd, .tirh, .ahom, .mult, .adlm, .bhks, .marc, .newa, .gonm, .soyo, .zanb, .dogr, .gong, .rohg, .maka, .medf, .sogo, .sogd, .elym, .nand, .hmnp, .wcho, .chrs, .diak, .kits, .yezi, .cpmn, .ougr, .tnsa, .toto, .vith, .kawi, .nagm, .gara, .gukh, .krai, .onao, .sunu, .todr, .tutg, .berf, .sidt, .tayo, .tols, .jurc, .pcun, .seal => if (generic) &default else &universal.shaper,
        else => &default,
    };
}
