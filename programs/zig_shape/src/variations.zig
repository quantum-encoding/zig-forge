//! Variable fonts, as far as shaping goes: normalised coordinates, and what they change in
//! layout tables and advances.
//!
//! Coordinates are 16.16 fixed point from -1 to 1, one per axis; a short or empty slice means the axes left out are
//! at their default. Advances vary through HVAR and VVAR only: a font that has neither keeps
//! its default advances (HarfBuzz would interpolate the outline's phantom points from gvar).
const std = @import("std");
const data = @import("data.zig");
const Data = data.Data;
const Tag = data.Tag;
const tag = data.tag;

/// Region axes evaluated for one delta; real fonts stay in the hundreds.
const max_region_work = 1 << 16;

/// Region axes that count as one unit of a work budget.
pub const work_per_unit = 16;

fn at(coords: []const i32, axis: usize) i32 {
    return if (axis < coords.len) coords[axis] else 0;
}

/// Is any axis away from its default?
pub fn active(coords: []const i32) bool {
    for (coords) |c| if (c != 0) return true;
    return false;
}

/// The Feature table FeatureVariations puts in place of feature `index`, if one does.
/// `store` is GDEF's ItemVariationStore, which conditions may read.
pub fn substituteFeature(t: Data, index: u16, store: Data, coords: []const i32) ?Data {
    if (t.u16At(0) != 1) return null;
    // Conditions nest and can share parts, so their number says nothing about the work.
    var budget: u32 = 4096;
    for (0..t.clamp(8, t.u32At(4), 8)) |i| {
        const conditions = t.at32(8 + i * 8);
        if (!allHold(conditions, store, coords, &budget)) continue;
        // The first record whose conditions hold decides, even when it leaves this feature be.
        const s = t.at32(8 + i * 8 + 4);
        if (s.u16At(0) != 1) return null;
        for (0..s.clamp(6, s.u16At(4), 6)) |k| {
            if (s.u16At(6 + k * 6) == index) return s.at32(6 + k * 6 + 2);
        }
        return null;
    }
    return null;
}

fn allHold(set: Data, store: Data, coords: []const i32, budget: *u32) bool {
    for (0..set.clamp(2, set.u16At(0), 4)) |i| {
        if (!holds(set.at32(2 + i * 4), store, coords, 16, budget)) return false;
    }
    return true;
}

fn holds(c: Data, store: Data, coords: []const i32, depth: u8, budget: *u32) bool {
    if (depth == 0 or budget.* == 0) return false;
    budget.* -= 1;
    switch (c.u16At(0)) {
        // An axis in a range.
        1 => {
            const v = at(coords, c.u16At(2));
            return v >= @as(i32, c.i16At(4)) << 2 and v <= @as(i32, c.i16At(6)) << 2;
        },
        // A variable value above zero.
        2 => {
            var work: usize = 0;
            const d = delta(store, c.u16At(4), c.u16At(6), coords, &work);
            budget.* -|= @intCast(work / work_per_unit);
            return @as(f32, @floatFromInt(c.i16At(2))) + @floor(d + 0.5) > 0;
        },
        // All of a list, any of a list.
        3, 4 => |format| {
            const any = format == 4;
            for (0..c.clamp(3, c.u8At(2), 3)) |i| {
                if (holds(at24(c, 3 + i * 3), store, coords, depth - 1, budget) == any) return any;
            }
            return !any;
        },
        // Not.
        5 => return !holds(at24(c, 2), store, coords, depth - 1, budget),
        else => return false,
    }
}

fn at24(d: Data, field: usize) Data {
    const o = d.u24At(field);
    return if (o == 0) .empty else d.from(o);
}

/// A delta from an ItemVariationStore, in font units. `work` grows by the region axes read, for
/// the caller to hold against a budget.
pub fn delta(store: Data, outer: u16, inner: u16, coords: []const i32, work: *usize) f32 {
    if (store.u16At(0) != 1 or outer >= store.u16At(6)) return 0;
    const sub = store.at32(8 + @as(usize, outer) * 4);
    if (inner >= sub.u16At(0)) return 0;
    const word = sub.u16At(2);
    const long = word & 0x8000 != 0;
    const words: usize = word & 0x7FFF;
    const n = sub.clamp(6, sub.u16At(4), 2);
    if (words > n) return 0;
    // Regions times axes is work a damaged table can make up out of nothing.
    if (n * @as(usize, store.at32(2).u16At(0)) > max_region_work) return 0;
    const big: usize = if (long) 4 else 2;
    const small: usize = big / 2;
    const row = 6 + n * 2 + @as(usize, inner) * (words * big + (n - words) * small);
    const regions = store.at32(2);
    var sum: f32 = 0;
    for (0..n) |i| {
        const s = regionScalar(regions, sub.u16At(6 + i * 2), coords, work);
        if (s == 0) continue;
        const off = if (i < words) row + i * big else row + words * big + (i - words) * small;
        const v: i32 = if (i < words)
            (if (long) @as(i32, @bitCast(sub.u32At(off))) else sub.i16At(off))
        else
            (if (long) sub.i16At(off) else @as(i8, @bitCast(sub.u8At(off))));
        sum += s * @as(f32, @floatFromInt(v));
    }
    return sum;
}

