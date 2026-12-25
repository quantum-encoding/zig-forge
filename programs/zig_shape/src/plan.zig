//! What to do for one font, script, language and direction: which lookups, in what order, on
//! which glyphs.
//!
//! A `Plan` is built once and used for any number of runs. Features become bits of the glyph
//! mask: a feature that applies everywhere shares one bit, others get bits of their own that a
//! shaper sets where the feature belongs. Lookups run in stages; between stages a shaper may
//! step in and reorder.
const std = @import("std");
const data = @import("data.zig");
const Data = data.Data;
const Tag = data.Tag;
const tag = data.tag;
const layout = @import("layout.zig");
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const Direction = buf.Direction;
const unicode = @import("unicode.zig");
const Script = unicode.Script;
const tags = @import("tags.zig");
const face_mod = @import("face.zig");
const Face = face_mod.Face;
const Font = face_mod.Font;
const shapers = @import("shapers.zig");
const kern = @import("kern.zig");
const apply = @import("apply.zig");

/// A feature the caller turns on (`value` 1, or an alternate's number) or off (0), for the
/// clusters from `start` up to `end`.
pub const Feature = struct {
    tag: Tag,
    value: u32 = 1,
    start: u32 = 0,
    end: u32 = std.math.maxInt(u32),

    fn global(f: Feature) bool {
        return f.start == 0 and f.end == std.math.maxInt(u32);
    }
};

pub const Properties = struct {
    script: Script,
    direction: Direction,
    /// BCP 47, or empty.
    language: []const u8 = "",
};

pub const Pause = *const fn (*const Plan, *const Font, *Buffer) void;

const max_bits = 8;
const max_value = 255;
/// Lookups a plan holds per table, before merging; more are ignored. Large fonts have a few
/// thousand.
const max_lookups = 32768;
/// Coverage entries read to build the lookups' digests.
const max_coverage_work = 1 << 24;
/// Subtables a plan keeps at hand per table, 48 bytes each. Large fonts have a few thousand.
const max_ready = 16384;
const global_shift = 31;
const global_bit: u32 = 1 << global_shift;

pub const FeatureMap = struct {
    tag: Tag,
    index: [2]u16,
    stage: [2]u32,
    shift: u5,
    mask: u32,
    /// Mask for value 1.
    one: u32,
    needs_fallback: bool,
    global: bool,
    auto_zwnj: bool,
    auto_zwj: bool,
    random: bool,
    per_syllable: bool,
};

pub const LookupMap = struct {
    index: u16,
    mask: u32,
    auto_zwnj: bool,
    auto_zwj: bool,
    random: bool,
    per_syllable: bool,
    lookup: layout.Lookup = .empty,
    digest: layout.Digest = .{},
    /// Where its subtables are in `Plan.ready`; none if that is full.
    ready: u32 = 0,
    ready_count: u32 = 0,
};

pub const Stage = struct { end: u32, pause: ?Pause };

