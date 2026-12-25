//! The lookup engine: GSUB types 1-8 and GPOS types 1-9 over a buffer.
//!
//! One `Context` applies one lookup at a time, front to back (GSUB 8: back to front). Contextual
//! lookups recurse, at most 64 deep; every step a font can repeat is charged to the buffer's
//! budget. A lookup matches at most 64 glyphs. The matching rules (what LookupFlag, ZWJ, ZWNJ
//! and ligature components let a rule skip) follow HarfBuzz, whose choices fonts are built to.
const std = @import("std");
const data = @import("data.zig");
const Data = data.Data;
const layout = @import("layout.zig");
const LookupFlag = layout.LookupFlag;
const Lookup = layout.Lookup;
const coverage = layout.coverage;
const classOf = layout.classOf;
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const GlyphInfo = buf.GlyphInfo;
const GlyphPosition = buf.GlyphPosition;
const Props = buf.Props;
const face_mod = @import("face.zig");
const Font = face_mod.Font;
const round = face_mod.round;
const variations = @import("variations.zig");

pub const max_nesting = 64;
pub const max_context = 64;
/// Glyphs looked at in a context that count as one unit of the budget. A rule can ask for 65,535
/// of them on each side.
const steps_per_unit = 8;

/// What a value in a rule is compared with.
const Matcher = union(enum) {
    /// Any glyph but a default ignorable one.
    any,
    /// Any glyph at all.
    always,
    glyph,
    class: Data,
    /// Values are Offset16s to coverage tables, from this table.
    coverage: Data,

    fn matches(m: Matcher, gid: u32, value: u16) bool {
        return switch (m) {
            .any, .always => true,
            .glyph => gid == value,
            .class => |t| classOf(t, gid) == value,
            .coverage => |t| value != 0 and coverage(t.from(value), gid) != null,
        };
    }
};

/// An array of rule values.
const Values = struct {
    d: Data = .empty,

    fn at(v: Values, i: usize) u16 {
        return v.d.u16At(i * 2);
    }
};