fn regionScalar(regions: Data, region: u16, coords: []const i32, work: *usize) f32 {
    work.* += 1;
    const axes = regions.u16At(0);
    if (region >= regions.u16At(2)) return 0;
    const base = 4 + @as(usize, region) * axes * 6;
    // Trailing axes have no coordinate, so a region that needs one there is worth nothing;
    // the loop still has to look, but never past the table.
    var v: f32 = 1;
    for (0..regions.clamp(base, axes, 6)) |i| {
        work.* += 1;
        const r = base + i * 6;
        v *= tent(@as(i32, regions.i16At(r)) << 2, @as(i32, regions.i16At(r + 2)) << 2, @as(i32, regions.i16At(r + 4)) << 2, at(coords, i));
        if (v == 0) return 0;
    }
    return v;
}

fn tent(start: i32, peak: i32, end: i32, c: i32) f32 {
    if (peak == 0 or c == peak) return 1;
    if (c == 0) return 0;
    if (start > peak or peak > end) return 1;
    if (start < 0 and end > 0) return 1;
    if (c <= start or end <= c) return 0;
    const f = struct {
        fn f(x: i32) f32 {
            return @floatFromInt(x);
        }
    }.f;
    return if (c < peak) f(c - start) / f(peak - start) else f(end - c) / f(end - peak);
}

/// Change of an advance through HVAR or VVAR, in font units.
pub fn advanceDelta(t: Data, gid: u32, coords: []const i32, work: *usize) f32 {
    if (t.u16At(0) != 1 or !active(coords)) return 0;
    var outer: u16 = 0;
    var inner: u16 = @intCast(@min(gid, 0xFFFF));
    const map = t.at32(8);
    if (!map.isEmpty()) {
        const long = map.u8At(0) == 1;
        const head: usize = if (long) 6 else 4;
        const count: u32 = if (long) map.u32At(2) else map.u16At(2);
        if (count > 0) {
            const width: usize = ((map.u8At(1) >> 4) & 3) + 1;
            const bits: u5 = @intCast((map.u8At(1) & 0xF) + 1);
            var v: u32 = 0;
            const off = head + @as(usize, @min(gid, count - 1)) * width;
            for (0..width) |i| v = v << 8 | map.u8At(off + i);
            outer = @truncate(v >> bits);
            inner = @truncate(v & ((@as(u32, 1) << bits) - 1));
        }
    }
    return delta(t.at32(4), outer, inner, coords, work);
}

pub const Setting = struct { tag: Tag, value: f32 };

/// User-space axis settings to normalised coordinates, through fvar and avar (version 1).
/// Returns the used part of `out`.
pub fn normalize(fvar: Data, avar: Data, settings: []const Setting, out: []i32) []i32 {
    if (fvar.u16At(0) != 1) return out[0..0];
    const axes = fvar.from(fvar.u16At(4));
    const size: usize = fvar.u16At(10);
    if (size < 20) return out[0..0];
    const n = @min(out.len, axes.clamp(0, fvar.u16At(8), size));
    var segment: usize = 8;
    for (out[0..n], 0..) |*o, i| {
        const a = i * size;
        const lo = fixed(axes, a + 4);
        const def = fixed(axes, a + 8);
        const hi = fixed(axes, a + 12);
        var v = def;
        for (settings) |s| if (s.tag == axes.u32At(a)) {
            v = s.value;
        };
        v = std.math.clamp(v, @min(lo, def), @max(hi, def));
        var x: f32 = if (v == def) 0 else if (v < def) (v - def) / (def - lo) else (v - def) / (hi - def);
        if (avar.u16At(0) == 1) {
            const pairs: usize = avar.u16At(segment);
            if (i < avar.u16At(6)) x = segmentMap(avar.from(segment), x);
            segment += 2 + pairs * 4;
        }
        o.* = @intFromFloat(@round(std.math.clamp(x, -1, 1) * 65536));
    }
    return out[0..n];
}

fn fixed(d: Data, off: usize) f32 {
    return @as(f32, @floatFromInt(@as(i32, @bitCast(d.u32At(off))))) / 65536;
}

fn segmentMap(t: Data, x: f32) f32 {
    const n = t.clamp(2, t.u16At(0), 4);
    const f = struct {
        fn f(d: Data, off: usize) f32 {
            return @as(f32, @floatFromInt(d.i16At(off))) / 16384;
        }
    }.f;
    if (n < 2) return x;
    if (x <= f(t, 2)) return x - f(t, 2) + f(t, 4);
    for (1..n) |i| {
        const from = f(t, 2 + i * 4);
        if (x > from) continue;
        const from0 = f(t, 2 + (i - 1) * 4);
        const to0 = f(t, 4 + (i - 1) * 4);
        const to = f(t, 4 + i * 4);
        if (from == from0) return to0;
        return to0 + (to - to0) * (x - from0) / (from - from0);
    }
    return x - f(t, 2 + (n - 1) * 4) + f(t, 4 + (n - 1) * 4);
}
