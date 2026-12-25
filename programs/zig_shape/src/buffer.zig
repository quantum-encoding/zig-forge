//! The run being shaped: characters that become glyphs in place, then positions.
//!
//! Substitution reads `info` at `idx` and writes `out`; while the output is no longer than what
//! was read the two are the same array, and they part only when a lookup makes the text grow.
//! Clusters tie glyphs back to characters. Every operation whose cost a font controls draws on
//! `ops`; when that runs out (or memory does) `ok` goes false, the operation leaves the arrays
//! consistent, and shaping winds down. The operations follow HarfBuzz's buffer closely, because
//! the order of cluster merges is visible in the output.
const std = @import("std");
const ucd = @import("ucd/shaping.zig");
const unicode = @import("unicode.zig");

pub const Gc = ucd.GeneralCategory;

pub const Direction = enum {
    ltr,
    rtl,
    ttb,
    btt,

    pub fn horizontal(d: Direction) bool {
        return d == .ltr or d == .rtl;
    }
    pub fn backward(d: Direction) bool {
        return d == .rtl or d == .btt;
    }
    pub fn reversed(d: Direction) Direction {
        return switch (d) {
            .ltr => .rtl,
            .rtl => .ltr,
            .ttb => .btt,
            .btt => .ttb,
        };
    }
};

/// How clusters combine. `graphemes` starts with one cluster per grapheme and keeps values
/// monotone; `characters` keeps them monotone from one cluster per character;
/// `characters_unmerged` never merges; `graphemes_unmerged` merges graphemes only.
pub const ClusterLevel = enum(u2) { graphemes, characters, characters_unmerged, graphemes_unmerged };

/// Low bits of `GlyphInfo.mask` after shaping.
pub const Flags = struct {
    /// Breaking the text before this cluster changes how either side shapes.
    pub const unsafe_to_break: u32 = 1;
    /// Joining separately shaped text at this cluster can differ from shaping it whole.
    pub const unsafe_to_concat: u32 = 2;
    /// A tatweel may be inserted before this cluster.
    pub const safe_to_insert_tatweel: u32 = 4;
    pub const all: u32 = 7;
};

/// glyph_props bits. The first three are GDEF classes and match the LookupFlag ignore bits.
pub const Props = struct {
    pub const base: u16 = 0x02;
    pub const ligature: u16 = 0x04;
    pub const mark: u16 = 0x08;
    pub const substituted: u16 = 0x10;
    pub const ligated: u16 = 0x20;
    pub const multiplied: u16 = 0x40;
    pub const preserve: u16 = substituted | ligated | multiplied;
};

const u_ignorable: u16 = 0x20;
const u_hidden: u16 = 0x40;
const u_continuation: u16 = 0x80;
const cf_zwj: u16 = 0x100;
const cf_zwnj: u16 = 0x200;
const cf_vs: u16 = 0x400;

