//! The structures GSUB, GPOS and GDEF share: scripts, features, lookups, coverage, classes.
const std = @import("std");
const data = @import("data.zig");
const Data = data.Data;
const Tag = data.Tag;
const tag = data.tag;
const Props = @import("buffer.zig").Props;
const variations = @import("variations.zig");

/// LookupFlag bits. The mark filtering set index rides in the high half of a lookup's props.
pub const LookupFlag = struct {
    pub const right_to_left: u32 = 0x01;
    pub const ignore_base: u32 = 0x02;
    pub const ignore_ligatures: u32 = 0x04;
    pub const ignore_marks: u32 = 0x08;
    pub const ignore: u32 = 0x0E;
    pub const use_mark_filtering_set: u32 = 0x10;
    pub const mark_attachment_type: u32 = 0xFF00;
};

pub const none = 0xFFFF;

/// Coverage index of a glyph.
pub fn coverage(t: Data, gid: u32) ?u32 {
    if (gid > 0xFFFF) return null;
    switch (t.u16At(0)) {
        1 => {
            var lo: usize = 0;
            var hi = t.clamp(4, t.u16At(2), 2);
            const list = t.sub(4, hi * 2).b;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const g = std.mem.readInt(u16, list[mid * 2 ..][0..2], .big);
                if (g < gid) lo = mid + 1 else if (g > gid) hi = mid else return @intCast(mid);
            }
        },
        2 => if (rangeOf(t, 4, t.u16At(2), gid)) |r| return @as(u32, t.u16At(r + 4)) + (gid - t.u16At(r)),
        else => {},
    }
    return null;
}

/// Offset of the (start, end, value) record holding `gid`.
fn rangeOf(t: Data, off: usize, count: u16, gid: u32) ?usize {
    var lo: usize = 0;
    var hi = t.clamp(off, count, 6);
    const list = t.sub(off, hi * 6).b;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const rec = list[mid * 6 ..][0..4];
        if (gid < std.mem.readInt(u16, rec[0..2], .big)) hi = mid else if (gid > std.mem.readInt(u16, rec[2..4], .big)) lo = mid + 1 else return off + mid * 6;
    }
    return null;
}

/// Class of a glyph; 0 when no class lists it.
pub fn classOf(t: Data, gid: u32) u16 {
    if (gid > 0xFFFF) return 0;
    switch (t.u16At(0)) {
        1 => {
            const start = t.u16At(2);
            if (gid < start or gid - start >= t.u16At(4)) return 0;
            return t.u16At(6 + @as(usize, gid - start) * 2);
        },
        2 => return if (rangeOf(t, 4, t.u16At(2), gid)) |r| t.u16At(r + 4) else 0,
        else => return 0,
    }
}

/// A three-way Bloom filter over glyph ids: "no" is certain, "yes" is a maybe.
pub const Digest = struct {
    m: [3]u64 = .{ 0, 0, 0 },

    const shifts = [3]u5{ 0, 4, 9 };
    pub const full: Digest = .{ .m = @splat(std.math.maxInt(u64)) };

    fn bit(gid: u32, i: usize) u64 {
        return @as(u64, 1) << @intCast((gid >> shifts[i]) & 63);
    }

    pub fn add(d: *Digest, gid: u32) void {
        for (&d.m, 0..) |*m, i| m.* |= bit(gid, i);
    }

    pub fn addRange(d: *Digest, a: u32, b: u32) void {
        if (b < a) return;
        for (&d.m, 0..) |*m, i| {
            if ((b >> shifts[i]) - (a >> shifts[i]) >= 63) {
                m.* = std.math.maxInt(u64);
                continue;
            }
            const lo = bit(a, i);
            const hi = bit(b, i);
            // The bits from lo to hi, wrapping past bit 63 when hi is below lo.
            m.* |= (hi +% (hi -% lo)) -% @intFromBool(hi < lo);
        }
    }

    pub fn mayHave(d: Digest, gid: u32) bool {
        return d.m[0] & bit(gid, 0) != 0 and d.m[1] & bit(gid, 1) != 0 and d.m[2] & bit(gid, 2) != 0;
    }

    pub fn addCoverage(d: *Digest, t: Data) void {
        switch (t.u16At(0)) {
            1 => for (0..t.clamp(4, t.u16At(2), 2)) |i| d.add(t.u16At(4 + i * 2)),
            2 => for (0..t.clamp(4, t.u16At(2), 6)) |i| d.addRange(t.u16At(4 + i * 6), t.u16At(4 + i * 6 + 2)),
            else => {},
        }
    }
};