/// Collects features before they are resolved against the font.
pub const Builder = struct {
    gpa: std.mem.Allocator,
    face: *const Face,
    props: Properties,
    tables: [2]layout.Table,
    choice: [2]layout.Table.Choice,
    sys: [2]Data,
    infos: std.ArrayList(Info) = .empty,
    stages: [2]std.ArrayList(PauseAt) = .{ .empty, .empty },
    current: [2]u32 = .{ 0, 0 },

    pub const Flags = packed struct {
        /// On every glyph.
        global: bool = false,
        /// Keep a mask even if the font lacks the feature: something else stands in.
        has_fallback: bool = false,
        /// Do not skip ZWNJ in contexts.
        manual_zwnj: bool = false,
        /// Do not skip ZWJ in input sequences.
        manual_zwj: bool = false,
        /// If the language system lacks it, take it from anywhere in the font.
        global_search: bool = false,
        random: bool = false,
        /// Matches stay inside a syllable.
        per_syllable: bool = false,
    };

    const Info = struct {
        tag: Tag,
        max_value: u32,
        default_value: u32,
        flags: Flags,
        stage: [2]u32,
    };
    const PauseAt = struct { index: u32, pause: ?Pause };

    pub const Error = error{OutOfMemory};

    pub fn add(b: *Builder, t: Tag, flags: Flags, value: u32) Error!void {
        if (t == 0) return;
        try b.infos.append(b.gpa, .{
            .tag = t,
            .max_value = value,
            .default_value = if (flags.global) value else 0,
            .flags = flags,
            .stage = b.current,
        });
    }

    pub fn enable(b: *Builder, t: Tag, flags: Flags) Error!void {
        var f = flags;
        f.global = true;
        try b.add(t, f, 1);
    }

    pub fn disable(b: *Builder, t: Tag) Error!void {
        try b.add(t, .{ .global = true }, 0);
    }

    /// End a GSUB stage, then call `p`.
    pub fn pause(b: *Builder, p: ?Pause) Error!void {
        try b.pauseIn(0, p);
    }

    fn pauseIn(b: *Builder, table: usize, p: ?Pause) Error!void {
        try b.stages[table].append(b.gpa, .{ .index = b.current[table], .pause = p });
        b.current[table] += 1;
    }

    pub fn hasFeature(b: *const Builder, t: Tag) bool {
        for (0..2) |i| if (b.tables[i].findFeature(b.sys[i], t) != layout.none) return true;
        return false;
    }

    fn deinit(b: *Builder) void {
        b.infos.deinit(b.gpa);
        for (&b.stages) |*s| s.deinit(b.gpa);
    }

    fn mergeInfos(b: *Builder) void {
        std.sort.block(Info, b.infos.items, {}, struct {
            fn less(_: void, x: Info, y: Info) bool {
                return x.tag < y.tag;
            }
        }.less);
        const f = b.infos.items;
        if (f.len == 0) return;
        var j: usize = 0;
        for (f[1..]) |i| {
            if (i.tag != f[j].tag) {
                j += 1;
                f[j] = i;
                continue;
            }
            if (i.flags.global) {
                f[j].flags.global = true;
                f[j].max_value = i.max_value;
                f[j].default_value = i.default_value;
            } else {
                f[j].flags.global = false;
                f[j].max_value = @max(f[j].max_value, i.max_value);
            }
            f[j].flags.has_fallback = f[j].flags.has_fallback or i.flags.has_fallback;
            for (&f[j].stage, i.stage) |*s, t| s.* = @min(s.*, t);
        }
        b.infos.items.len = j + 1;
    }
};