pub const GlyphInfo = struct {
    /// A code point until the character map is applied, a glyph id after.
    glyph: u32 = 0,
    mask: u32 = 0,
    cluster: u32 = 0,
    /// The glyph the normalizer found for the character.
    nominal: u32 = 0,
    glyph_props: u16 = 0,
    /// General category in the low five bits, then flags; the high byte depends on the
    /// category: combining class for marks, joiner kind for Cf, fallback kind for spaces.
    unicode_props: u16 = 0,
    /// Ligature id (3 bits), "is the ligature" (1 bit), component (4 bits).
    lig_props: u8 = 0,
    syllable: u8 = 0,
    /// The shaper's own: syllabic category, and position, joining form or jamo feature.
    category: u8 = 0,
    aux: u8 = 0,

    pub fn gc(i: GlyphInfo) Gc {
        return @fromBackingInt(@intCast(i.unicode_props & 0x1F));
    }
    /// Replaces the category and clears the high byte with it.
    pub fn setGc(i: *GlyphInfo, c: Gc) void {
        i.unicode_props = @backingInt(c) | (i.unicode_props & (0xFF & ~@as(u16, 0x1F)));
    }
    pub fn isUnicodeMark(i: GlyphInfo) bool {
        return unicode.isMark(i.gc());
    }
    /// Combining class as this package orders marks (unicode.modifiedClass).
    pub fn cc(i: GlyphInfo) u8 {
        return if (i.isUnicodeMark()) @intCast(i.unicode_props >> 8) else 0;
    }
    pub fn setCc(i: *GlyphInfo, c: u8) void {
        if (i.isUnicodeMark()) i.unicode_props = @as(u16, c) << 8 | (i.unicode_props & 0xFF);
    }
    pub fn isSpace(i: GlyphInfo) bool {
        return i.gc() == .zs;
    }
    pub fn setSpaceKind(i: *GlyphInfo, k: unicode.Space) void {
        if (i.isSpace()) i.unicode_props = @as(u16, @backingInt(k)) << 8 | (i.unicode_props & 0xFF);
    }
    pub fn spaceKind(i: GlyphInfo) unicode.Space {
        return if (i.isSpace()) @fromBackingInt(@intCast(i.unicode_props >> 8)) else .none;
    }
    pub fn isIgnorable(i: GlyphInfo) bool {
        return i.unicode_props & u_ignorable != 0 and i.glyph_props & Props.substituted == 0;
    }
    pub fn clearIgnorable(i: *GlyphInfo) void {
        i.unicode_props &= ~u_ignorable;
    }
    pub fn isHidden(i: GlyphInfo) bool {
        return i.unicode_props & u_hidden != 0;
    }
    pub fn unhide(i: *GlyphInfo) void {
        i.unicode_props &= ~u_hidden;
    }
    pub fn isContinuation(i: GlyphInfo) bool {
        return i.unicode_props & u_continuation != 0;
    }
    pub fn clearContinuation(i: *GlyphInfo) void {
        i.unicode_props &= ~u_continuation;
    }
    pub fn isZwnj(i: GlyphInfo) bool {
        return i.gc() == .cf and i.unicode_props & cf_zwnj != 0;
    }
    pub fn isZwj(i: GlyphInfo) bool {
        return i.gc() == .cf and i.unicode_props & cf_zwj != 0;
    }
    /// A variation selector left in the text because the font has no such sequence.
    pub fn isStraySelector(i: GlyphInfo) bool {
        return i.gc() == .cf and i.unicode_props & cf_vs != 0;
    }
    pub fn setStraySelector(i: *GlyphInfo, on: bool) void {
        if (on) {
            i.setGc(.cf);
            i.unicode_props |= cf_vs;
        } else i.setGc(.mn);
    }

    pub fn isBase(i: GlyphInfo) bool {
        return i.glyph_props & Props.base != 0;
    }
    pub fn isLigature(i: GlyphInfo) bool {
        return i.glyph_props & Props.ligature != 0;
    }
    pub fn isMark(i: GlyphInfo) bool {
        return i.glyph_props & Props.mark != 0;
    }
    pub fn substituted(i: GlyphInfo) bool {
        return i.glyph_props & Props.substituted != 0;
    }
    pub fn ligated(i: GlyphInfo) bool {
        return i.glyph_props & Props.ligated != 0;
    }
    pub fn multiplied(i: GlyphInfo) bool {
        return i.glyph_props & Props.multiplied != 0;
    }
    pub fn ligatedNotMultiplied(i: GlyphInfo) bool {
        return i.ligated() and !i.multiplied();
    }

    const lig_base: u8 = 0x10;

    pub fn setLigature(i: *GlyphInfo, id: u8, components: u32) void {
        i.lig_props = id << 5 | lig_base | @as(u8, @intCast(components & 0x0F));
    }
    pub fn setLigMark(i: *GlyphInfo, id: u8, component: u32) void {
        i.lig_props = id << 5 | @as(u8, @intCast(component & 0x0F));
    }
    pub fn ligId(i: GlyphInfo) u8 {
        return i.lig_props >> 5;
    }
    pub fn ligComp(i: GlyphInfo) u32 {
        return if (i.lig_props & lig_base != 0) 0 else i.lig_props & 0x0F;
    }
    pub fn ligCount(i: GlyphInfo) u32 {
        return if (i.isLigature() and i.lig_props & lig_base != 0) i.lig_props & 0x0F else 1;
    }
    /// Components this glyph adds to a ligature: later pieces of a split glyph add none.
    pub fn ligCountInLigation(i: GlyphInfo) u32 {
        return if (i.multiplied() and i.ligComp() != 0) 0 else i.ligCount();
    }
};