pub const Context = struct {
    font: *const Font,
    b: *Buffer,
    table: *const layout.Table,
    gdef: *const layout.Gdef,
    /// The feature bits a glyph needs for the lookup to touch it.
    mask: u32 = 1,
    props: u32 = 0,
    auto_zwnj: bool = true,
    auto_zwj: bool = true,
    per_syllable: bool = false,
    random: bool = false,
    nesting: u8 = max_nesting,
    /// MarkBase and MarkLig: the last base found, and how far the search has looked.
    last_base: ?usize = null,
    last_base_until: usize = 0,
    /// Some axis is away from its default, so VariationIndex tables count.
    varies: bool = false,

    pub fn init(font: *const Font, b: *Buffer, table: *const layout.Table, gdef: *const layout.Gdef) Context {
        return .{ .font = font, .b = b, .table = table, .gdef = gdef, .varies = variations.active(font.coords) };
    }

    pub const Settings = struct { mask: u32, auto_zwnj: bool, auto_zwj: bool, per_syllable: bool, random: bool };

    /// Run a lookup over the whole buffer.
    /// `ready` holds the lookup's subtables, or nothing.
    pub fn applyLookup(c: *Context, l: Lookup, digest: layout.Digest, ready: []const Lookup.Ready, s: Settings) void {
        const b = c.b;
        if (b.len == 0 or s.mask == 0) return;
        c.mask = s.mask;
        c.auto_zwnj = s.auto_zwnj;
        c.auto_zwj = s.auto_zwj;
        c.per_syllable = s.per_syllable;
        c.random = s.random;
        c.last_base = null;
        c.last_base_until = 0;
        b.charge(1 + b.len / 16);
        if (!b.ok) return;
        c.setProps(l.props());
        if (l.reverse()) {
            b.idx = b.len;
            while (b.idx > 0 and b.ok) {
                b.idx -= 1;
                const i = b.info[b.idx];
                if (digest.mayHave(i.glyph) and i.mask & c.mask != 0 and c.visible(i, c.props)) _ = c.atReady(l, ready);
            }
            return;
        }
        var first: usize = 0;
        while (first < b.len) : (first += 1) {
            const i = &b.info[first];
            if (i.mask & c.mask != 0 and digest.mayHave(i.glyph) and c.visible(i.*, c.props)) break;
        } else {
            if (!l.gpos) b.have_positions = false;
            b.idx = if (l.gpos) b.len else 0;
            return;
        }
        if (!l.gpos) b.clearOutput();
        b.idx = 0;
        while (b.ok) {
            var j = @max(b.idx, first);
            while (j < b.len) : (j += 1) {
                const i = &b.info[j];
                if (i.mask & c.mask != 0 and digest.mayHave(i.glyph) and c.visible(i.*, c.props)) break;
            }
            if (j > b.idx) b.nextGlyphs(j - b.idx);
            if (b.idx >= b.len or !b.ok) break;
            // The charge bounds a rule that matches for ever without moving on.
            if (c.atReady(l, ready)) b.charge(1) else b.nextGlyph();
        }
        if (!l.gpos) b.sync();
    }

    fn setProps(c: *Context, props: u32) void {
        c.props = props;
        // A mark filtering set the font does not have filters nothing.
        if (props & LookupFlag.use_mark_filtering_set != 0 and props >> 16 >= c.gdef.markSetCount())
            c.props &= ~LookupFlag.use_mark_filtering_set;
    }

    /// `at`, passing over the subtables that cannot start here. They cost the same.
    fn atReady(c: *Context, l: Lookup, ready: []const Lookup.Ready) bool {
        if (ready.len == 0) return c.at(l);
        const gid = c.b.cur().glyph;
        for (ready) |*r| {
            c.b.charge(1);
            if (!c.b.ok) return false;
            if (!r.digest.mayHave(gid)) continue;
            if (if (l.gpos) c.position(r.subtable) else c.substitute(r.subtable)) return true;
        }
        return false;
    }

    /// Try the lookup's subtables at the cursor.
    fn at(c: *Context, l: Lookup) bool {
        for (0..l.count()) |i| {
            // Beyond what HarfBuzz charges: subtables and rules that do not apply. Damaged
            // counts can offer 65,535 of each at every glyph.
            c.b.charge(1);
            if (!c.b.ok) return false;
            const s = l.subtable(i);
            if (if (l.gpos) c.position(s) else c.substitute(s)) return true;
        }
        return false;
    }

    fn recurse(c: *Context, index: u16) bool {
        if (c.nesting == 0) {
            c.b.ok = false;
            return false;
        }
        const l = c.table.lookup(index);
        c.b.charge(1 + l.count() / 16);
        if (!c.b.ok or !l.uniform()) return false;
        c.nesting -= 1;
        const saved = c.props;
        c.setProps(l.props());
        const r = c.at(l);
        c.props = saved;
        c.nesting += 1;
        return r;
    }

    /// Does LookupFlag let the lookup see this glyph?
    fn visible(c: *const Context, i: GlyphInfo, props: u32) bool {
        const g: u32 = i.glyph_props;
        if (g & props & LookupFlag.ignore != 0) return false;
        if (g & Props.mark != 0) {
            if (props & LookupFlag.use_mark_filtering_set != 0) return c.gdef.markSetCovers(props >> 16, i.glyph);
            if (props & LookupFlag.mark_attachment_type != 0) return props & 0xFF00 == g & 0xFF00;
        }
        return true;
    }

    // ---- matching ----

    const Skipper = struct {
        c: *Context,
        props: u32,
        mask: u32,
        ignore_zwnj: bool,
        ignore_zwj: bool,
        ignore_hidden: bool,
        /// Stay inside this syllable; 0 for no limit.
        syllable: u8,
        m: Matcher,
        idx: usize,

        /// `context` for backtrack and lookahead, which see every glyph and skip more joiners.
        fn init(c: *Context, context: bool, m: Matcher, idx: usize) Skipper {
            const gpos = c.table.gpos;
            return .{
                .c = c,
                .props = c.props,
                .mask = if (context) std.math.maxInt(u32) else c.mask,
                .ignore_zwnj = gpos or (context and c.auto_zwnj),
                .ignore_zwj = context or c.auto_zwj,
                .ignore_hidden = gpos,
                .syllable = if (!gpos and c.per_syllable and c.b.idx < c.b.len) c.b.cur().syllable else 0,
                .m = m,
                .idx = idx,
            };
        }

        const Result = enum { match, no_match, skip };

        /// Is the glyph one that is always skipped, one skipped unless it matches, or neither?
        fn skips(s: *const Skipper, i: GlyphInfo) enum { no, yes, maybe } {
            if (!s.c.visible(i, s.props)) return .yes;
            if (i.isIgnorable() and (s.ignore_zwnj or !i.isZwnj()) and
                (s.ignore_zwj or !i.isZwj()) and (s.ignore_hidden or !i.isHidden())) return .maybe;
            return .no;
        }

        fn match(s: *const Skipper, i: GlyphInfo, value: u16) Result {
            if (s.syllable != 0 and s.syllable != i.syllable) return .no_match;
            const skip = s.skips(i);
            if (skip == .yes) return .skip;
            if (i.mask & s.mask != 0) {
                if (s.m == .any) {
                    if (skip == .no) return .match;
                } else if (s.m.matches(i.glyph, value)) return .match;
            }
            return if (skip == .no) .no_match else .skip;
        }

        /// Step to the next glyph that counts. On failure `unsafe` is how far the answer
        /// depended on the text.
        fn next(s: *Skipper, value: u16, unsafe: *usize) bool {
            const b = s.c.b;
            const start = s.idx;
            while (s.idx + 1 < b.len) {
                s.idx += 1;
                switch (s.match(b.info[s.idx], value)) {
                    .skip => continue,
                    .match => {
                        b.charge((s.idx - start - 1) / steps_per_unit);
                        return true;
                    },
                    .no_match => {
                        b.charge((s.idx - start - 1) / steps_per_unit);
                        unsafe.* = s.idx + 1;
                        return false;
                    },
                }
            }
            b.charge((s.idx - start) / steps_per_unit);
            unsafe.* = b.len;
            return false;
        }

        /// The same towards the start, over what has been output.
        fn prev(s: *Skipper, value: u16, unsafe: *usize) bool {
            const b = s.c.b;
            const o = b.out();
            const start = s.idx;
            while (s.idx > 0) {
                s.idx -= 1;
                switch (s.match(o[s.idx], value)) {
                    .skip => continue,
                    .match => {
                        b.charge((start - s.idx - 1) / steps_per_unit);
                        return true;
                    },
                    .no_match => {
                        b.charge((start - s.idx - 1) / steps_per_unit);
                        unsafe.* = @max(1, s.idx) - 1;
                        return false;
                    },
                }
            }
            b.charge((start - s.idx) / steps_per_unit);
            unsafe.* = 0;
            return false;
        }
    };

    /// Where the input glyphs of a match are.
    const Match = struct {
        at: [max_context]usize = undefined,
        /// One past the last; on a failed match, how far it looked.
        end: usize = 0,
        /// Ligature components the glyphs stand for.
        components: u32 = 0,
    };

    /// Match `count` glyphs from the cursor; `input` holds the values from the second on.
    fn matchInput(c: *Context, count: usize, input: Values, m: Matcher, r: *Match) bool {
        const b = c.b;
        const first = b.cur().*;
        r.at[0] = b.idx;
        r.end = b.idx + 1;
        r.components = first.ligCount();
        if (count == 1) return true;
        r.end = 0;
        if (count == 0 or count > max_context) return false;
        var s = Skipper.init(c, false, m, b.idx);
        // Glyphs attached to different components of one ligature must not ligate with each
        // other, unless this lookup ignores that ligature; glyphs attached to none must not
        // ligate with ones that are, unless to their own first glyph.
        const id = first.ligId();
        const comp = first.ligComp();
        var base: enum { unknown, stays, skipped } = .unknown;
        for (1..count) |i| {
            if (!s.next(input.at(i - 1), &r.end)) return false;
            r.at[i] = s.idx;
            const g = b.info[s.idx];
            if (id != 0 and comp != 0) {
                if (id != g.ligId() or comp != g.ligComp()) {
                    if (base == .unknown) {
                        const o = b.out();
                        var j = b.out_len;
                        var found = false;
                        while (j > 0 and o[j - 1].ligId() == id) {
                            j -= 1;
                            if (o[j].ligComp() == 0) {
                                found = true;
                                break;
                            }
                        }
                        b.charge(b.out_len - j);
                        base = if (found and s.skips(o[j]) == .yes) .skipped else .stays;
                    }
                    if (base == .stays) return false;
                }
            } else if (g.ligId() != 0 and g.ligComp() != 0 and g.ligId() != id) return false;
            r.components += g.ligCountInLigation();
        }
        r.end = s.idx + 1;
        return true;
    }

    fn matchBacktrack(c: *Context, count: usize, values: Values, m: Matcher, start: *usize) bool {
        start.* = c.b.backtrackLen();
        if (count == 0) return true;
        var s = Skipper.init(c, true, m, start.*);
        const from = s.idx;
        defer c.b.charge((from - s.idx) / steps_per_unit);
        for (0..count) |i| if (!s.prev(values.at(i), start)) return false;
        start.* = s.idx;
        return true;
    }

    fn matchLookahead(c: *Context, count: usize, values: Values, m: Matcher, from: usize, end: *usize) bool {
        end.* = from;
        if (count == 0) return true;
        var s = Skipper.init(c, true, m, from - 1);
        defer c.b.charge((s.idx + 1 - from) / steps_per_unit);
        for (0..count) |i| if (!s.next(values.at(i), end)) return false;
        end.* = s.idx + 1;
        return true;
    }

    // ---- contextual lookups ----

    /// A (chained) rule: arrays of values and of (sequence index, lookup) records.
    const Rule = struct {
        back: Values = .{},
        back_count: usize = 0,
        input: Values,
        /// Counts the first glyph, which has no value.
        input_count: usize,
        ahead: Values = .{},
        ahead_count: usize = 0,
        records: Data,
        record_count: usize,
        chained: bool = true,
    };

    const Matchers = struct { back: Matcher = .glyph, input: Matcher = .glyph, ahead: Matcher = .glyph };

    fn applyRule(c: *Context, r: Rule, m: Matchers) bool {
        const b = c.b;
        b.charge(1);
        if (r.input_count > max_context or !b.ok) return false;
        var in: Match = .{};
        var end = b.idx;
        if (!c.matchInput(r.input_count, r.input, m.input, &in)) {
            if (!r.chained) b.unsafeToConcat(b.idx, in.end);
            return false;
        }
        end = in.end;
        if (!c.matchLookahead(r.ahead_count, r.ahead, m.ahead, in.end, &end)) {
            b.unsafeToConcat(b.idx, end);
            return false;
        }
        var start: usize = 0;
        if (!c.matchBacktrack(r.back_count, r.back, m.back, &start)) {
            b.unsafeToConcatFromOut(start, end);
            return false;
        }
        if (r.chained) b.unsafeToBreakFromOut(start, end) else b.unsafeToBreak(b.idx, end);
        c.applyRecords(r, &in);
        return true;
    }

    fn applyRecords(c: *Context, r: Rule, in: *Match) void {
        const b = c.b;
        var count = r.input_count;
        // From here on positions count from the start of the output.
        const done = b.backtrackLen();
        var end: usize = done + (in.end - b.idx);
        const cursor = b.idx;
        for (in.at[0..count]) |*p| p.* = p.* - cursor + done;

        for (0..r.records.clamp(0, r.record_count, 4)) |k| {
            if (!b.ok) break;
            const seq: usize = r.records.u16At(k * 4);
            const orig = b.backtrackLen() + b.lookaheadLen();
            if (seq >= count or in.at[seq] >= orig) {
                b.charge(1);
                continue;
            }
            if (!b.moveTo(in.at[seq])) break;
            if (b.ops <= 0) break;
            if (!c.recurse(r.records.u16At(k * 4 + 2))) continue;
            const now = b.backtrackLen() + b.lookaheadLen();
            if (now == orig) continue;

            // The lookup changed the length: assume glyphs came or went just after `seq`.
            var change = @as(isize, @intCast(now)) - @as(isize, @intCast(orig));
            const here: isize = @intCast(in.at[seq]);
            var e = @as(isize, @intCast(end)) + change;
            if (e < here) {
                change += here - e;
                e = here;
            }
            end = @intCast(e);
            var next = seq + 1;
            if (change > 0) {
                const n: usize = @intCast(change);
                if (n + count > max_context) break;
                @memmove(in.at[next + n .. count + n], in.at[next..count]);
                next += n;
                count += n;
            } else {
                const n: usize = @min(@as(usize, @intCast(-change)), count - next);
                change = -@as(isize, @intCast(n));
                @memmove(in.at[next .. count - n], in.at[next + n .. count]);
                count -= n;
            }
            for (seq + 1..next) |j| in.at[j] = in.at[j - 1] + 1;
            for (in.at[next..count]) |*p| p.* = @intCast(@max(0, @as(isize, @intCast(p.*)) + change));
        }
        _ = b.moveTo(end);
    }

    fn sequenceRule(t: Data) Rule {
        const n: usize = t.u16At(0);
        const rest = if (n > 0) n - 1 else 0;
        return .{
            .input = .{ .d = t.from(4) },
            .input_count = n,
            .records = t.from(4 + rest * 2),
            .record_count = t.u16At(2),
            .chained = false,
        };
    }

    /// `first` says whether the input array has a value for the first glyph (format 3).
    fn chainRule(t: Data, first: bool) Rule {
        const nb: usize = t.u16At(0);
        const in = 2 + nb * 2;
        const ni: usize = t.u16At(in);
        const stored = if (first) ni else ni -| 1;
        const ahead = in + 2 + stored * 2;
        const na: usize = t.u16At(ahead);
        const rec = ahead + 2 + na * 2;
        return .{
            .back = .{ .d = t.from(2) },
            .back_count = nb,
            .input = .{ .d = t.from(in + 2 + (if (first) @as(usize, 2) else 0)) },
            .input_count = ni,
            .ahead = .{ .d = t.from(ahead + 2) },
            .ahead_count = na,
            .records = t.from(rec + 2),
            .record_count = t.u16At(rec),
        };
    }

    /// The next one or two glyphs, for discarding rules before matching them in full.
    const Peek = struct { first: ?usize = null, second: ?usize = null, unsafe: usize = 0 };

    /// Null when a glyph ahead is one that rules may or may not skip: then nothing can be
    /// said in advance.
    fn peek(c: *Context) ?Peek {
        const b = c.b;
        var p: Peek = .{};
        var s = Skipper.init(c, true, .always, b.idx);
        if (!s.next(0, &p.unsafe)) return p;
        if (s.skips(b.info[s.idx]) != .no) return null;
        p.first = s.idx;
        var ignored: usize = 0;
        if (s.next(0, &ignored)) {
            if (s.skips(b.info[s.idx]) != .no) return null;
            p.second = s.idx;
        }
        return p;
    }

    /// Try a set of rules in order. In a longer set, rules the next two glyphs rule out are
    /// passed over; `unsafe` is then how far those glyphs reach.
    fn applyRules(c: *Context, set: Data, chain: bool, m: Matchers) bool {
        const b = c.b;
        const n = set.clamp(2, set.u16At(0), 2);
        const seen: ?Peek = if (n > 4) c.peek() else null;
        var unsafe: ?usize = null;
        var i: usize = 0;
        b.charge(n / 8);
        while (i < n and b.ok) : (i += 1) {
            const t = set.at16(2 + i * 2);
            const r = if (chain) chainRule(t, false) else sequenceRule(t);
            if (seen) |p| {
                const inputs = @max(r.input_count, 1);
                const first = p.first orelse {
                    if (inputs > 1 or r.ahead_count > 0) {
                        unsafe = p.unsafe;
                        continue;
                    }
                    if (c.applyRule(r, m)) {
                        if (unsafe) |u| b.unsafeToConcat(b.idx, u);
                        return true;
                    }
                    continue;
                };
                if (!c.couldFollow(r, m, first, 1)) {
                    unsafe = unsafe orelse first + 1;
                    // The rules after this one that want the same glyph fail with it.
                    if (inputs > 1) while (i + 1 < n) : (i += 1) {
                        const u = set.at16(2 + (i + 1) * 2);
                        const q = if (chain) chainRule(u, false) else sequenceRule(u);
                        if (q.input_count <= 1 or q.input.at(0) != r.input.at(0)) break;
                    };
                    continue;
                }
                if (p.second) |second| if (!c.couldFollow(r, m, second, 2)) {
                    unsafe = second + 1;
                    continue;
                };
            }
            if (c.applyRule(r, m)) {
                if (unsafe) |u| b.unsafeToConcat(b.idx, u);
                return true;
            }
        }
        if (unsafe) |u| b.unsafeToConcat(b.idx, u);
        return false;
    }

    /// Does the glyph at `at`, `k` places after the first, fit the rule there?
    fn couldFollow(c: *const Context, r: Rule, m: Matchers, pos: usize, k: usize) bool {
        const gid = c.b.info[pos].glyph;
        const inputs = @max(r.input_count, 1);
        if (inputs > k) return m.input.matches(gid, r.input.at(k - 1));
        const j = k - inputs;
        return j >= r.ahead_count or m.ahead.matches(gid, r.ahead.at(j));
    }

    fn contextual(c: *Context, t: Data, chain: bool) bool {
        const gid = c.b.cur().glyph;
        switch (t.u16At(0)) {
            1 => {
                const i = coverage(t.at16(2), gid) orelse return false;
                if (i >= t.u16At(4)) return false;
                return c.applyRules(t.at16(6 + @as(usize, i) * 2), chain, .{});
            },
            2 => {
                _ = coverage(t.at16(2), gid) orelse return false;
                if (!chain) {
                    const classes = t.at16(4);
                    const k = classOf(classes, gid);
                    if (k >= t.u16At(6)) return false;
                    return c.applyRules(t.at16(8 + @as(usize, k) * 2), false, .{ .input = .{ .class = classes } });
                }
                const input = t.at16(6);
                const k = classOf(input, gid);
                if (k >= t.u16At(10)) return false;
                return c.applyRules(t.at16(12 + @as(usize, k) * 2), true, .{
                    .back = .{ .class = t.at16(4) },
                    .input = .{ .class = input },
                    .ahead = .{ .class = t.at16(8) },
                });
            },
            3 => {
                const m: Matchers = .{ .back = .{ .coverage = t }, .input = .{ .coverage = t }, .ahead = .{ .coverage = t } };
                if (chain) {
                    const body = t.from(2);
                    const nb: usize = body.u16At(0);
                    if (body.u16At(2 + nb * 2) == 0) return false;
                    _ = coverage(t.at16(2 + 4 + nb * 2), gid) orelse return false;
                    return c.applyRule(chainRule(body, true), m);
                }
                const n: usize = t.u16At(2);
                if (n == 0) return false;
                _ = coverage(t.at16(6), gid) orelse return false;
                return c.applyRule(.{
                    .input = .{ .d = t.from(8) },
                    .input_count = n,
                    .records = t.from(6 + n * 2),
                    .record_count = t.u16At(4),
                    .chained = false,
                }, m);
            },
            else => return false,
        }
    }

    // ---- GSUB ----

    fn substitute(c: *Context, s: Lookup.Subtable) bool {
        const t = s.d;
        const b = c.b;
        const gid = b.cur().glyph;
        switch (s.kind) {
            1 => {
                const i = coverage(t.at16(2), gid) orelse return false;
                const g = switch (t.u16At(0)) {
                    1 => (gid +% t.u16At(4)) & 0xFFFF,
                    2 => if (i < t.clamp(6, t.u16At(4), 2)) t.u16At(6 + @as(usize, i) * 2) else return false,
                    else => return false,
                };
                c.replace(g);
                return true;
            },
            2 => {
                if (t.u16At(0) != 1) return false;
                const i = coverage(t.at16(2), gid) orelse return false;
                if (i >= t.u16At(4)) return false;
                return c.multiple(t.at16(6 + @as(usize, i) * 2));
            },
            3 => {
                if (t.u16At(0) != 1) return false;
                const i = coverage(t.at16(2), gid) orelse return false;
                if (i >= t.u16At(4)) return false;
                return c.alternate(t.at16(6 + @as(usize, i) * 2));
            },
            4 => {
                if (t.u16At(0) != 1) return false;
                const i = coverage(t.at16(2), gid) orelse return false;
                if (i >= t.u16At(4)) return false;
                return c.ligatureSet(t.at16(6 + @as(usize, i) * 2));
            },
            5 => return c.contextual(t, false),
            6 => return c.contextual(t, true),
            8 => return c.reverseChain(t),
            else => return false,
        }
    }

    /// Update the current glyph's class for the glyph it is about to become.
    fn setClass(c: *Context, gid: u32, guess: u16, ligated: bool, component: bool) void {
        const i = c.b.cur();
        var p = i.glyph_props | Props.substituted;
        if (ligated) p = (p | Props.ligated) & ~Props.multiplied;
        if (component) p |= Props.multiplied;
        if (c.gdef.hasClasses()) {
            p = (p & Props.preserve) | c.gdef.glyphProps(gid);
        } else if (guess != 0) p = (p & Props.preserve) | guess;
        i.glyph_props = p;
    }

    fn replace(c: *Context, gid: u32) void {
        c.setClass(gid, 0, false, false);
        c.b.replaceGlyph(gid);
    }

    fn multiple(c: *Context, seq: Data) bool {
        const b = c.b;
        const n = seq.clamp(2, seq.u16At(0), 2);
        if (n == 1) {
            c.replace(seq.u16At(2));
            return true;
        }
        if (n == 0) {
            // The spec forbids an empty sequence; everyone deletes the glyph.
            if (seq.isEmpty()) return false;
            b.deleteGlyph();
            return true;
        }
        const class: u16 = if (b.cur().isLigature()) Props.base else 0;
        const id = b.cur().ligId();
        for (0..n) |i| {
            if (id == 0) b.cur().setLigMark(0, @intCast(i));
            const g = seq.u16At(2 + i * 2);
            c.setClass(g, class, false, true);
            b.outputGlyph(g);
            if (!b.ok) break;
        }
        b.skipGlyph();
        return true;
    }

    fn alternate(c: *Context, set: Data) bool {
        const b = c.b;
        const n: u32 = @intCast(set.clamp(2, set.u16At(0), 2));
        if (n == 0) return false;
        var k = (c.mask & b.cur().mask) >> @intCast(@min(31, @ctz(c.mask)));
        if (k == 255 and c.random) {
            b.unsafeToBreakAll();
            // Wraps in 32 bits, as HarfBuzz's does: the sequence is part of what fonts are tested with.
            b.random_state = b.random_state *% 48271 % 2147483647;
            k = b.random_state % n + 1;
        }
        if (k > n or k == 0) return false;
        c.replace(set.u16At(2 + @as(usize, k - 1) * 2));
        return true;
    }

    fn ligatureSet(c: *Context, set: Data) bool {
        const b = c.b;
        const n = set.clamp(2, set.u16At(0), 2);
        const seen: ?Peek = if (n > 1) c.peekOne() else null;
        var unsafe: ?usize = null;
        b.charge(n / 8);
        for (0..n) |k| {
            if (!b.ok) return false;
            const t = set.at16(2 + k * 2);
            if (seen) |p| {
                if (t.u16At(2) > 1 and t.u16At(4) != b.info[p.first.?].glyph) {
                    unsafe = p.first.? + 1;
                    continue;
                }
            }
            if (c.ligature(t)) {
                if (unsafe) |u| b.unsafeToConcat(b.idx, u);
                return true;
            }
        }
        if (unsafe) |u| b.unsafeToConcat(b.idx, u);
        return false;
    }

    /// The next glyph, if there is one and it cannot be skipped.
    fn peekOne(c: *Context) ?Peek {
        const b = c.b;
        var p: Peek = .{};
        var s = Skipper.init(c, true, .always, b.idx);
        if (!s.next(0, &p.unsafe) or s.skips(b.info[s.idx]) != .no) return null;
        p.first = s.idx;
        return p;
    }

    fn ligature(c: *Context, t: Data) bool {
        const b = c.b;
        const n: usize = t.u16At(2);
        if (!b.ok or n == 0) return false;
        const gid = t.u16At(0);
        if (n == 1) {
            c.replace(gid);
            return true;
        }
        var m: Match = .{};
        if (!c.matchInput(n, .{ .d = t.from(4) }, .glyph, &m)) {
            b.unsafeToConcat(b.idx, m.end);
            return false;
        }
        c.ligate(n, &m, gid);
        return true;
    }

    fn ligate(c: *Context, n: usize, m: *const Match, gid: u32) void {
        const b = c.b;
        b.mergeClusters(b.idx, m.end);
        // Marks alone make a mark; a base and marks make a base, so that marks after it still
        // attach to it. Only the rest is a ligature with components of its own.
        const first = b.info[m.at[0]];
        const marks_follow = for (m.at[1..n]) |p| {
            if (!b.info[p].isMark()) break false;
        } else true;
        const is_mark = marks_follow and first.isMark();
        const is_ligature = !(marks_follow and (first.isBase() or first.isMark()));
        const id: u8 = if (is_ligature) b.nextLigId() else 0;
        var last_id = b.cur().ligId();
        var last_count = b.cur().ligCount();
        var so_far = last_count;
        if (is_ligature) {
            b.cur().setLigature(id, m.components);
            if (b.cur().gc() == .mn) b.cur().setGc(.lo);
        }
        c.setClass(gid, if (is_ligature) Props.ligature else 0, true, false);
        b.replaceGlyph(gid);
        for (m.at[1..n]) |p| {
            while (b.idx < p and b.ok) {
                if (is_ligature) {
                    const comp = b.cur().ligComp();
                    const k = if (comp == 0) last_count else comp;
                    b.cur().setLigMark(id, so_far - last_count + @min(k, last_count));
                }
                b.nextGlyph();
            }
            if (b.idx >= b.len) return;
            last_id = b.cur().ligId();
            last_count = b.cur().ligCountInLigation();
            so_far += last_count;
            b.idx += 1;
        }
        if (!is_mark and last_id != 0) {
            // Marks after the last component belonged to it; now they belong to the whole.
            var i = b.idx;
            while (i < b.len) : (i += 1) {
                const g = &b.info[i];
                const comp = g.ligComp();
                if (g.ligId() != last_id or comp == 0) break;
                g.setLigMark(id, so_far - last_count + @min(comp, last_count));
            }
            b.charge(i - b.idx);
        }
    }

    fn reverseChain(c: *Context, t: Data) bool {
        const b = c.b;
        if (t.u16At(0) != 1 or c.nesting != max_nesting) return false;
        const i = coverage(t.at16(2), b.cur().glyph) orelse return false;
        const nb: usize = t.u16At(4);
        const ahead = 6 + nb * 2;
        const na: usize = t.u16At(ahead);
        const sub = ahead + 2 + na * 2;
        if (i >= t.clamp(sub + 2, t.u16At(sub), 2)) return false;
        const m: Matcher = .{ .coverage = t };
        var start: usize = 0;
        var end: usize = 0;
        if (c.matchBacktrack(nb, .{ .d = t.from(6) }, m, &start) and
            c.matchLookahead(na, .{ .d = t.from(ahead + 2) }, m, b.idx + 1, &end))
        {
            b.unsafeToBreakFromOut(start, end);
            const g = t.u16At(sub + 2 + @as(usize, i) * 2);
            c.setClass(g, 0, false, false);
            b.cur().glyph = g;
            return true;
        }
        b.unsafeToConcatFromOut(start, end);
        return false;
    }

    // ---- GPOS ----

    fn position(c: *Context, s: Lookup.Subtable) bool {
        return switch (s.kind) {
            1 => c.single(s.d),
            2 => c.pair(s.d),
            3 => c.cursive(s.d),
            4 => c.markToBase(s.d, false),
            5 => c.markToBase(s.d, true),
            6 => c.markToMark(s.d),
            7 => c.contextual(s.d, false),
            8 => c.contextual(s.d, true),
            else => false,
        };
    }

    /// Bytes of a value record.
    fn valueSize(format: u16) usize {
        return @as(usize, @popCount(@as(u8, @truncate(format)))) * 2;
    }

    /// Add a value record to a position; true when any of it was non-zero.
    fn applyValue(c: *Context, t: Data, off: usize, format: u16, p: *GlyphPosition) bool {
        if (format == 0) return false;
        const f = c.font;
        const horizontal = c.b.direction.horizontal();
        var any = false;
        var o = off;
        for (0..4) |k| {
            if (format & (@as(u16, 1) << @intCast(k)) != 0) {
                const v = t.i16At(o);
                o += 2;
                switch (k) {
                    0 => p.x_offset +|= f.scaleX(v),
                    1 => p.y_offset +|= f.scaleY(v),
                    2 => if (horizontal) {
                        p.x_advance +|= f.scaleX(v);
                    },
                    // Font y grows upward, vertical advances downward.
                    else => if (!horizontal) {
                        p.y_advance -|= f.scaleY(v);
                    },
                }
                any = any or (v != 0 and (k < 2 or horizontal == (k == 2)));
            }
        }
        if (format & 0xF0 == 0) return any;
        const varies = c.varies;
        const use_x = f.x_ppem != 0 or varies;
        const use_y = f.y_ppem != 0 or varies;
        if (!use_x and !use_y) return any;
        for (0..4) |k| {
            if (format & (@as(u16, 0x10) << @intCast(k)) == 0) continue;
            const adjust = t.at16(o);
            if (t.u16At(o) != 0) any = true;
            o += 2;
            switch (k) {
                0 => if (use_x) {
                    p.x_offset +|= c.deviceX(adjust);
                },
                1 => if (use_y) {
                    p.y_offset +|= c.deviceY(adjust);
                },
                2 => if (use_x and horizontal) {
                    p.x_advance +|= c.deviceX(adjust);
                },
                else => if (use_y and !horizontal) {
                    p.y_advance -|= c.deviceY(adjust);
                },
            }
        }
        return any;
    }

    fn deviceX(c: *Context, d: Data) i32 {
        return round(c.device(d, c.font.x_ppem, c.font.x_scale));
    }

    fn deviceY(c: *Context, d: Data) i32 {
        return round(c.device(d, c.font.y_ppem, c.font.y_scale));
    }

    /// A Device or VariationIndex table's adjustment, scaled.
    fn device(c: *Context, d: Data, ppem: u16, scale: i32) f32 {
        const format = d.u16At(4);
        if (format == 0x8000) {
            if (!c.b.ok) return 0;
            var work: usize = 0;
            const v = variations.delta(c.gdef.var_store, d.u16At(0), d.u16At(2), c.font.coords, &work);
            c.b.charge(work / variations.work_per_unit);
            return v * @as(f32, @floatFromInt(scale)) / @as(f32, @floatFromInt(c.font.face.upem));
        }
        if (format < 1 or format > 3 or ppem == 0) return 0;
        const start = d.u16At(0);
        if (ppem < start or ppem > d.u16At(2)) return 0;
        const s = ppem - start;
        const f: u4 = @intCast(format);
        const word = d.u16At(6 + @as(usize, s >> (4 - f)) * 2);
        const slot = s & ((@as(u16, 1) << (4 - f)) - 1);
        const bits: u5 = @as(u5, 1) << @as(u3, @intCast(f));
        const shift: u4 = @intCast(16 - (slot + 1) * bits);
        const mask = (@as(u32, 1) << bits) - 1;
        var v: i32 = @intCast((word >> shift) & mask);
        if (v >= (mask + 1) >> 1) v -= @intCast(mask + 1);
        return @floatFromInt(@divTrunc(@as(i64, v) * scale, ppem));
    }

    fn single(c: *Context, t: Data) bool {
        const b = c.b;
        const i = coverage(t.at16(2), b.cur().glyph) orelse return false;
        const format = t.u16At(4);
        switch (t.u16At(0)) {
            1 => _ = c.applyValue(t, 6, format, &b.pos[b.idx]),
            2 => {
                if (i >= t.u16At(6)) return false;
                _ = c.applyValue(t, 8 + @as(usize, i) * valueSize(format), format, &b.pos[b.idx]);
            },
            else => return false,
        }
        b.idx += 1;
        return true;
    }

    fn pair(c: *Context, t: Data) bool {
        const b = c.b;
        const gid = b.cur().glyph;
        const i = coverage(t.at16(2), gid) orelse return false;
        const format = t.u16At(0);
        if (format != 1 and format != 2) return false;
        var s = Skipper.init(c, false, .any, b.idx);
        var unsafe: usize = 0;
        if (!s.next(0, &unsafe)) {
            b.unsafeToConcat(b.idx, unsafe);
            return false;
        }
        const j = s.idx;
        const second = b.info[j].glyph;
        const f1 = t.u16At(4);
        const f2 = t.u16At(6);
        const n1 = valueSize(f1);
        const n2 = valueSize(f2);
        // Offsets to Device tables count from the PairSet in format 1.
        var base = t;
        const off = if (format == 1) found: {
            if (i < t.u16At(8)) {
                base = t.at16(10 + @as(usize, i) * 2);
                const size = 2 + n1 + n2;
                var lo: usize = 0;
                var hi = base.clamp(2, base.u16At(0), size);
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    const g = base.u16At(2 + mid * size);
                    if (g < second) lo = mid + 1 else if (g > second) hi = mid else break :found 2 + mid * size + 2;
                }
            }
            b.unsafeToConcat(b.idx, j + 1);
            return false;
        } else found: {
            const k1 = classOf(t.at16(8), gid);
            const k2 = classOf(t.at16(10), second);
            const c2 = t.u16At(14);
            if (k1 >= t.u16At(12) or k2 >= c2) {
                b.unsafeToConcat(b.idx, j + 1);
                return false;
            }
            break :found 16 + (@as(usize, k1) * c2 + k2) * (n1 + n2);
        };
        const a = c.applyValue(base, off, f1, &b.pos[b.idx]);
        const z = c.applyValue(base, off + n1, f2, &b.pos[j]);
        if (a or z) b.unsafeToBreak(b.idx, j + 1) else b.unsafeToConcat(b.idx, j + 1);
        if (n2 != 0) {
            b.unsafeToBreak(b.idx, j + 2);
            b.idx = j + 1;
        } else b.idx = j;
        return true;
    }

    fn anchor(c: *Context, t: Data) [2]f32 {
        const f = c.font;
        var x = f.scaleXf(t.i16At(2));
        var y = f.scaleYf(t.i16At(4));
        if (t.u16At(0) == 3) {
            const varies = c.varies;
            if (f.x_ppem != 0 or varies) x += c.device(t.at16(6), f.x_ppem, f.x_scale);
            if (f.y_ppem != 0 or varies) y += c.device(t.at16(8), f.y_ppem, f.y_scale);
        }
        return .{ x, y };
    }

    fn setChain(p: *GlyphPosition, from: usize, to: usize) bool {
        const d = @as(isize, @intCast(to)) - @as(isize, @intCast(from));
        p.chain = std.math.cast(i16, d) orelse {
            p.chain = 0;
            return false;
        };
        return true;
    }

    fn cursive(c: *Context, t: Data) bool {
        const b = c.b;
        if (t.u16At(0) != 1) return false;
        const cov = t.at16(2);
        const n = t.u16At(4);
        const here = coverage(cov, b.cur().glyph) orelse return false;
        if (here >= n) return false;
        const entry = t.at16(6 + @as(usize, here) * 4);
        if (entry.isEmpty()) return false;
        var s = Skipper.init(c, false, .any, b.idx);
        var unsafe: usize = 0;
        if (!s.prev(0, &unsafe)) {
            b.unsafeToConcatFromOut(unsafe, b.idx + 1);
            return false;
        }
        const i = s.idx;
        const j = b.idx;
        const before = coverage(cov, b.info[i].glyph) orelse n;
        const exit = if (before < n) t.at16(6 + @as(usize, before) * 4 + 2) else Data.empty;
        if (exit.isEmpty()) {
            b.unsafeToConcatFromOut(i, j + 1);
            return false;
        }
        b.unsafeToBreak(i, j + 1);
        const ex = c.anchor(exit);
        const en = c.anchor(entry);
        const pos = b.pos;
        switch (b.direction) {
            .ltr => {
                pos[i].x_advance = round(ex[0]) +| pos[i].x_offset;
                const d = round(en[0]) +| pos[j].x_offset;
                pos[j].x_advance -|= d;
                pos[j].x_offset -|= d;
            },
            .rtl => {
                const d = round(ex[0]) +| pos[i].x_offset;
                pos[i].x_advance -|= d;
                pos[i].x_offset -|= d;
                pos[j].x_advance = round(en[0]) +| pos[j].x_offset;
            },
            // A vertical run is turned to run down before any lookup (shape.nativeDirection).
            .ttb, .btt => {
                pos[i].y_advance = round(ex[1]) +| pos[i].y_offset;
                const d = round(en[1]) +| pos[j].y_offset;
                pos[j].y_advance -|= d;
                pos[j].y_offset -|= d;
            },
        }
        // Across the line, the child follows its parent; which is which is a lookup flag.
        var child = i;
        var parent = j;
        var x = round(en[0] - ex[0]);
        var y = round(en[1] - ex[1]);
        if (c.props & LookupFlag.right_to_left == 0) {
            std.mem.swap(usize, &child, &parent);
            x = 0 -| x;
            y = 0 -| y;
        }
        const horizontal = b.direction.horizontal();
        c.reverseChainOf(child, parent);
        if (setChain(&pos[child], child, parent)) {
            pos[child].attach = .cursive;
            b.scratch.has_attachment = true;
            if (horizontal) pos[child].y_offset = y else pos[child].x_offset = x;
            // Two glyphs must not hang from each other.
            if (pos[parent].chain == 0 -| pos[child].chain) {
                pos[parent].chain = 0;
                if (horizontal) pos[parent].y_offset = 0 else pos[parent].x_offset = 0;
            }
        }
        b.idx += 1;
        return true;
    }

    /// The child is about to get a new parent: turn its old chain around so that everything
    /// it hung from now hangs from it.
    fn reverseChainOf(c: *Context, start: usize, new_parent: usize) void {
        const pos = c.b.positions();
        const horizontal = c.b.direction.horizontal();
        // Collect the path first, then rewrite from its far end, as the recursion would.
        var path: [max_nesting + 2]usize = undefined;
        var n: usize = 0;
        var i = start;
        while (n < path.len - 1) {
            const p = pos[i];
            if (p.chain == 0 or p.attach != .cursive) break;
            pos[i].chain = 0;
            const j = @as(isize, @intCast(i)) + p.chain;
            if (j < 0 or j >= pos.len or j == new_parent or p.chain == std.math.minInt(i16)) break;
            path[n] = i;
            n += 1;
            path[n] = @intCast(j);
            i = @intCast(j);
        }
        while (n > 0) : (n -= 1) {
            const from = path[n - 1];
            const to = path[n];
            if (horizontal) pos[to].y_offset = 0 -| pos[from].y_offset else pos[to].x_offset = 0 -| pos[from].x_offset;
            _ = setChain(&pos[to], to, from);
            pos[to].attach = .cursive;
        }
    }

    /// Find the glyph before the cursor that marks attach to, skipping marks.
    fn findBase(c: *Context, bases: Data, ligatures: bool) ?usize {
        const b = c.b;
        var s = Skipper.init(c, false, .any, b.idx);
        s.props = LookupFlag.ignore_marks;
        if (c.last_base_until > b.idx) {
            c.last_base_until = 0;
            c.last_base = null;
        }
        var j = b.idx;
        while (j > c.last_base_until) : (j -= 1) {
            const r = s.match(b.info[j - 1], 0);
            if (r == .skip) continue;
            if (r == .match) {
                // Of the pieces of a split glyph only the first takes marks, unless the font
                // says it wants this one.
                if (!acceptsMarks(b.info, j - 1, ligatures) and coverage(bases, b.info[j - 1].glyph) == null) continue;
                c.last_base = j - 1;
            } else c.last_base = null;
            break;
        }
        b.charge(b.idx - j);
        if (!b.ok) return null;
        c.last_base_until = b.idx;
        return c.last_base;
    }

    fn acceptsMarks(info: []const GlyphInfo, i: usize, ligatures: bool) bool {
        const g = info[i];
        if (!g.multiplied() or g.ligComp() == 0) return true;
        if (ligatures) return false;
        if (i == 0) return true;
        const p = info[i - 1];
        return p.isMark() or !p.multiplied() or g.ligId() != p.ligId() or g.ligComp() != p.ligComp() + 1;
    }

    fn markToBase(c: *Context, t: Data, ligatures: bool) bool {
        const b = c.b;
        if (t.u16At(0) != 1) return false;
        const mark = coverage(t.at16(2), b.cur().glyph) orelse return false;
        const bases = t.at16(4);
        const i = c.findBase(bases, ligatures) orelse {
            if (b.ok) b.unsafeToConcatFromOut(0, b.idx + 1);
            return false;
        };
        const index = coverage(bases, b.info[i].glyph) orelse {
            b.unsafeToConcatFromOut(i, b.idx + 1);
            return false;
        };
        const classes = t.u16At(6);
        const array = t.at16(10);
        if (!ligatures) return c.attachMark(t.at16(8), mark, array, index, classes, i);
        const lig = if (index < array.u16At(0)) array.at16(2 + @as(usize, index) * 2) else Data.empty;
        const comps: u32 = lig.u16At(0);
        if (comps == 0) {
            b.unsafeToConcatFromOut(i, b.idx + 1);
            return false;
        }
        const id = b.info[i].ligId();
        const m = b.cur();
        const comp = if (id != 0 and id == m.ligId() and m.ligComp() > 0) @min(comps, m.ligComp()) - 1 else comps - 1;
        return c.attachMark(t.at16(8), mark, lig, comp, classes, i);
    }

    fn markToMark(c: *Context, t: Data) bool {
        const b = c.b;
        if (t.u16At(0) != 1) return false;
        const mark = coverage(t.at16(2), b.cur().glyph) orelse return false;
        var s = Skipper.init(c, false, .any, b.idx);
        s.props = c.props & ~LookupFlag.ignore;
        var unsafe: usize = 0;
        if (!s.prev(0, &unsafe)) {
            b.unsafeToConcatFromOut(unsafe, b.idx + 1);
            return false;
        }
        const j = s.idx;
        const g = b.info[j];
        const m = b.cur().*;
        const together = if (m.ligId() == g.ligId())
            m.ligId() == 0 or m.ligComp() == g.ligComp()
        else
            // One of the marks may itself be a ligature.
            (m.ligId() > 0 and m.ligComp() == 0) or (g.ligId() > 0 and g.ligComp() == 0);
        const index = if (g.isMark() and together) coverage(t.at16(4), g.glyph) else null;
        if (index == null) {
            b.unsafeToConcatFromOut(j, b.idx + 1);
            return false;
        }
        return c.attachMark(t.at16(8), mark, t.at16(10), index.?, t.u16At(6), j);
    }

    /// Hang the current mark from glyph `to`: row `row` of `anchors`, column by mark class.
    fn attachMark(c: *Context, marks: Data, mark: u32, anchors: Data, row: u32, classes: u16, to: usize) bool {
        const b = c.b;
        if (mark >= marks.u16At(0) or row >= anchors.u16At(0)) return false;
        const rec = 2 + @as(usize, mark) * 4;
        const class = marks.u16At(rec);
        if (class >= classes) return false;
        const target = anchors.at16(2 + (@as(usize, row) * classes + class) * 2);
        // No anchor here for this class: a later subtable may have one.
        if (target.isEmpty()) return false;
        b.unsafeToBreak(to, b.idx + 1);
        const m = c.anchor(marks.at16(rec + 2));
        const g = c.anchor(target);
        const base = c.crossOffset(to);
        const p = &b.pos[b.idx];
        if (setChain(p, b.idx, to)) {
            p.attach = .mark;
            p.x_offset = round(g[0] - m[0]);
            p.y_offset = round(g[1] - m[1]);
            if (b.direction.horizontal()) p.y_offset +|= base else p.x_offset +|= base;
            b.scratch.has_attachment = true;
        }
        b.idx += 1;
        return true;
    }

    /// Offset across the line of a glyph, with all it hangs from.
    fn crossOffset(c: *Context, start: usize) i32 {
        const pos = c.b.positions();
        const horizontal = c.b.direction.horizontal();
        var i = start;
        var sum = if (horizontal) pos[i].y_offset else pos[i].x_offset;
        var steps: usize = 1;
        while (steps < pos.len and pos[i].attach == .cursive and pos[i].chain != 0) : (steps += 1) {
            const j = @as(isize, @intCast(i)) + pos[i].chain;
            if (j < 0 or j >= pos.len) break;
            i = @intCast(j);
            sum +|= if (horizontal) pos[i].y_offset else pos[i].x_offset;
        }
        c.b.charge(steps / 32);
        return sum;
    }
};

