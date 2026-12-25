//! Arabic and the scripts that join like it: isolated, initial, medial and final forms, the
//! `stch` marks that stretch over a word, and forms from presentation-form glyphs for fonts
//! that have those but no rules.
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
const face_mod = @import("face.zig");
const Font = face_mod.Font;
const Face = face_mod.Face;
const layout = @import("layout.zig");
const apply = @import("apply.zig");
const ucd = @import("ucd/shaping.zig");
const forms_ucd = @import("ucd/arabic_forms.zig");

pub const shaper: shapers.Shaper = .{
    .collect = collect,
    .create = create,
    .postprocess = stretch,
    .setup_masks = setupMasks,
    .reorder_marks = reorderMarks,
};

/// Values of `aux`: the form a letter takes, then what `stch` left.
const Action = enum(u8) { isol, fina, fin2, fin3, medi, med2, init, none, stretch_fixed, stretch_repeating };

const features = [7]Tag{ tag("isol"), tag("fina"), tag("fin2"), tag("fin3"), tag("medi"), tag("med2"), tag("init") };

fn isSyriac(t: Tag) bool {
    return t & 0xFF == '2' or t & 0xFF == '3';
}

pub const Data = struct {
    /// Mask of each form; `none` has none.
    masks: [8]u32,
    has_stch: bool,
    fallback: ?Fallback = null,

    pub fn deinit(d: *Data, gpa: std.mem.Allocator) void {
        if (d.fallback) |*f| gpa.free(f.bytes);
    }
};

fn collect(b: *Builder) Builder.Error!void {
    const zwj: Builder.Flags = .{ .manual_zwj = true };
    try b.enable(tag("stch"), .{});
    try b.pause(recordStretch);
    try b.enable(tag("ccmp"), zwj);
    try b.enable(tag("locl"), zwj);
    try b.pause(null);
    for (features) |t| {
        const fallback = b.props.script == .arab and !isSyriac(t);
        try b.add(t, .{ .manual_zwj = true, .has_fallback = fallback }, 1);
        try b.pause(null);
    }
    try b.pause(null);
    // Here a ZWJ too means "do not ligate", so the ligating features see it.
    try b.enable(tag("rlig"), .{ .manual_zwj = true, .has_fallback = true });
    if (b.props.script == .arab) try b.pause(fallbackShape);
    try b.enable(tag("calt"), zwj);
    if (!b.hasFeature(tag("rclt"))) try b.pause(null);
    try b.enable(tag("liga"), zwj);
    try b.enable(tag("clig"), zwj);
    try b.enable(tag("mset"), zwj);
}

fn create(p: *const Plan) Plan.Error!shapers.Data {
    return .{ .arabic = try createData(p) };
}

pub fn createData(p: *const Plan) Plan.Error!Data {
    var d: Data = .{ .masks = @splat(0), .has_stch = p.oneMask(tag("stch")) != 0 };
    var fallback = p.props.script == .arab;
    for (features, 0..) |t, i| {
        d.masks[i] = p.oneMask(t);
        if (!isSyriac(t)) fallback = fallback and (if (p.feature(t)) |f| f.needs_fallback else false);
    }
    if (fallback) d.fallback = try Fallback.init(p);
    return d;
}

pub fn dataOf(p: *const Plan) *const Data {
    return switch (p.shaper_data) {
        .arabic => |*a| a,
        .universal => |*u| &u.arabic.?,
        else => unreachable, // only the Arabic and Universal shapers call in here
    };
}

/// Scripts of the Universal shaper whose letters join.
pub fn joins(script: unicode.Script) bool {
    return switch (script) {
        .adlm, .arab, .chrs, .rohg, .mand, .mani, .mong, .nkoo, .ougr, .phag, .phlp, .sogd, .syrc => true,
        else => false,
    };
}

const Step = struct { prev: Action, cur: Action, next: u8 };