pub const GlyphPosition = struct {
    x_advance: i32 = 0,
    y_advance: i32 = 0,
    x_offset: i32 = 0,
    y_offset: i32 = 0,
    /// GPOS attachment: distance to the glyph this one hangs from, and how.
    chain: i16 = 0,
    attach: enum(u8) { none, mark, cursive } = .none,
};

pub const Options = packed struct(u8) {
    /// The text starts at the start of a paragraph: a leading mark gets a dotted circle.
    bot: bool = false,
    eot: bool = false,
    preserve_default_ignorables: bool = false,
    remove_default_ignorables: bool = false,
    do_not_insert_dotted_circle: bool = false,
    produce_unsafe_to_concat: bool = false,
    produce_safe_to_insert_tatweel: bool = false,
    _: u1 = 0,
};

pub const max_len_factor = 512;
pub const max_len_min = 65536;
/// Work allowed per character, and at least. A unit is a subtable or rule tried, a glyph moved,
/// a nested lookup. Of 120 Noto and Liberation fonts the most expensive spends 1,200 units on a
/// character; HarfBuzz allows 65,536 but does not count rules that fail.
const max_ops_factor = 8192;
const max_ops_min = 524288;
const max_ops_cap = 0x3FFFFFFF;

pub const Buffer = struct {
    gpa: std.mem.Allocator,
    /// The arrays have one common capacity; `info[0..len]` is the text.
    info: []GlyphInfo = &.{},
    spare: []GlyphInfo = &.{},
    pos: []GlyphPosition = &.{},
    len: usize = 0,
    idx: usize = 0,
    out_len: usize = 0,
    have_output: bool = false,
    /// `out` is `spare`, not `info`.
    split: bool = false,
    have_positions: bool = false,

    direction: Direction = .ltr,
    script: unicode.Script = .zyyy,
    options: Options = .{},
    cluster_level: ClusterLevel = .graphemes,
    /// Code points before the text (nearest first) and after it.
    pre_context: [5]u32 = undefined,
    pre_context_len: usize = 0,
    post_context: [5]u32 = undefined,
    post_context_len: usize = 0,
    /// Glyph shown for hidden characters; null means the space glyph with no advance.
    invisible: ?u32 = null,
    not_found: u32 = 0,
    not_found_variation_selector: ?u32 = null,

    ok: bool = true,
    oom: bool = false,
    ops: i64 = 0,
    max_len: usize = max_len_min,
    serial: u8 = 0,
    random_state: u32 = 1,
    scratch: Scratch = .{},

    pub const Scratch = packed struct {
        has_default_ignorables: bool = false,
        has_space_fallback: bool = false,
        has_attachment: bool = false,
        has_cgj: bool = false,
        has_broken_syllable: bool = false,
        has_variation_fallback: bool = false,
        has_continuations: bool = false,
        has_fraction_slash: bool = false,
        has_stch: bool = false,
    };

    pub fn init(gpa: std.mem.Allocator) Buffer {
        return .{ .gpa = gpa };
    }

    pub fn deinit(b: *Buffer) void {
        b.gpa.free(b.info);
        b.gpa.free(b.spare);
        b.gpa.free(b.pos);
        b.* = undefined;
    }

    /// Empty the buffer, keeping its memory and settings.
    pub fn clear(b: *Buffer) void {
        b.len = 0;
        b.idx = 0;
        b.out_len = 0;
        b.have_output = false;
        b.split = false;
        b.have_positions = false;
        b.pre_context_len = 0;
        b.post_context_len = 0;
        b.ok = true;
        b.oom = false;
        b.random_state = 1;
    }

    pub fn add(b: *Buffer, cp: u32, cluster: u32) error{OutOfMemory}!void {
        b.max_len = std.math.maxInt(u32);
        if (!b.ensure(b.len + 1)) return error.OutOfMemory;
        b.info[b.len] = .{ .glyph = cp, .cluster = cluster };
        b.len += 1;
    }

    /// Tell the shaper what surrounds the run [start, end) of `whole`: letters join and marks
    /// find their base across runs.
    pub fn setContext(b: *Buffer, whole: []const u32, start: usize, end: usize) void {
        b.pre_context_len = @min(start, b.pre_context.len);
        for (b.pre_context[0..b.pre_context_len], 0..) |*c, i| c.* = whole[start - 1 - i];
        b.post_context_len = @min(whole.len - end, b.post_context.len);
        @memcpy(b.post_context[0..b.post_context_len], whole[end..][0..b.post_context_len]);
    }

    /// Start-of-shaping reset of the budgets and flags.
    pub fn enter(b: *Buffer) void {
        b.scratch = .{};
        b.serial = 0;
        b.max_len = @max(b.len *| max_len_factor, max_len_min);
        b.ops = @intCast(std.math.clamp(@as(u64, b.len) *| max_ops_factor, max_ops_min, max_ops_cap));
        b.have_output = false;
        b.have_positions = false;
    }

    pub fn text(b: *Buffer) []GlyphInfo {
        return b.info[0..b.len];
    }

    pub fn positions(b: *Buffer) []GlyphPosition {
        return b.pos[0..b.len];
    }

    pub fn out(b: *Buffer) []GlyphInfo {
        return if (b.split) b.spare else b.info;
    }

    pub fn cur(b: *Buffer) *GlyphInfo {
        return &b.info[b.idx];
    }

    pub fn prev(b: *Buffer) *GlyphInfo {
        return &b.out()[b.out_len - 1];
    }

    pub fn charge(b: *Buffer, n: usize) void {
        b.ops -= @intCast(@min(n, max_ops_cap));
        if (b.ops < 0) b.ok = false;
    }

    /// Room for `n` items in every array.
    pub fn ensure(b: *Buffer, n: usize) bool {
        if (n <= b.info.len) return true;
        if (n > b.max_len) {
            b.ok = false;
            return false;
        }
        b.grow(@max(n, b.info.len + b.info.len / 2 + 32)) catch {
            b.ok = false;
            b.oom = true;
            return false;
        };
        return true;
    }

    fn grow(b: *Buffer, n: usize) !void {
        // One at a time: `info.len`, the least of the three, is what `ensure` trusts.
        b.pos = try b.gpa.realloc(b.pos, n);
        b.spare = try b.gpa.realloc(b.spare, n);
        b.info = try b.gpa.realloc(b.info, n);
    }

    fn makeRoom(b: *Buffer, num_in: usize, num_out: usize) bool {
        if (!b.ensure(b.out_len + num_out)) return false;
        if (!b.split and b.out_len + num_out > b.idx + num_in) {
            @memcpy(b.spare[0..b.out_len], b.info[0..b.out_len]);
            b.split = true;
        }
        return true;
    }

    pub fn clearOutput(b: *Buffer) void {
        b.have_output = true;
        b.have_positions = false;
        b.idx = 0;
        b.out_len = 0;
        b.split = false;
    }

    pub fn clearPositions(b: *Buffer) void {
        b.have_output = false;
        b.have_positions = true;
        b.out_len = 0;
        b.split = false;
        @memset(b.pos[0..b.len], .{});
    }

    /// Finish a pass: what was not read is copied, and the output becomes the text. After a
    /// failure the text stays as it was.
    pub fn sync(b: *Buffer) void {
        if (b.ok) b.nextGlyphs(b.len - b.idx);
        if (b.ok) {
            if (b.split) std.mem.swap([]GlyphInfo, &b.info, &b.spare);
            b.len = b.out_len;
        }
        b.have_output = false;
        b.out_len = 0;
        b.split = false;
        b.idx = 0;
    }

    pub fn nextGlyph(b: *Buffer) void {
        b.nextGlyphs(1);
    }

    /// Copy `n` glyphs to the output (if there is one) and move past them.
    pub fn nextGlyphs(b: *Buffer, n: usize) void {
        if (b.have_output) {
            if (b.split or b.out_len != b.idx) {
                if (!b.ensure(b.out_len + n)) {
                    b.idx += n;
                    return;
                }
                const o = b.out();
                @memmove(o[b.out_len..][0..n], b.info[b.idx..][0..n]);
            }
            b.out_len += n;
        }
        b.idx += n;
    }

    pub fn skipGlyph(b: *Buffer) void {
        b.idx += 1;
    }

    /// Replace `num_in` glyphs at `idx` by `glyphs`, all taking the first one's properties.
    pub fn replaceGlyphs(b: *Buffer, num_in: usize, glyphs: []const u32) void {
        if (!b.makeRoom(num_in, glyphs.len)) {
            b.idx += num_in;
            return;
        }
        b.mergeClusters(b.idx, b.idx + num_in);
        const orig = if (b.idx < b.len) b.info[b.idx] else b.prev().*;
        const o = b.out();
        for (o[b.out_len..][0..glyphs.len], glyphs) |*d, g| {
            d.* = orig;
            d.glyph = g;
        }
        b.idx += num_in;
        b.out_len += glyphs.len;
    }

    pub fn replaceGlyph(b: *Buffer, g: u32) void {
        b.replaceGlyphs(1, &.{g});
    }

    /// Insert a copy of the current glyph, as `g`, before it.
    pub fn outputGlyph(b: *Buffer, g: u32) void {
        b.replaceGlyphs(0, &.{g});
    }

    pub fn outputInfo(b: *Buffer, i: GlyphInfo) void {
        if (!b.makeRoom(0, 1)) return;
        b.out()[b.out_len] = i;
        b.out_len += 1;
    }

    pub fn backtrackLen(b: *const Buffer) usize {
        return if (b.have_output) b.out_len else b.idx;
    }

    pub fn lookaheadLen(b: *const Buffer) usize {
        return b.len - b.idx;
    }

    /// Move so that `i` glyphs lie before the cursor, counting in the output.
    pub fn moveTo(b: *Buffer, i: usize) bool {
        if (!b.have_output) {
            b.idx = @min(i, b.len);
            return true;
        }
        if (!b.ok) return false;
        if (i > b.out_len + (b.len - b.idx)) return false;
        if (b.out_len < i) {
            const n = i - b.out_len;
            if (!b.makeRoom(n, n)) return false;
            b.charge(n);
            if (!b.ok) return false;
            @memmove(b.out()[b.out_len..][0..n], b.info[b.idx..][0..n]);
            b.idx += n;
            b.out_len += n;
        } else if (b.out_len > i) {
            const n = b.out_len - i;
            if (b.idx < n and !b.shiftForward(n - b.idx)) return false;
            b.charge(n);
            if (!b.ok) return false;
            b.idx -= n;
            b.out_len -= n;
            @memmove(b.info[b.idx..][0..n], b.out()[b.out_len..][0..n]);
        }
        return true;
    }

    fn shiftForward(b: *Buffer, n: usize) bool {
        if (!b.ensure(b.len + n)) return false;
        b.charge(b.len - b.idx);
        if (!b.ok) return false;
        const tail = b.len - b.idx;
        @memmove(b.info[b.idx + n ..][0..tail], b.info[b.idx..][0..tail]);
        if (b.idx + n > b.len) @memset(b.info[b.len .. b.idx + n], .{});
        b.len += n;
        b.idx += n;
        return true;
    }

    // ---- clusters ----

    fn monotone(b: *const Buffer) bool {
        return b.cluster_level == .graphemes or b.cluster_level == .characters;
    }

    fn mergesGraphemes(b: *const Buffer) bool {
        return b.cluster_level == .graphemes or b.cluster_level == .graphemes_unmerged;
    }

    fn setCluster(i: *GlyphInfo, cluster: u32, mask: u32) void {
        if (i.cluster != cluster) i.mask = (i.mask & ~Flags.all) | (mask & Flags.all);
        i.cluster = cluster;
    }

    pub fn mergeClusters(b: *Buffer, start: usize, end: usize) void {
        if (end < start + 2) return;
        if (!b.monotone()) return b.unsafeToBreak(start, end);
        b.mergeForced(start, end);
    }

    pub fn mergeGraphemeClusters(b: *Buffer, start: usize, end: usize) void {
        if (end < start + 2) return;
        if (!b.mergesGraphemes()) return b.unsafeToBreak(start, end);
        b.mergeForced(start, end);
    }

    fn mergeForced(b: *Buffer, start_: usize, end_: usize) void {
        if (!b.ok) return;
        var start = start_;
        var end = end_;
        const info = b.info;
        var cluster = info[start].cluster;
        for (info[start + 1 .. end]) |i| cluster = @min(cluster, i.cluster);
        if (cluster != info[end - 1].cluster) {
            while (end < b.len and info[end - 1].cluster == info[end].cluster) end += 1;
        }
        if (cluster != info[start].cluster) {
            while (b.idx < start and info[start - 1].cluster == info[start].cluster) start -= 1;
        }
        var j = b.out_len;
        if (b.idx == start and info[start].cluster != cluster) {
            const o = b.out();
            while (j > 0 and o[j - 1].cluster == info[start].cluster) : (j -= 1) setCluster(&o[j - 1], cluster, 0);
        }
        b.charge((end - start) + (b.out_len - j));
        for (info[start..end]) |*i| setCluster(i, cluster, 0);
    }

    pub fn mergeOutClusters(b: *Buffer, start: usize, end: usize) void {
        if (end < start + 2 or !b.monotone()) return;
        b.mergeOutForced(start, end);
    }

    pub fn mergeOutGraphemeClusters(b: *Buffer, start: usize, end: usize) void {
        if (end < start + 2) return;
        if (!b.mergesGraphemes()) return b.unsafeToBreakInOut(start, end);
        b.mergeOutForced(start, end);
    }

    fn mergeOutForced(b: *Buffer, start_: usize, end_: usize) void {
        if (!b.ok) return;
        var start = start_;
        var end = end_;
        const o = b.out();
        var cluster = o[start].cluster;
        for (o[start + 1 .. end]) |i| cluster = @min(cluster, i.cluster);
        if (cluster != o[start].cluster) {
            while (start > 0 and o[start - 1].cluster == o[start].cluster) start -= 1;
        }
        if (cluster != o[end - 1].cluster) {
            while (end < b.out_len and o[end - 1].cluster == o[end].cluster) end += 1;
        }
        var j = b.idx;
        if (end == b.out_len) {
            const last = o[end - 1].cluster;
            while (j < b.len and b.info[j].cluster == last) : (j += 1) setCluster(&b.info[j], cluster, 0);
        }
        b.charge((end - start) + (j - b.idx));
        for (o[start..end]) |*i| setCluster(i, cluster, 0);
    }

    /// Drop the current glyph; its cluster goes to a neighbour if it was the last of it.
    pub fn deleteGlyph(b: *Buffer) void {
        const cluster = b.info[b.idx].cluster;
        const o = b.out();
        const survives = (b.idx + 1 < b.len and cluster == b.info[b.idx + 1].cluster) or
            (b.out_len > 0 and cluster == o[b.out_len - 1].cluster);
        if (!survives) {
            if (b.out_len > 0) {
                if (cluster < o[b.out_len - 1].cluster and b.ok) {
                    const mask = b.info[b.idx].mask;
                    const old = o[b.out_len - 1].cluster;
                    var i = b.out_len;
                    while (i > 0 and o[i - 1].cluster == old) : (i -= 1) setCluster(&o[i - 1], cluster, mask);
                    b.charge(b.out_len - i);
                }
            } else if (b.idx + 1 < b.len) b.mergeClusters(b.idx, b.idx + 2);
        }
        b.skipGlyph();
    }

    /// The same for every glyph `filter` accepts, once there are positions.
    pub fn deleteInPlace(b: *Buffer, comptime filter: fn (GlyphInfo) bool) void {
        const info = b.info;
        const count = b.len;
        var j: usize = 0;
        for (0..count) |i| {
            if (filter(info[i])) {
                const cluster = info[i].cluster;
                if (i + 1 < count and cluster == info[i + 1].cluster) continue;
                if (j > 0) {
                    if (cluster < info[j - 1].cluster and b.ok) {
                        const mask = info[i].mask;
                        const old = info[j - 1].cluster;
                        var k = j;
                        while (k > 0 and info[k - 1].cluster == old) : (k -= 1) setCluster(&info[k - 1], cluster, mask);
                        b.charge(j - k);
                    }
                    continue;
                }
                if (i + 1 < count) b.mergeClusters(i, i + 2);
                continue;
            }
            if (j != i) {
                info[j] = info[i];
                b.pos[j] = b.pos[i];
            }
            j += 1;
        }
        b.len = j;
    }

    // ---- reversal and sorting ----

    pub fn reverseRange(b: *Buffer, start: usize, end: usize) void {
        std.mem.reverse(GlyphInfo, b.info[start..end]);
        if (b.have_positions) std.mem.reverse(GlyphPosition, b.pos[start..end]);
    }

    pub fn reverse(b: *Buffer) void {
        b.reverseRange(0, b.len);
    }

    /// End of the grapheme starting at `start`, by the continuation bits.
    pub fn graphemeEnd(b: *const Buffer, start: usize) usize {
        var i = start + 1;
        while (i < b.len and b.info[i].isContinuation()) i += 1;
        return i;
    }

    pub fn reverseGraphemes(b: *Buffer) void {
        var start: usize = 0;
        while (start < b.len) {
            const end = b.graphemeEnd(start);
            if (b.cluster_level == .characters) b.mergeClusters(start, end);
            b.reverseRange(start, end);
            start = end;
        }
        b.reverse();
    }

    /// Stable insertion sort merging the clusters of whatever moves. For short ranges.
    pub fn sort(b: *Buffer, start: usize, end: usize, comptime key: fn (GlyphInfo) u8) void {
        for (start + 1..@max(end, start + 1)) |i| {
            var j = i;
            while (j > start and key(b.info[j - 1]) > key(b.info[i])) j -= 1;
            if (i == j) continue;
            b.mergeClusters(j, i + 1);
            b.rotateRight(j, i);
        }
    }

    /// Move the glyph at `from` down to `to` (to <= from), shifting those between up.
    pub fn rotateRight(b: *Buffer, to: usize, from: usize) void {
        const t = b.info[from];
        @memmove(b.info[to + 1 .. from + 1], b.info[to..from]);
        b.info[to] = t;
    }

    /// Move the glyph at `from` up to `to` (from <= to), shifting those between down.
    pub fn rotateLeft(b: *Buffer, from: usize, to: usize) void {
        const t = b.info[from];
        @memmove(b.info[from..to], b.info[from + 1 .. to + 1]);
        b.info[to] = t;
    }

    // ---- glyph flags ----

    fn minCluster(b: *const Buffer, items: []const GlyphInfo, start: u32) u32 {
        if (items.len == 0) return start;
        if (b.monotone()) return @min(start, items[0].cluster, items[items.len - 1].cluster);
        var c = start;
        for (items) |i| c = @min(c, i.cluster);
        return c;
    }

    fn flag(b: *Buffer, items: []GlyphInfo, cluster: u32, mask: u32) void {
        if (items.len == 0) return;
        b.charge(items.len);
        const first = items[0].cluster;
        const last = items[items.len - 1].cluster;
        if (!b.monotone() or (cluster != first and cluster != last)) {
            for (items) |*i| {
                if (i.cluster != cluster) i.mask |= mask;
            }
        } else if (cluster == first) {
            var i = items.len;
            while (i > 0 and items[i - 1].cluster != first) : (i -= 1) items[i - 1].mask |= mask;
        } else for (items) |*i| {
            if (i.cluster == last) break;
            i.mask |= mask;
        }
    }

    /// Mark everything in [start, end) but its first cluster.
    fn flagInterior(b: *Buffer, mask: u32, start: usize, end_: usize, from_out: bool) void {
        if (end_ -% start > 255 and end_ != std.math.maxInt(usize)) return;
        const end = @min(end_, b.len);
        if (!from_out or !b.have_output) {
            if (end < start + 2) return;
            const items = b.info[start..end];
            b.flag(items, b.minCluster(items, std.math.maxInt(u32)), mask);
            return;
        }
        const before = b.out()[@min(start, b.out_len)..b.out_len];
        const after = b.info[b.idx..@max(end, b.idx)];
        const c = b.minCluster(before, b.minCluster(after, std.math.maxInt(u32)));
        b.flag(before, c, mask);
        b.flag(after, c, mask);
    }

    fn flagAll(b: *Buffer, mask: u32, start: usize, end_: usize, from_out: bool) void {
        if (end_ -% start > 255 and end_ != std.math.maxInt(usize)) return;
        const end = @min(end_, b.len);
        if (!from_out or !b.have_output) {
            if (start < end) for (b.info[start..end]) |*i| {
                i.mask |= mask;
            };
            return;
        }
        for (b.out()[@min(start, b.out_len)..b.out_len]) |*i| i.mask |= mask;
        for (b.info[b.idx..@max(end, b.idx)]) |*i| i.mask |= mask;
    }

    const break_bits = Flags.unsafe_to_break | Flags.unsafe_to_concat;

    pub fn unsafeToBreak(b: *Buffer, start: usize, end: usize) void {
        b.flagInterior(break_bits, start, end, false);
    }

    pub fn unsafeToBreakAll(b: *Buffer) void {
        b.flagInterior(break_bits, 0, std.math.maxInt(usize), false);
    }

    /// `start` counts in the output, `end` in the input.
    pub fn unsafeToBreakFromOut(b: *Buffer, start: usize, end: usize) void {
        b.flagInterior(break_bits, start, end, true);
    }

    pub fn unsafeToBreakInOut(b: *Buffer, start: usize, end: usize) void {
        if (end < start + 2) return;
        const items = b.out()[start..end];
        b.flag(items, b.minCluster(items, std.math.maxInt(u32)), break_bits);
    }

    pub fn unsafeToConcat(b: *Buffer, start: usize, end: usize) void {
        if (b.options.produce_unsafe_to_concat) b.flagAll(Flags.unsafe_to_concat, start, end, false);
    }

    pub fn unsafeToConcatFromOut(b: *Buffer, start: usize, end: usize) void {
        if (b.options.produce_unsafe_to_concat) b.flagAll(Flags.unsafe_to_concat, start, end, true);
    }

    pub fn safeToInsertTatweel(b: *Buffer, start: usize, end: usize) void {
        if (!b.options.produce_safe_to_insert_tatweel) return b.unsafeToBreak(start, end);
        b.flagInterior(Flags.safe_to_insert_tatweel, start, end, false);
    }

    // ---- masks and properties ----

    /// Set `mask`'s bits to `value` on the glyphs of clusters in [start, end).
    pub fn setMasks(b: *Buffer, value: u32, mask: u32, start: u32, end: u32) void {
        if (mask == 0) return;
        b.charge(b.len);
        for (b.text()) |*i| {
            if (i.cluster >= start and i.cluster < end) i.mask = (i.mask & ~mask) | (value & mask);
        }
    }

    pub fn nextLigId(b: *Buffer) u8 {
        while (true) {
            b.serial +%= 1;
            if (b.serial & 7 != 0) return b.serial & 7;
        }
    }

    /// Fill `unicode_props` from the character in `i.glyph`.
    pub fn setUnicodeProps(b: *Buffer, i: *GlyphInfo) void {
        const u = i.glyph;
        const c = ucd.general_category.get(u);
        var props: u16 = @backingInt(c);
        if (u >= 0x80) {
            if (unicode.isDefaultIgnorable(u)) {
                b.scratch.has_default_ignorables = true;
                props |= u_ignorable;
                switch (u) {
                    0x200C => props |= cf_zwnj,
                    0x200D => props |= cf_zwj,
                    // Hidden from view but not from lookups: Mongolian selectors, tags, CGJ.
                    0x180B...0x180D, 0x180F, 0xE0020...0xE007F => props |= u_hidden,
                    0x034F => {
                        b.scratch.has_cgj = true;
                        props |= u_hidden;
                    },
                    else => {},
                }
            }
            if (unicode.isMark(c)) {
                b.scratch.has_continuations = true;
                props |= u_continuation | @as(u16, unicode.modifiedClass(u)) << 8;
            }
        }
        i.unicode_props = props;
    }

    pub fn setContinuation(b: *Buffer, i: *GlyphInfo) void {
        b.scratch.has_continuations = true;
        i.unicode_props |= u_continuation;
    }
};
