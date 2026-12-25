//! Text boundaries: UAX #29 extended grapheme clusters and words, UAX #14 line breaks.
//!
//! Each iterator walks a slice of code points once, holds a fixed-size state and allocates
//! nothing. Lookahead only ever skips combining marks up to the next one or two bases, so the
//! work is linear in the text.
const std = @import("std");
const ucd = @import("ucd/segment.zig");

const Gcb = ucd.GraphemeBreak;
const Wb = ucd.WordBreak;
const Lb = ucd.LineBreak;

/// Extended grapheme clusters (UAX #29 §3).
pub const Graphemes = struct {
    text: []const u32,
    pos: usize = 0,

    /// End of the next cluster, or null at the end of the text.
    pub fn next(self: *Graphemes) ?usize {
        if (self.pos >= self.text.len) return null;
        var state: GraphemeState = .{};
        state.feed(self.text[self.pos]);
        var i = self.pos + 1;
        while (i < self.text.len and !state.breakBefore(self.text[i])) : (i += 1) state.feed(self.text[i]);
        self.pos = i;
        return i;
    }
};

/// The rules as a state machine, for callers that stream code points.
pub const GraphemeState = struct {
    prev: Gcb = .control,
    /// GB9c: a linker, then only InCB=Extend.
    linked: bool = false,
    /// GB11: Extended_Pictographic Extend*, and that followed by ZWJ.
    pict: enum { no, base, joined } = .no,
    /// GB12-13: regional indicators so far, modulo 2.
    ri_odd: bool = false,

    pub fn feed(s: *GraphemeState, cp: u32) void {
        const p = ucd.grapheme.get(cp);
        const g: Gcb = @fromBackingInt(@intCast(p.gcb));
        const incb: ucd.ConjunctBreak = @fromBackingInt(@intCast(p.incb));
        s.linked = incb == .linker or (s.linked and incb == .extend);
        s.pict = if (p.pict) .base else if (s.pict == .base and g == .extend) .base else if (s.pict == .base and g == .zwj) .joined else .no;
        s.ri_odd = g == .regional_indicator and !s.ri_odd;
        s.prev = g;
    }

    pub fn breakBefore(s: GraphemeState, cp: u32) bool {
        const p = ucd.grapheme.get(cp);
        const g: Gcb = @fromBackingInt(@intCast(p.gcb));
        const a = s.prev;
        if (a == .cr and g == .lf) return false; // GB3
        if (a == .control or a == .cr or a == .lf) return true; // GB4
        if (g == .control or g == .cr or g == .lf) return true; // GB5
        switch (g) {
            .extend, .zwj, .spacingmark => return false, // GB9, GB9a
            .l, .lv, .lvt => if (a == .l) return false, // GB6
            .v => if (a == .l or a == .lv or a == .v) return false, // GB6, GB7
            .t => if (a == .lv or a == .v or a == .lvt or a == .t) return false, // GB7, GB8
            .regional_indicator => if (s.ri_odd) return false, // GB12, GB13
            else => {},
        }
        if (a == .prepend) return false; // GB9b
        if (s.linked and p.incb == @backingInt(ucd.ConjunctBreak.consonant)) return false; // GB9c
        if (s.pict == .joined and p.pict) return false; // GB11
        return true;
    }
};