/// By state and joining type (U L R D ALAPH DALATH_RISH): the form the letter before turns out
/// to have, this letter's form so far, and the next state.
const machine = table: {
    const n: Action = .none;
    break :table [7][6]Step{
        // 0: before was non-joining
        .{ s(n, n, 0), s(n, .isol, 2), s(n, .isol, 1), s(n, .isol, 2), s(n, .isol, 1), s(n, .isol, 6) },
        // 1: before was R, or isolated ALAPH
        .{ s(n, n, 0), s(n, .isol, 2), s(n, .isol, 1), s(n, .isol, 2), s(n, .fin2, 5), s(n, .isol, 6) },
        // 2: before was D or L, isolated so far
        .{ s(n, n, 0), s(n, .isol, 2), s(.init, .fina, 1), s(.init, .fina, 3), s(.init, .fina, 4), s(.init, .fina, 6) },
        // 3: before was D, final so far
        .{ s(n, n, 0), s(n, .isol, 2), s(.medi, .fina, 1), s(.medi, .fina, 3), s(.medi, .fina, 4), s(.medi, .fina, 6) },
        // 4: before was a final ALAPH
        .{ s(n, n, 0), s(n, .isol, 2), s(.med2, .isol, 1), s(.med2, .isol, 2), s(.med2, .fin2, 5), s(.med2, .isol, 6) },
        // 5: before was ALAPH in form fin2 or fin3
        .{ s(n, n, 0), s(n, .isol, 2), s(.isol, .isol, 1), s(.isol, .isol, 2), s(.isol, .fin2, 5), s(.isol, .isol, 6) },
        // 6: before was DALATH or RISH
        .{ s(n, n, 0), s(n, .isol, 2), s(n, .isol, 1), s(n, .isol, 2), s(n, .fin3, 5), s(n, .isol, 6) },
    };
};

fn s(prev: Action, cur: Action, next: u8) Step {
    return .{ .prev = prev, .cur = cur, .next = next };
}

/// Column of `machine`, or null for a transparent character.
fn column(cp: u32) ?usize {
    return switch (ucd.joining_type.get(cp)) {
        .u => 0,
        .l => 1,
        .r => 2,
        .d, .c => 3,
        .alaph => 4,
        .dalath_rish => 5,
        .t => null,
    };
}

fn join(b: *Buffer) void {
    var state: u8 = 0;
    for (b.pre_context[0..b.pre_context_len]) |u| {
        state = machine[state][column(u) orelse continue].next;
        break;
    }
    var prev: ?usize = null;
    for (0..b.len) |i| {
        const col = column(b.info[i].glyph) orelse {
            b.info[i].aux = @backingInt(Action.none);
            continue;
        };
        const e = machine[state][col];
        if (e.prev != .none and prev != null) {
            b.info[prev.?].aux = @backingInt(e.prev);
            b.safeToInsertTatweel(prev.?, i + 1);
        } else if (prev) |q| {
            if (col >= 2 or (state >= 2 and state <= 5)) b.unsafeToConcat(q, i + 1);
        } else if (col >= 2) b.unsafeToConcatFromOut(0, i + 1);
        b.info[i].aux = @backingInt(e.cur);
        prev = i;
        state = e.next;
    }
    for (b.post_context[0..b.post_context_len]) |u| {
        const e = machine[state][column(u) orelse continue];
        const q = prev orelse break;
        if (e.prev != .none) {
            b.info[q].aux = @backingInt(e.prev);
            b.safeToInsertTatweel(q, b.len);
        } else if (state >= 2 and state <= 5) b.unsafeToConcat(q, b.len);
        break;
    }
}

fn setupMasks(p: *const Plan, _: *const Font, b: *Buffer) void {
    setMasks(p, dataOf(p), b);
}

pub fn setMasks(p: *const Plan, d: *const Data, b: *Buffer) void {
    join(b);
    if (p.props.script == .mong) {
        // A variation selector takes the form of its letter.
        for (1..@max(b.len, 1)) |i| switch (b.info[i].glyph) {
            0x180B...0x180D, 0x180F => b.info[i].aux = b.info[i - 1].aux,
            else => {},
        };
    }
    for (b.text()) |*i| i.mask |= d.masks[i.aux & 7];
}

// ---- mark order (UTR #53) ----

fn isModifierMark(u: u32) bool {
    return switch (u) {
        0x0654, 0x0655, 0x0658, 0x06DC, 0x06E3, 0x06E7, 0x06E8, 0x08CA, 0x08CB, 0x08CD, 0x08CE, 0x08CF, 0x08D3, 0x08F3 => true,
        else => false,
    };
}