/// Turn attachments into plain offsets once every lookup has run.
pub fn finishOffsets(b: *Buffer) void {
    if (!b.scratch.has_attachment) return;
    if (!b.direction.backward()) {
        for (0..b.len) |i| {
            if (!b.ok) return;
            propagate(b, i, max_nesting);
        }
    } else {
        var i = b.len;
        while (i > 0 and b.ok) {
            i -= 1;
            propagate(b, i, max_nesting);
        }
    }
}

fn propagate(b: *Buffer, i: usize, nesting: u8) void {
    const pos = b.positions();
    const chain = pos[i].chain;
    if (chain == 0) return;
    pos[i].chain = 0;
    const target = @as(isize, @intCast(i)) + chain;
    if (target < 0 or target >= pos.len or nesting == 0) return;
    const j: usize = @intCast(target);
    propagate(b, j, nesting - 1);
    const p = &pos[i];
    const horizontal = b.direction.horizontal();
    if (p.attach == .cursive) {
        if (horizontal) p.y_offset +|= pos[j].y_offset else p.x_offset +|= pos[j].x_offset;
        return;
    }
    if (horizontal) p.x_offset +|= pos[j].x_offset else p.y_offset +|= pos[j].y_offset;
    // The pen has moved from the base to the mark: step back by what lies between.
    b.charge(if (j < i) i - j else j - i);
    if (!b.ok) return;
    const forward = !b.direction.backward();
    if (j < i) {
        if (forward) {
            for (pos[j..i]) |q| {
                p.x_offset -|= q.x_advance;
                p.y_offset -|= q.y_advance;
            }
        } else for (pos[j + 1 .. i + 1]) |q| {
            p.x_offset +|= q.x_advance;
            p.y_offset +|= q.y_advance;
        }
    } else {
        if (forward) {
            for (pos[i..j]) |q| {
                p.x_offset +|= q.x_advance;
                p.y_offset +|= q.y_advance;
            }
        } else for (pos[i + 1 .. j + 1]) |q| {
            p.x_offset -|= q.x_advance;
            p.y_offset -|= q.y_advance;
        }
    }
}