/// Word boundaries (UAX #29 §4). A segment is a word when it holds a letter, number or
/// Katakana; `next` returns every boundary, spaces and punctuation included.
pub const Words = struct {
    text: []const u32,
    pos: usize = 0,

    fn class(self: *const Words, i: usize) Wb {
        return ucd.word_break.get(self.text[i]);
    }

    fn ignored(c: Wb) bool {
        return c == .extend or c == .format or c == .zwj;
    }

    /// Class of the first character at or after `i` that WB4 does not ignore.
    fn ahead(self: *const Words, from: usize) Wb {
        var i = from;
        while (i < self.text.len) : (i += 1) {
            const c = self.class(i);
            if (!ignored(c)) return c;
        }
        return .other;
    }

    pub fn next(self: *Words) ?usize {
        const n = self.text.len;
        if (self.pos >= n) return null;
        var i = self.pos;
        // `raw` is the character just before; `a` and `before` the last two not ignored.
        var raw = self.class(i);
        var a = raw;
        var before: Wb = .other;
        var ri_odd = raw == .regional_indicator;
        i += 1;
        while (i < n) : (i += 1) {
            const b = self.class(i);
            if (raw == .cr and b == .lf) { // WB3
                raw = b;
                a = b;
                continue;
            }
            if (newline(raw) or newline(b)) break; // WB3a, WB3b
            const pict = ucd.grapheme.get(self.text[i]).pict;
            if (!(raw == .zwj and pict) and // WB3c
                !(raw == .wsegspace and b == .wsegspace) and // WB3d
                !ignored(b) and // WB4
                self.breaks(before, a, b, i, ri_odd)) break;
            raw = b;
            if (ignored(b)) continue;
            ri_odd = b == .regional_indicator and !ri_odd;
            before = a;
            a = b;
        }
        self.pos = i;
        return i;
    }

    fn newline(c: Wb) bool {
        return c == .cr or c == .lf or c == .newline;
    }

    fn letter(c: Wb) bool {
        return c == .aletter or c == .hebrew_letter;
    }

    fn midLetter(c: Wb) bool {
        return c == .midletter or c == .midnumlet or c == .single_quote;
    }

    fn midNum(c: Wb) bool {
        return c == .midnum or c == .midnumlet or c == .single_quote;
    }

    /// WB5-WB16 between `a` and `b` at `i`.
    fn breaks(self: *const Words, before: Wb, a: Wb, b: Wb, i: usize, ri_odd: bool) bool {
        if (letter(a)) {
            if (letter(b) or b == .numeric or b == .extendnumlet) return false; // WB5, WB9, WB13a
            if (a == .hebrew_letter and b == .single_quote) return false; // WB7a
            if (midLetter(b) and letter(self.ahead(i + 1))) return false; // WB6
            if (a == .hebrew_letter and b == .double_quote and self.ahead(i + 1) == .hebrew_letter) return false; // WB7b
        }
        if (letter(b)) {
            if (midLetter(a) and letter(before)) return false; // WB7
            if (a == .double_quote and b == .hebrew_letter and before == .hebrew_letter) return false; // WB7c
            if (a == .numeric or a == .extendnumlet) return false; // WB10, WB13b
        }
        if (b == .numeric) {
            if (a == .numeric or a == .extendnumlet) return false; // WB8, WB13b
            if (midNum(a) and before == .numeric) return false; // WB11
        }
        if (a == .numeric) {
            if (b == .extendnumlet) return false; // WB13a
            if (midNum(b) and self.ahead(i + 1) == .numeric) return false; // WB12
        }
        if (a == .katakana and (b == .katakana or b == .extendnumlet)) return false; // WB13, WB13a
        if (a == .extendnumlet and (b == .extendnumlet or b == .katakana)) return false; // WB13a, WB13b
        if (a == .regional_indicator and b == .regional_indicator and ri_odd) return false; // WB15, WB16
        return true;
    }
};

pub const LineBreak = struct {
    /// Index the new line would start at.
    pos: usize,
    /// LB4-LB5 (or the end of the text): the line must end here.
    mandatory: bool,
};