/// Modifier combining marks of class 220, then 230, go first.
fn reorderMarks(b: *Buffer, start_: usize, end: usize) void {
    var start = start_;
    var i = start;
    for ([_]u8{ 220, 230 }) |cc| {
        while (i < end and b.info[i].cc() < cc) i += 1;
        if (i == end) break;
        if (b.info[i].cc() > cc) continue;
        var j = i;
        while (j < end and b.info[j].cc() == cc and isModifierMark(b.info[j].glyph)) j += 1;
        if (i == j) continue;
        b.mergeClusters(start, j);
        const n = j - i;
        std.mem.rotate(GlyphInfo, b.info[start..j], i - start);
        // Give them classes below all the others, so that the run is still sorted; fallback
        // placement reads these as below and above again.
        for (b.info[start .. start + n]) |*g| g.setCc(if (cc == 220) 25 else 26);
        start += n;
        i = j;
    }
}

// ---- stch ----

fn recordStretch(p: *const Plan, _: *const Font, b: *Buffer) void {
    const d = dataOf(p);
    if (!d.has_stch) return;
    for (b.text()) |*i| if (i.multiplied()) {
        i.aux = @backingInt(if (i.ligComp() % 2 == 1) Action.stretch_repeating else Action.stretch_fixed);
        b.scratch.has_stch = true;
    };
}

fn isStretch(i: GlyphInfo) bool {
    return i.aux == @backingInt(Action.stretch_fixed) or i.aux == @backingInt(Action.stretch_repeating);
}

/// Part of the word a mark stretches over?
fn inWord(i: GlyphInfo) bool {
    return i.isIgnorable() or switch (i.gc()) {
        .cn, .co, .lm, .lo, .mc, .me, .mn, .nd, .nl, .no, .sc, .sk, .sm, .so => true,
        else => false,
    };
}

const max_stretch_glyphs = 256;

/// A stretching mark became alternating fixed and repeating tiles: repeat the latter until the
/// tiles span the word before them.
fn stretch(_: *const Plan, font: *const Font, b: *Buffer) void {
    if (!b.scratch.has_stch or !b.ok) return;
    const rtl = b.direction == .rtl;
    if (!rtl) b.reverse();
    defer if (!rtl) b.reverse();
    const sign: i64 = if (font.x_scale < 0) -1 else 1;
    // First count the glyphs to add, then copy everything to its place from the end.
    var extra: usize = 0;
    for ([_]bool{ true, false }) |measure| {
        const count = b.len;
        const info = b.info;
        const pos = b.pos;
        const new_len = count + extra;
        var j = new_len;
        var i = count;
        while (i > 0) {
            if (!isStretch(info[i - 1])) {
                i -= 1;
                if (!measure) {
                    j -= 1;
                    info[j] = info[i];
                    pos[j] = pos[i];
                }
                continue;
            }
            var total: i32 = 0;
            var fixed: i32 = 0;
            var repeating: i32 = 0;
            var n_fixed: usize = 0;
            var n_repeating: usize = 0;
            const end = i;
            while (i > 0 and isStretch(info[i - 1])) {
                i -= 1;
                const w = font.hAdvance(info[i].glyph);
                if (info[i].aux == @backingInt(Action.stretch_fixed)) {
                    fixed +|= w;
                    n_fixed += 1;
                } else {
                    repeating +|= w;
                    n_repeating += 1;
                }
            }
            const start = i;
            var context = i;
            while (context > 0 and !isStretch(info[context - 1]) and inWord(info[context - 1])) {
                context -= 1;
                total +|= pos[context].x_advance;
            }
            const want = (@as(i64, total) - fixed) * sign;
            const step = @as(i64, repeating) * sign;
            var remaining: i32 = total -| fixed;
            var copies: i64 = if (want > step and step > 0) @divTrunc(want, step) - 1 else 0;
            var overlap: i32 = 0;
            const shortfall = want - step * (copies + 1);
            if (shortfall <= 0) remaining = face_mod.saturate(-shortfall * sign);
            if (shortfall > 0 and n_repeating > 0) {
                // One more repeat, squeezed to fit.
                copies += 1;
                const excess = (copies + 1) * step - want;
                if (excess > 0) {
                    overlap = face_mod.saturate(@divTrunc(excess, copies * @as(i64, @intCast(n_repeating))));
                    remaining = 0;
                }
            }
            const base = n_fixed + n_repeating;
            const most: i64 = if (n_repeating > 0 and base < max_stretch_glyphs) @intCast((max_stretch_glyphs - base) / n_repeating) else 0;
            const n: usize = @intCast(@min(copies, most));
            if (measure) {
                extra += n * n_repeating;
                continue;
            }
            b.unsafeToBreak(context, end);
            var x = @divTrunc(remaining, 2);
            if (!rtl) x = 0 -| x;
            var k = end;
            while (k > start) {
                k -= 1;
                const w = font.hAdvance(info[k].glyph);
                const glyph = info[k];
                var at = pos[k];
                at.x_advance = 0;
                const repeat = if (glyph.aux == @backingInt(Action.stretch_repeating)) n + 1 else 1;
                for (0..repeat) |r| {
                    if (rtl) {
                        x -|= w;
                        if (r > 0) x +|= overlap;
                    }
                    at.x_offset = x;
                    j -= 1;
                    info[j] = glyph;
                    pos[j] = at;
                    if (!rtl) {
                        x +|= w;
                        if (r > 0) x -|= overlap;
                    }
                }
            }
        }
        if (measure) {
            if (!b.ensure(count + extra)) return;
        } else b.len = new_len;
    }
}