pub const Plan = struct {
    gpa: std.mem.Allocator,
    face: *const Face,
    props: Properties,
    shaper: *const shapers.Shaper,
    shaper_data: shapers.Data = .none,
    gsub: layout.Table,
    gpos: layout.Table,
    gdef: layout.Gdef,
    /// Script tags found in GSUB and GPOS (0 for none), and whether they were asked for.
    chosen_script: [2]Tag,
    found_script: [2]bool,
    global_mask: u32 = global_bit,
    features: []FeatureMap = &.{},
    lookups: [2][]LookupMap = .{ &.{}, &.{} },
    ready: [2][]layout.Lookup.Ready = .{ &.{}, &.{} },
    stages: [2][]Stage = .{ &.{}, &.{} },
    user_features: []Feature = &.{},

    frac_mask: u32 = 0,
    numr_mask: u32 = 0,
    dnom_mask: u32 = 0,
    has_frac: bool = false,
    rtlm_mask: u32 = 0,
    has_vert: bool = false,
    kern_mask: u32 = 0,
    fallback_glyph_classes: bool = false,
    apply_gpos: bool = false,
    apply_kern: bool = false,
    zero_marks: bool = false,
    has_gpos_mark: bool = false,
    adjust_mark_positioning_when_zeroing: bool = false,
    fallback_mark_positioning: bool = false,

    pub const Error = error{OutOfMemory};

    /// `face` is borrowed; `features` and `coords` (normalised, for FeatureVariations) are not
    /// needed after the call.
    pub fn init(
        gpa: std.mem.Allocator,
        face: *const Face,
        props: Properties,
        features: []const Feature,
        coords: []const i32,
    ) Error!Plan {
        const script_tags = tags.scripts(props.script, props.language);
        const language_tags = tags.languages(props.language);
        var b: Builder = .{
            .gpa = gpa,
            .face = face,
            .props = props,
            .tables = .{ .init(face.gsub, false), .init(face.gpos, true) },
            .choice = undefined,
            .sys = undefined,
        };
        defer b.deinit();
        for (0..2) |i| {
            b.choice[i] = b.tables[i].chooseScript(script_tags.slice());
            b.sys[i] = layout.Table.langSys(b.choice[i].script, language_tags.slice());
        }
        const shaper = shapers.choose(props.script, props.direction, b.choice[0].tag);
        var p: Plan = .{
            .gpa = gpa,
            .face = face,
            .props = props,
            .shaper = shaper,
            .gsub = b.tables[0],
            .gpos = b.tables[1],
            .gdef = .init(face.gdef),
            .chosen_script = .{ b.choice[0].tag, b.choice[1].tag },
            .found_script = .{ b.choice[0].found, b.choice[1].found },
        };
        // The language is only read above; do not keep a borrowed string.
        p.props.language = "";
        errdefer p.deinit();
        p.user_features = try gpa.dupe(Feature, features);
        try collect(&b, shaper, features);
        try p.compile(&b, coords);
        p.decide();
        if (shaper.create) |f| p.shaper_data = try f(&p);
        return p;
    }

    pub fn deinit(p: *Plan) void {
        p.shaper_data.deinit(p.gpa);
        p.gpa.free(p.features);
        for (p.lookups) |l| p.gpa.free(l);
        for (p.ready) |r| p.gpa.free(r);
        for (p.stages) |s| p.gpa.free(s);
        p.gpa.free(p.user_features);
        p.* = undefined;
    }

    fn collect(b: *Builder, shaper: *const shapers.Shaper, user: []const Feature) Error!void {
        try b.enable(tag("rvrn"), .{});
        try b.pause(null);
        switch (b.props.direction) {
            .ltr => {
                try b.enable(tag("ltra"), .{});
                try b.enable(tag("ltrm"), .{});
            },
            .rtl => {
                try b.enable(tag("rtla"), .{});
                try b.add(tag("rtlm"), .{}, 1);
            },
            else => {},
        }
        for ([_]Tag{ tag("frac"), tag("numr"), tag("dnom") }) |t| try b.add(t, .{}, 1);
        try b.add(tag("rand"), .{ .global = true, .random = true }, max_value);
        // Tags HarfBuzz reserves for font tests and extensions.
        try b.enable(tag("Harf"), .{});
        try b.enable(tag("HARF"), .{});
        if (shaper.collect) |f| try f(b);
        try b.enable(tag("Buzz"), .{});
        try b.enable(tag("BUZZ"), .{});
        for ([_]Tag{ tag("abvm"), tag("blwm"), tag("ccmp"), tag("locl") }) |t| try b.enable(t, .{});
        for ([_]Tag{ tag("mark"), tag("mkmk") }) |t| try b.enable(t, .{ .manual_zwnj = true, .manual_zwj = true });
        try b.enable(tag("rlig"), .{});
        if (b.props.direction.horizontal()) {
            for ([_]Tag{ tag("calt"), tag("clig"), tag("curs"), tag("dist") }) |t| try b.enable(t, .{});
            try b.enable(tag("kern"), .{ .has_fallback = true });
            for ([_]Tag{ tag("liga"), tag("rclt") }) |t| try b.enable(t, .{});
        } else {
            try b.add(tag("vkrn"), .{ .global = true, .has_fallback = true }, 0);
            // `vert` counts wherever the font hides it.
            try b.enable(tag("vert"), .{ .global_search = true });
        }
        for (user) |f| try b.add(f.tag, .{ .global = f.global() }, f.value);
        if (shaper.override) |f| try f(b);
    }

    fn compile(p: *Plan, b: *Builder, coords: []const i32) Error!void {
        const gpa = p.gpa;
        var required: [2]u16 = undefined;
        var required_tag: [2]Tag = undefined;
        // The required feature runs in the stage of its tag, if a shaper knows that.
        var required_stage: [2]u32 = .{ 0, 0 };
        for (0..2) |i| {
            required[i] = layout.Table.requiredFeature(b.sys[i]);
            required_tag[i] = b.tables[i].featureTag(required[i]);
        }
        b.mergeInfos();

        var maps: std.ArrayList(FeatureMap) = .empty;
        defer maps.deinit(gpa);
        var next_bit: u32 = 4; // above the glyph flags
        for (b.infos.items) |info| {
            const global = info.flags.global and info.max_value == 1;
            const bits: u32 = if (global) 0 else @min(max_bits, 32 - @clz(info.max_value));
            if (info.max_value == 0 or next_bit + bits > global_shift) continue;
            var found = false;
            var index: [2]u16 = undefined;
            for (0..2) |i| {
                if (required[i] != layout.none and required_tag[i] == info.tag) required_stage[i] = info.stage[i];
                index[i] = b.tables[i].findFeature(b.sys[i], info.tag);
                found = found or index[i] != layout.none;
            }
            if (!found and info.flags.global_search) for (0..2) |i| {
                index[i] = b.tables[i].findFeatureAnywhere(info.tag);
                found = found or index[i] != layout.none;
            };
            if (!found and !info.flags.has_fallback) continue;
            const shift: u5 = if (global) global_shift else @intCast(next_bit);
            const mask: u32 = if (global) global_bit else ((@as(u32, 1) << @intCast(bits)) - 1) << shift;
            if (!global) {
                next_bit += bits;
                p.global_mask |= (info.default_value << shift) & mask;
            }
            try maps.append(gpa, .{
                .tag = info.tag,
                .index = index,
                .stage = info.stage,
                .shift = shift,
                .mask = mask,
                .one = (@as(u32, 1) << shift) & mask,
                .needs_fallback = !found,
                .global = info.flags.global,
                .auto_zwnj = !info.flags.manual_zwnj,
                .auto_zwj = !info.flags.manual_zwj,
                .random = info.flags.random,
                .per_syllable = info.flags.per_syllable,
            });
        }
        p.features = try maps.toOwnedSlice(gpa);

        for (0..2) |i| {
            try b.pauseIn(i, null);
            var list: std.ArrayList(LookupMap) = .empty;
            defer list.deinit(gpa);
            var stages: std.ArrayList(Stage) = .empty;
            defer stages.deinit(gpa);
            const t = &b.tables[i];
            var done: usize = 0;
            for (b.stages[i].items) |s| {
                if (required[i] != layout.none and required_stage[i] == s.index) try addLookups(gpa, &list, t, required[i], p.gdef.var_store, coords, .{
                    .index = 0,
                    .mask = global_bit,
                    .auto_zwnj = true,
                    .auto_zwj = true,
                    .random = false,
                    .per_syllable = false,
                });
                for (p.features) |f| if (f.stage[i] == s.index and f.index[i] != layout.none) {
                    try addLookups(gpa, &list, t, f.index[i], p.gdef.var_store, coords, .{
                        .index = 0,
                        .mask = f.mask,
                        .auto_zwnj = f.auto_zwnj,
                        .auto_zwj = f.auto_zwj,
                        .random = f.random,
                        .per_syllable = f.per_syllable,
                    });
                };
                list.items.len = done + mergeLookups(list.items[done..]);
                done = list.items.len;
                try stages.append(gpa, .{ .end = @intCast(done), .pause = s.pause });
            }
            var budget: usize = max_coverage_work;
            var ready: std.ArrayList(layout.Lookup.Ready) = .empty;
            defer ready.deinit(gpa);
            for (list.items) |*l| {
                l.lookup = t.lookup(l.index);
                budget -|= l.lookup.count();
                if (budget > 0 and !l.lookup.uniform()) l.lookup = .empty;
                const from = ready.items.len;
                l.digest = if (from + l.lookup.count() > max_ready) l.lookup.digest(&budget) else digest: {
                    var d: layout.Digest = .{};
                    for (0..l.lookup.count()) |k| {
                        const s = l.lookup.subtableDigest(k, &budget) orelse {
                            ready.items.len = from;
                            break :digest .full;
                        };
                        for (&d.m, s.digest.m) |*m, v| m.* |= v;
                        try ready.append(gpa, s);
                    }
                    break :digest d;
                };
                l.ready = @intCast(from);
                l.ready_count = @intCast(ready.items.len - from);
            }
            p.ready[i] = try ready.toOwnedSlice(gpa);
            p.lookups[i] = try list.toOwnedSlice(gpa);
            p.stages[i] = try stages.toOwnedSlice(gpa);
        }
    }

    fn addLookups(
        gpa: std.mem.Allocator,
        list: *std.ArrayList(LookupMap),
        t: *const layout.Table,
        index: u16,
        store: Data,
        coords: []const i32,
        proto: LookupMap,
    ) Error!void {
        const l = t.featureLookups(index, store, coords);
        const count = t.lookupCount();
        for (0..l.count()) |i| {
            var m = proto;
            m.index = l.at(i);
            if (list.items.len == max_lookups) return;
            if (m.index < count) try list.append(gpa, m);
        }
    }

    /// Within a stage lookups run in the font's order, each once.
    fn mergeLookups(l: []LookupMap) usize {
        if (l.len == 0) return 0;
        std.sort.block(LookupMap, l, {}, struct {
            fn less(_: void, x: LookupMap, y: LookupMap) bool {
                return x.index < y.index;
            }
        }.less);
        var j: usize = 0;
        for (l[1..]) |m| {
            if (m.index != l[j].index) {
                j += 1;
                l[j] = m;
            } else {
                l[j].mask |= m.mask;
                l[j].auto_zwnj = l[j].auto_zwnj and m.auto_zwnj;
                l[j].auto_zwj = l[j].auto_zwj and m.auto_zwj;
            }
        }
        return j + 1;
    }

    /// Who does what: GPOS, the old kern table, or nobody.
    fn decide(p: *Plan) void {
        const s = p.shaper;
        const horizontal = p.props.direction.horizontal();
        p.frac_mask = p.oneMask(tag("frac"));
        p.numr_mask = p.oneMask(tag("numr"));
        p.dnom_mask = p.oneMask(tag("dnom"));
        p.has_frac = p.frac_mask != 0 or (p.numr_mask != 0 and p.dnom_mask != 0);
        p.rtlm_mask = p.oneMask(tag("rtlm"));
        p.has_vert = p.oneMask(tag("vert")) != 0;
        const kern_tag = if (horizontal) tag("kern") else tag("vkrn");
        const kern_feature = p.feature(kern_tag);
        p.kern_mask = if (kern_feature) |f| f.mask else 0;
        const has_gpos_kern = if (kern_feature) |f| f.index[1] != layout.none else false;
        const disable_gpos = s.gpos_tag != 0 and s.gpos_tag != p.chosen_script[1];
        p.fallback_glyph_classes = !p.gdef.hasClasses();
        p.apply_gpos = !disable_gpos and p.gpos.present();
        const k: kern.Kern = .init(p.face.kern);
        if ((!has_gpos_kern or !p.apply_gpos) and k.present()) p.apply_kern = s.fallback_position;
        p.zero_marks = s.zero_marks != .none and (!p.apply_kern or !k.hasStateMachine());
        p.has_gpos_mark = p.apply_gpos and p.oneMask(tag("mark")) != 0;
        p.adjust_mark_positioning_when_zeroing = !p.apply_gpos and (!p.apply_kern or !k.hasCrossStream());
        p.fallback_mark_positioning = p.adjust_mark_positioning_when_zeroing and s.fallback_position;
    }

    pub fn feature(p: *const Plan, t: Tag) ?*const FeatureMap {
        for (p.features) |*f| if (f.tag == t) return f;
        return null;
    }

    pub fn oneMask(p: *const Plan, t: Tag) u32 {
        return if (p.feature(t)) |f| f.one else 0;
    }

    /// The GSUB lookups of the stage a feature runs in.
    pub fn stageLookups(p: *const Plan, t: Tag) []const LookupMap {
        const f = p.feature(t) orelse return &.{};
        const s = p.stages[0];
        const i = f.stage[0];
        if (i >= s.len) return &.{};
        return p.lookups[0][if (i == 0) 0 else s[i - 1].end..s[i].end];
    }

    /// Run every lookup of GSUB (0) or GPOS (1), with the pauses between stages.
    pub fn run(p: *const Plan, table: u1, font: *const Font, b: *Buffer) void {
        var c: apply.Context = .init(font, b, if (table == 0) &p.gsub else &p.gpos, &p.gdef);
        var i: usize = 0;
        for (p.stages[table]) |s| {
            while (i < s.end and b.ok) : (i += 1) {
                const l = &p.lookups[table][i];
                c.applyLookup(l.lookup, l.digest, p.ready[table][l.ready..][0..l.ready_count], .{
                    .mask = l.mask,
                    .auto_zwnj = l.auto_zwnj,
                    .auto_zwj = l.auto_zwj,
                    .per_syllable = l.per_syllable,
                    .random = l.random,
                });
            }
            i = s.end;
            if (s.pause) |f| f(p, font, b);
        }
    }
};