/// Would a GSUB lookup rewrite exactly these glyphs? With `zero_context`, only rules without
/// backtrack or lookahead count. Used by the Indic shaper to ask a font how it is built.
pub fn wouldSubstitute(l: Lookup, digest: layout.Digest, glyphs: []const u32, zero_context: bool, b: *Buffer) bool {
    if (glyphs.len == 0 or !digest.mayHave(glyphs[0])) return false;
    b.charge(1 + l.count());
    if (!b.ok) return false;
    for (0..l.count()) |i| {
        const s = l.subtable(i);
        if (wouldApply(s, glyphs, zero_context, b)) return true;
    }
    return false;
}

fn wouldApply(s: Lookup.Subtable, glyphs: []const u32, zero_context: bool, b: *Buffer) bool {
    const t = s.d;
    switch (s.kind) {
        1, 2, 3, 8 => return glyphs.len == 1 and coverage(t.at16(2), glyphs[0]) != null,
        4 => {
            const i = coverage(t.at16(2), glyphs[0]) orelse return false;
            if (i >= t.u16At(4)) return false;
            const set = t.at16(6 + @as(usize, i) * 2);
            const n = set.clamp(2, set.u16At(0), 2);
            b.charge(n);
            for (0..n) |k| {
                const lig = set.at16(2 + k * 2);
                if (lig.u16At(2) == glyphs.len and wouldMatch(.{ .d = lig.from(4) }, .glyph, glyphs)) return true;
            }
            return false;
        },
        5, 6 => {
            const chain = s.kind == 6;
            var set: Data = .empty;
            var m: Matcher = .glyph;
            switch (t.u16At(0)) {
                1 => {
                    const i = coverage(t.at16(2), glyphs[0]) orelse return false;
                    if (i < t.u16At(4)) set = t.at16(6 + @as(usize, i) * 2);
                },
                2 => {
                    const classes = t.at16(if (chain) 6 else 4);
                    const at: usize = if (chain) 10 else 6;
                    const k = classOf(classes, glyphs[0]);
                    if (k < t.u16At(at)) set = t.at16(at + 2 + @as(usize, k) * 2);
                    m = .{ .class = classes };
                },
                3 => {
                    const nb: usize = if (chain) t.u16At(2) else 0;
                    const in: usize = if (chain) 4 + nb * 2 else 2;
                    const first: usize = if (chain) in + 2 else 6;
                    const n: usize = t.u16At(in);
                    if (n != glyphs.len) return false;
                    if (zero_context and chain and (nb != 0 or t.u16At(in + 2 + n * 2) != 0)) return false;
                    return wouldMatch(.{ .d = t.from(first + 2) }, .{ .coverage = t }, glyphs);
                },
                else => return false,
            }
            const n = set.clamp(2, set.u16At(0), 2);
            b.charge(n);
            for (0..n) |k| {
                const rule = set.at16(2 + k * 2);
                const r = if (chain) Context.chainRule(rule, false) else Context.sequenceRule(rule);
                if (zero_context and (r.back_count != 0 or r.ahead_count != 0)) continue;
                if (r.input_count == glyphs.len and wouldMatch(r.input, m, glyphs)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// Values from the second glyph on.
fn wouldMatch(values: Values, m: Matcher, glyphs: []const u32) bool {
    for (glyphs[1..], 0..) |g, i| if (!m.matches(g, values.at(i))) return false;
    return true;
}