// ---- fonts with presentation forms and no GSUB ----

/// GSUB lookups made from the font's own presentation-form glyphs.
const Entry = struct { lookup: layout.Lookup, digest: layout.Digest, mask: u32 };

pub const Fallback = struct {
    bytes: []u8,
    lookups: [7]Entry,
    count: usize,

    fn init(p: *const Plan) error{OutOfMemory}!?Fallback {
        const gpa = p.gpa;
        const f = p.face;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var ends: [7]usize = undefined;
        var masks: [7]u32 = undefined;
        var n: usize = 0;
        for ([_]Tag{ tag("init"), tag("medi"), tag("fina"), tag("isol") }, 1..) |t, form| {
            const mask = p.oneMask(t);
            if (mask == 0 or !try singles(gpa, &out, f, form)) continue;
            ends[n] = out.items.len;
            masks[n] = mask;
            n += 1;
        }
        const rlig = p.oneMask(tag("rlig"));
        if (rlig != 0) {
            inline for (.{ &forms_ucd.ligatures3, &forms_ucd.ligatures2, &forms_ucd.mark_ligatures }, 0..) |table, i| {
                if (try ligatures(gpa, &out, f, table, i < 2)) {
                    ends[n] = out.items.len;
                    masks[n] = rlig;
                    n += 1;
                }
            }
        }
        if (n == 0) return null;
        var r: Fallback = .{ .bytes = try out.toOwnedSlice(gpa), .lookups = undefined, .count = n };
        var start: usize = 0;
        for (r.lookups[0..n], ends[0..n], masks[0..n]) |*l, end, mask| {
            const lookup: layout.Lookup = .{ .d = .{ .b = r.bytes[start..end] }, .gpos = false };
            var budget: usize = 1 << 16;
            l.* = .{ .lookup = lookup, .digest = lookup.digest(&budget), .mask = mask };
            start = end;
        }
        return r;
    }

    fn put(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: usize) !void {
        try out.appendSlice(gpa, &.{ @truncate(v >> 8), @truncate(v) });
    }

    /// Lookup header for one subtable that follows it directly.
    fn header(gpa: std.mem.Allocator, out: *std.ArrayList(u8), kind: u16, ignore_marks: bool) !void {
        try put(gpa, out, kind);
        try put(gpa, out, if (ignore_marks) layout.LookupFlag.ignore_marks else 0);
        try put(gpa, out, 1);
        try put(gpa, out, 8);
    }

    fn singles(gpa: std.mem.Allocator, out: *std.ArrayList(u8), f: *const Face, form: usize) !bool {
        var pairs: [forms_ucd.forms.len][2]u16 = undefined;
        var n: usize = 0;
        for (forms_ucd.forms) |r| {
            if (r[form] == 0) continue;
            const from = f.cmap.glyph(r[0]) orelse continue;
            const to = f.cmap.glyph(r[form]) orelse continue;
            if (from == to or from > 0xFFFF or to > 0xFFFF) continue;
            pairs[n] = .{ @intCast(from), @intCast(to) };
            n += 1;
        }
        if (n == 0) return false;
        std.sort.block([2]u16, pairs[0..n], {}, struct {
            fn less(_: void, a: [2]u16, b: [2]u16) bool {
                return a[0] < b[0];
            }
        }.less);
        try header(gpa, out, 1, true);
        try put(gpa, out, 2);
        try put(gpa, out, 6 + n * 2);
        try put(gpa, out, n);
        for (pairs[0..n]) |x| try put(gpa, out, x[1]);
        try put(gpa, out, 1);
        try put(gpa, out, n);
        for (pairs[0..n]) |x| try put(gpa, out, x[0]);
        return true;
    }

    fn ligatures(gpa: std.mem.Allocator, out: *std.ArrayList(u8), f: *const Face, table: anytype, ignore_marks: bool) !bool {
        const width = @typeInfo(@TypeOf(table.*)).array.child;
        const parts = @typeInfo(width).array.len - 1;
        const Lig = struct { g: [parts + 1]u16, order: u16 };
        var ligs: [table.len]Lig = undefined;
        var n: usize = 0;
        next: for (table, 0..) |r, order| {
            var l: Lig = .{ .g = undefined, .order = @intCast(order) };
            for (&l.g, r) |*g, u| g.* = std.math.cast(u16, f.cmap.glyph(u) orelse continue :next) orelse continue :next;
            ligs[n] = l;
            n += 1;
        }
        if (n == 0) return false;
        std.sort.block(Lig, ligs[0..n], {}, struct {
            fn less(_: void, a: Lig, b: Lig) bool {
                return if (a.g[0] != b.g[0]) a.g[0] < b.g[0] else a.order < b.order;
            }
        }.less);
        var sets: usize = 0;
        for (ligs[0..n], 0..) |l, i| {
            if (i == 0 or ligs[i - 1].g[0] != l.g[0]) sets += 1;
        }
        try header(gpa, out, 4, ignore_marks);
        const start = out.items.len;
        try put(gpa, out, 1);
        try put(gpa, out, 0); // coverage, patched below
        try put(gpa, out, sets);
        try out.appendNTimes(gpa, 0, sets * 2);
        const lig_size = 4 + (parts - 1) * 2;
        var i: usize = 0;
        for (0..sets) |k| {
            var e = i;
            while (e < n and ligs[e].g[0] == ligs[i].g[0]) e += 1;
            patch(out, start + 6 + k * 2, out.items.len - start);
            try put(gpa, out, e - i);
            for (0..e - i) |x| try put(gpa, out, 2 + (e - i) * 2 + x * lig_size);
            for (ligs[i..e]) |l| {
                try put(gpa, out, l.g[parts]);
                try put(gpa, out, parts);
                for (l.g[1..parts]) |g| try put(gpa, out, g);
            }
            i = e;
        }
        patch(out, start + 2, out.items.len - start);
        try put(gpa, out, 1);
        try put(gpa, out, sets);
        for (ligs[0..n], 0..) |l, x| {
            if (x == 0 or ligs[x - 1].g[0] != l.g[0]) try put(gpa, out, l.g[0]);
        }
        return true;
    }

    fn patch(out: *std.ArrayList(u8), at: usize, v: usize) void {
        std.mem.writeInt(u16, out.items[at..][0..2], @intCast(v), .big);
    }
};

fn fallbackShape(p: *const Plan, font: *const Font, b: *Buffer) void {
    const f = dataOf(p).fallback orelse return;
    var c: apply.Context = .init(font, b, &p.gsub, &p.gdef);
    for (f.lookups[0..f.count]) |l| {
        if (!b.ok) return;
        c.applyLookup(l.lookup, l.digest, &.{}, .{ .mask = l.mask, .auto_zwnj = true, .auto_zwj = true, .per_syllable = false, .random = false });
    }
}