/// Line break opportunities (UAX #14 revision 57), default tailoring.
///
/// SA (Thai, Lao, Khmer, Myanmar) resolves to AL as LB1 says without a dictionary, so no
/// opportunity is found inside a run of Thai.
pub const Lines = struct {
    text: []const u32,
    pos: usize = 0,
    state: State = .{},

    /// A character with the CM and ZWJ that LB9 folds into it.
    const Item = struct {
        class: Lb,
        wide: bool = false,
        /// Pi or Pf for QU; unassigned Extended_Pictographic otherwise.
        extra: u2 = 0,
        dotted: bool = false,
        zwj_last: bool = false,
        end: usize = 0,

        fn aksara(it: Item) bool {
            return it.class == .ak or it.class == .as or it.dotted;
        }
        fn quote(it: Item, kind: u2) bool {
            return it.class == .qu and it.extra == kind;
        }
        fn notWide(it: ?Item) bool {
            const i = it orelse return false;
            return !i.wide;
        }
    };
    const pi = 1;
    const pf = 2;

    const State = struct {
        /// The item before the position, the one before it, and the last one that is no SP.
        a: ?Item = null,
        a2: ?Item = null,
        solid: ?Item = null,
        /// LB15a: `solid` is an initial quote with nothing word-like before it.
        opening_quote: bool = false,
        /// LB25: inside NU (SY|IS)*, or just after its CL or CP.
        number: enum { no, digits, closed } = .no,
        ri_odd: bool = false,

        fn push(s: *State, it: Item) void {
            s.number = switch (it.class) {
                .nu => .digits,
                .sy, .is => if (s.number == .digits) .digits else .no,
                .cl, .cp => if (s.number == .digits) .closed else .no,
                else => .no,
            };
            s.ri_odd = it.class == .ri and !s.ri_odd;
            if (it.class != .sp) {
                s.opening_quote = it.quote(pi) and (s.a == null or switch (s.a.?.class) {
                    .bk, .cr, .lf, .nl, .op, .qu, .gl, .sp, .zw => true,
                    else => false,
                });
                s.solid = it;
            }
            s.a2 = s.a;
            s.a = it;
        }
    };

    fn itemAt(self: *const Lines, start: usize) ?Item {
        if (start >= self.text.len) return null;
        const p: ucd.LineProps = @bitCast(ucd.line_palette[ucd.line.get(self.text[start])]);
        var it: Item = .{ .class = @fromBackingInt(@intCast(p.class)), .wide = p.wide, .extra = p.extra, .dotted = self.text[start] == 0x25CC };
        var i = start + 1;
        it.zwj_last = it.class == .zwj;
        switch (it.class) {
            .bk, .cr, .lf, .nl, .sp, .zw => {},
            else => while (i < self.text.len) : (i += 1) { // LB9
                const q: ucd.LineProps = @bitCast(ucd.line_palette[ucd.line.get(self.text[i])]);
                if (q.class != @backingInt(Lb.cm) and q.class != @backingInt(Lb.zwj)) break;
                it.zwj_last = q.class == @backingInt(Lb.zwj);
            },
        }
        // LB10: a mark with nothing to sit on is a Latin letter.
        if (it.class == .cm or it.class == .zwj) it = .{ .class = .al, .zwj_last = it.zwj_last };
        it.end = i;
        return it;
    }

    /// The next opportunity; the last one is the end of the text (LB3).
    pub fn next(self: *Lines) ?LineBreak {
        if (self.pos >= self.text.len) return null;
        while (self.itemAt(self.pos)) |it| {
            self.state.push(it);
            self.pos = it.end;
            const b = self.itemAt(self.pos) orelse {
                return .{ .pos = self.pos, .mandatory = true };
            };
            switch (self.decide(b)) {
                .no => {},
                .may => return .{ .pos = self.pos, .mandatory = false },
                .must => return .{ .pos = self.pos, .mandatory = true },
            }
        }
        unreachable; // the loop returns at the last item
    }

    fn decide(self: *const Lines, b: Item) enum { no, may, must } {
        const s = &self.state;
        const a = s.a.?;
        switch (a.class) {
            .bk, .lf, .nl => return .must, // LB4, LB5
            .cr => return if (b.class == .lf) .no else .must,
            else => {},
        }
        switch (b.class) {
            .bk, .cr, .lf, .nl => return .no, // LB6
            .sp, .zw => return .no, // LB7
            else => {},
        }
        return if (self.joined(s, a, b)) .no else .may;
    }

    /// LB8-LB31: true for "×", false for "÷". The rules in order, first match wins.
    fn joined(self: *const Lines, s: *const State, a: Item, b: Item) bool {
        const solid: Lb = if (s.solid) |x| x.class else .sp;
        const x = a.class;
        const y = b.class;
        if (solid == .zw) return false; // LB8
        if (a.zwj_last) return true; // LB8a
        if (x == .wj or y == .wj) return true; // LB11
        if (x == .gl) return true; // LB12
        if (y == .gl and x != .sp and x != .hy and x != .hh) return true; // LB12a
        if (y == .cl or y == .cp or y == .ex or y == .sy) return true; // LB13
        if (solid == .op) return true; // LB14
        if (s.opening_quote) return true; // LB15a
        if (b.quote(pf)) { // LB15b
            const c = self.itemAt(b.end) orelse return true;
            switch (c.class) {
                .sp, .gl, .wj, .cl, .qu, .cp, .ex, .is, .sy, .bk, .cr, .lf, .nl, .zw => return true,
                else => {},
            }
        }
        if (x == .sp and y == .is) { // LB15c
            if (self.itemAt(b.end)) |c| if (c.class == .nu) return false;
        }
        if (y == .is) return true; // LB15d
        if ((solid == .cl or solid == .cp) and y == .ns) return true; // LB16
        if (solid == .b2 and y == .b2) return true; // LB17
        if (x == .sp) return false; // LB18
        if (y == .qu and b.extra != pi) return true; // LB19
        if (x == .qu and a.extra != pf) return true;
        if (y == .qu) { // LB19a
            if (!a.wide) return true;
            const c = self.itemAt(b.end) orelse return true;
            if (!c.wide) return true;
        }
        if (x == .qu) {
            if (!b.wide) return true;
            if (s.a2 == null or Item.notWide(s.a2)) return true;
        }
        if (x == .cb or y == .cb) return false; // LB20
        if ((x == .hy or x == .hh) and (y == .al or y == .hl)) { // LB20a
            const before = if (s.a2) |p| p.class else return true;
            switch (before) {
                .bk, .cr, .lf, .nl, .sp, .zw, .cb, .gl => return true,
                else => {},
            }
        }
        if (y == .ba or y == .hh or y == .hy or y == .ns or x == .bb) return true; // LB21
        if ((x == .hy or x == .hh) and y != .hl) { // LB21a
            if (s.a2) |p| if (p.class == .hl) return true;
        }
        if (x == .sy and y == .hl) return true; // LB21b
        if (y == .in) return true; // LB22
        const xa = x == .al or x == .hl;
        const ya = y == .al or y == .hl;
        if (xa and y == .nu) return true; // LB23
        if (x == .nu and ya) return true;
        const xi = x == .id or x == .eb or x == .em;
        const yi = y == .id or y == .eb or y == .em;
        if (x == .pr and yi) return true; // LB23a
        if (xi and y == .po) return true;
        const xp = x == .pr or x == .po;
        const yp = y == .pr or y == .po;
        if ((xp and ya) or (xa and yp)) return true; // LB24
        if (yp and s.number != .no) return true; // LB25
        if (xp and y == .nu) return true;
        if (xp and y == .op) {
            if (self.itemAt(b.end)) |c| {
                if (c.class == .nu) return true;
                if (c.class == .is) if (self.itemAt(c.end)) |d| if (d.class == .nu) return true;
            }
        }
        if (y == .nu and (x == .hy or x == .is or s.number == .digits)) return true;
        switch (x) { // LB26
            .jl => if (y == .jl or y == .jv or y == .h2 or y == .h3) return true,
            .jv, .h2 => if (y == .jv or y == .jt) return true,
            .jt, .h3 => if (y == .jt) return true,
            else => {},
        }
        if (hangul(x) and y == .po) return true; // LB27
        if (x == .pr and hangul(y)) return true;
        if (xa and ya) return true; // LB28
        if (x == .ap and b.aksara()) return true; // LB28a
        if (a.aksara() and (y == .vf or y == .vi)) return true;
        if (x == .vi and (y == .ak or b.dotted)) {
            if (s.a2) |p| if (p.aksara()) return true;
        }
        if (a.aksara() and b.aksara()) {
            if (self.itemAt(b.end)) |c| if (c.class == .vf) return true;
        }
        if (x == .is and ya) return true; // LB29
        if ((xa or x == .nu) and y == .op and !b.wide) return true; // LB30
        if (x == .cp and !a.wide and (ya or y == .nu)) return true;
        if (x == .ri and y == .ri and s.ri_odd) return true; // LB30a
        if (y == .em and (x == .eb or (x != .qu and a.extra == 1))) return true; // LB30b
        return false; // LB31
    }

    fn hangul(c: Lb) bool {
        return c == .jl or c == .jv or c == .jt or c == .h2 or c == .h3;
    }
};