/// One lookup of a GSUB or GPOS table.
pub const Lookup = struct {
    d: Data,
    gpos: bool,

    pub const empty: Lookup = .{ .d = .empty, .gpos = false };

    pub const Subtable = struct { kind: u16, d: Data };

    pub fn count(l: Lookup) usize {
        return l.d.clamp(6, l.d.u16At(4), 2);
    }

    /// LookupFlag, with the mark filtering set in the high half.
    pub fn props(l: Lookup) u32 {
        const flag: u32 = l.d.u16At(2);
        if (flag & LookupFlag.use_mark_filtering_set == 0) return flag;
        return flag | @as(u32, l.d.u16At(6 + l.count() * 2)) << 16;
    }

    /// Subtable `i`, seen through an extension lookup (GSUB 7, GPOS 9).
    pub fn subtable(l: Lookup, i: usize) Subtable {
        const kind = l.d.u16At(0);
        const t = l.d.at16(6 + i * 2);
        const extension: u16 = if (l.gpos) 9 else 7;
        if (kind != extension) return .{ .kind = kind, .d = t };
        const inner = t.u16At(2);
        if (t.u16At(0) != 1 or inner == extension) return .{ .kind = 0, .d = .empty };
        return .{ .kind = inner, .d = t.at32(4) };
    }

    /// Do all subtables of an extension lookup have one kind? The first decides which way the
    /// lookup runs, so one that mixes them is no lookup at all.
    pub fn uniform(l: Lookup) bool {
        if (l.d.u16At(0) != @as(u16, if (l.gpos) 9 else 7)) return true;
        const kind = l.d.at16(6).u16At(2);
        for (1..@max(1, l.count())) |i| if (l.d.at16(6 + i * 2).u16At(2) != kind) return false;
        return true;
    }

    /// GSUB type 8 runs from the end of the text.
    pub fn reverse(l: Lookup) bool {
        return !l.gpos and l.count() > 0 and l.subtable(0).kind == 8;
    }

    /// The glyphs the lookup can start at. `budget` is spent on reading coverage; when it is
    /// gone the answer is "any": damaged fonts can point every subtable at one long table.
    pub fn digest(l: Lookup, budget: *usize) Digest {
        var d: Digest = .{};
        for (0..l.count()) |i| {
            const s = l.subtableDigest(i, budget) orelse return .full;
            for (&d.m, s.digest.m) |*m, v| m.* |= v;
        }
        return d;
    }

    /// Subtable `i` with the glyphs it can start at; null when `budget` is gone.
    pub fn subtableDigest(l: Lookup, i: usize, budget: *usize) ?Ready {
        const s = l.subtable(i);
        const t = firstCoverage(s, l.gpos);
        const cost = 1 + @as(usize, t.u16At(2));
        if (budget.* < cost) return null;
        budget.* -= cost;
        var r: Ready = .{ .subtable = s, .digest = .{} };
        r.digest.addCoverage(t);
        return r;
    }

    /// A subtable looked up once, for lookups that run over whole texts.
    pub const Ready = struct { subtable: Subtable, digest: Digest };

    fn firstCoverage(s: Subtable, gpos: bool) Data {
        const context: u16 = if (gpos) 7 else 5;
        if (s.d.u16At(0) == 3) {
            if (s.kind == context) return s.d.at16(6);
            if (s.kind == context + 1) return s.d.at16(4 + @as(usize, s.d.u16At(2)) * 2 + 2);
        }
        return s.d.at16(2);
    }
};

/// GSUB or GPOS.
pub const Table = struct {
    d: Data,
    gpos: bool,
    scripts: Data,
    features: Data,
    lookups: Data,
    variations: Data,

    pub fn init(d: Data, gpos: bool) Table {
        const ok = d.u16At(0) == 1;
        return .{
            .d = if (ok) d else .empty,
            .gpos = gpos,
            .scripts = if (ok) d.at16(4) else .empty,
            .features = if (ok) d.at16(6) else .empty,
            .lookups = if (ok) d.at16(8) else .empty,
            .variations = if (ok and d.u16At(2) >= 1) d.at32(10) else .empty,
        };
    }

    pub fn present(t: *const Table) bool {
        return !t.d.isEmpty();
    }

    pub fn lookupCount(t: *const Table) usize {
        return t.lookups.clamp(2, t.lookups.u16At(0), 2);
    }

    pub fn lookup(t: *const Table, i: usize) Lookup {
        if (i >= t.lookupCount()) return .{ .d = .empty, .gpos = t.gpos };
        return .{ .d = t.lookups.at16(2 + i * 2), .gpos = t.gpos };
    }

    fn record(list: Data, off: usize, count: u16, want: Tag) ?Data {
        for (0..list.clamp(off, count, 6)) |i| {
            const rec = off + i * 6;
            if (list.u32At(rec) == want) return list.at16(rec + 4);
        }
        return null;
    }

    pub const Choice = struct {
        script: Data = .empty,
        /// The tag that was found; 0 when none was.
        tag: Tag = 0,
        /// One of the tags asked for, not a default.
        found: bool = false,
    };

    /// The first of `tags` the table has, else DFLT, dflt or latn.
    pub fn chooseScript(t: *const Table, tags: []const Tag) Choice {
        for (tags) |s| {
            if (record(t.scripts, 2, t.scripts.u16At(0), s)) |d| return .{ .script = d, .tag = s, .found = true };
        }
        for ([_]Tag{ tag("DFLT"), tag("dflt"), tag("latn") }) |s| {
            if (record(t.scripts, 2, t.scripts.u16At(0), s)) |d| return .{ .script = d, .tag = s };
        }
        return .{};
    }

    /// The language system for the first of `tags` the script has, else its default.
    pub fn langSys(script: Data, tags: []const Tag) Data {
        for (tags) |l| {
            if (record(script, 4, script.u16At(2), l)) |d| return d;
        }
        if (record(script, 4, script.u16At(2), tag("dflt"))) |d| return d;
        return script.at16(0);
    }

    pub fn requiredFeature(sys: Data) u16 {
        return if (sys.isEmpty()) none else sys.u16At(2);
    }

    pub fn featureTag(t: *const Table, i: u16) Tag {
        if (i >= t.featureCount()) return 0;
        return t.features.u32At(2 + @as(usize, i) * 6);
    }

    fn featureCount(t: *const Table) usize {
        return t.features.clamp(2, t.features.u16At(0), 6);
    }

    /// Index of a feature of the language system.
    pub fn findFeature(t: *const Table, sys: Data, want: Tag) u16 {
        for (0..sys.clamp(6, sys.u16At(4), 2)) |i| {
            const f = sys.u16At(6 + i * 2);
            if (t.featureTag(f) == want) return f;
        }
        return none;
    }

    /// The same over every script and language.
    pub fn findFeatureAnywhere(t: *const Table, want: Tag) u16 {
        for (0..t.featureCount()) |i| {
            if (t.features.u32At(2 + i * 6) == want) return @intCast(i);
        }
        return none;
    }

    /// Lookup indices of a feature, after FeatureVariations for `coords`.
    pub fn featureLookups(t: *const Table, i: u16, store: Data, coords: []const i32) LookupList {
        if (i >= t.featureCount()) return .{ .d = .empty };
        if (variations.substituteFeature(t.variations, i, store, coords)) |f| return .{ .d = f };
        return .{ .d = t.features.at16(2 + @as(usize, i) * 6 + 4) };
    }

    pub const LookupList = struct {
        d: Data,
        pub fn count(l: LookupList) usize {
            return l.d.clamp(4, l.d.u16At(2), 2);
        }
        pub fn at(l: LookupList, i: usize) u16 {
            return l.d.u16At(4 + i * 2);
        }
    };
};

pub const Gdef = struct {
    classes: Data = .empty,
    mark_classes: Data = .empty,
    mark_sets: Data = .empty,
    var_store: Data = .empty,

    pub fn init(d: Data) Gdef {
        if (d.u16At(0) != 1) return .{};
        const minor = d.u16At(2);
        return .{
            .classes = d.at16(4),
            .mark_classes = d.at16(10),
            .mark_sets = if (minor >= 2) d.at16(12) else .empty,
            .var_store = if (minor >= 3) d.at32(14) else .empty,
        };
    }

    pub fn hasClasses(g: *const Gdef) bool {
        return !g.classes.isEmpty();
    }

    /// GlyphInfo.glyph_props for a glyph: its class, and a mark's attachment class above it.
    pub fn glyphProps(g: *const Gdef, gid: u32) u16 {
        return switch (classOf(g.classes, gid)) {
            1 => Props.base,
            2 => Props.ligature,
            3 => Props.mark | (classOf(g.mark_classes, gid) << 8),
            else => 0,
        };
    }

    pub fn markSetCount(g: *const Gdef) usize {
        if (g.mark_sets.u16At(0) != 1) return 0;
        return g.mark_sets.clamp(4, g.mark_sets.u16At(2), 4);
    }

    pub fn markSetCovers(g: *const Gdef, set: usize, gid: u32) bool {
        if (set >= g.markSetCount()) return false;
        return coverage(g.mark_sets.at32(4 + set * 4), gid) != null;
    }
};

test "digest ranges never miss a member" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    for (0..2000) |_| {
        const a = r.uintLessThan(u32, 0x10000);
        const b = @min(a + r.uintLessThan(u32, 40000), 0xFFFF);
        var d: Digest = .{};
        d.addRange(a, b);
        for (0..50) |_| try std.testing.expect(d.mayHave(r.intRangeAtMost(u32, a, b)));
    }
}
