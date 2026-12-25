//! Hangul: compose jamo into syllables the font has, or take syllables apart and ask for its
//! jamo features; put tone marks before the syllable they belong to.
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const plan_mod = @import("plan.zig");
const Plan = plan_mod.Plan;
const Builder = plan_mod.Builder;
const shapers = @import("shapers.zig");
const Font = @import("face.zig").Font;
const tag = @import("data.zig").tag;

pub const shaper: shapers.Shaper = .{
    .collect = collect,
    .override = override,
    .create = create,
    .preprocess = preprocess,
    .setup_masks = setupMasks,
    .normalization = .none,
    .zero_marks = .none,
};

/// Values of `aux`: which jamo feature a glyph takes.
const ljmo = 1;
const vjmo = 2;
const tjmo = 3;

pub const Data = struct { masks: [4]u32, calt: u32 };

fn collect(b: *Builder) Builder.Error!void {
    try b.add(tag("ljmo"), .{}, 1);
    try b.add(tag("vjmo"), .{}, 1);
    try b.add(tag("tjmo"), .{}, 1);
}

/// `calt` gets a mask of its own so that it can be kept off jamo: some CJK fonts put their
/// jamo lookups there too.
fn override(b: *Builder) Builder.Error!void {
    try b.add(tag("calt"), .{}, 1);
}

fn create(p: *const Plan) Plan.Error!shapers.Data {
    return .{ .hangul = .{
        .masks = .{ 0, p.oneMask(tag("ljmo")), p.oneMask(tag("vjmo")), p.oneMask(tag("tjmo")) },
        .calt = p.oneMask(tag("calt")),
    } };
}

const l_base = 0x1100;
const v_base = 0x1161;
const t_base = 0x11A7;
const s_base = 0xAC00;
const v_count = 21;
const t_count = 28;
const s_count = 19 * v_count * t_count;

fn isL(u: u32) bool {
    return (u >= 0x1100 and u <= 0x115F) or (u >= 0xA960 and u <= 0xA97C);
}
fn isV(u: u32) bool {
    return (u >= 0x1160 and u <= 0x11A7) or (u >= 0xD7B0 and u <= 0xD7C6);
}
fn isT(u: u32) bool {
    return (u >= 0x11A8 and u <= 0x11FF) or (u >= 0xD7CB and u <= 0xD7FB);
}
fn combinesT(u: u32) bool {
    return u > t_base and u < t_base + t_count;
}

fn zeroWidth(font: *const Font, u: u32) bool {
    const g = font.glyph(u) orelse return false;
    return font.hAdvance(g) == 0;
}

fn preprocess(_: *const Plan, font: *const Font, b: *Buffer) void {
    b.clearOutput();
    // The syllable just output is [start, end), when start < end.
    var start: usize = 0;
    var end: usize = 0;
    const count = b.len;
    while (b.idx < count and b.ok) {
        const u = b.cur().glyph;
        if (u == 0x302E or u == 0x302F) {
            if (start < end and end == b.out_len) {
                b.unsafeToBreakFromOut(start, b.idx);
                b.nextGlyph();
                if (!b.ok) break;
                // A tone mark with no width is drawn to overstrike and stays put.
                if (!zeroWidth(font, u)) {
                    b.mergeOutClusters(start, end + 1);
                    const o = b.out();
                    const tone = o[end];
                    @memmove(o[start + 1 .. end + 1], o[start..end]);
                    o[start] = tone;
                }
            } else if (!b.options.do_not_insert_dotted_circle and font.glyph(0x25CC) != null) {
                const before = !zeroWidth(font, u);
                b.replaceGlyphs(1, if (before) &.{ u, 0x25CC } else &.{ 0x25CC, u });
                if (!b.ok) break;
                b.setUnicodeProps(&b.out()[b.out_len - @as(usize, if (before) 1 else 2)]);
            } else b.nextGlyph();
            start = b.out_len;
            end = b.out_len;
            continue;
        }
        start = b.out_len;
        if (isL(u) and b.idx + 1 < count) {
            const v = b.info[b.idx + 1].glyph;
            if (isV(v)) {
                var t: u32 = if (b.idx + 2 < count) b.info[b.idx + 2].glyph else 0;
                if (!isT(t)) t = 0;
                b.unsafeToBreak(b.idx, b.idx + @as(usize, if (t != 0) 3 else 2));
                if (u < l_base + 19 and v >= v_base and v < v_base + v_count and (t == 0 or combinesT(t))) {
                    const s = s_base + ((u - l_base) * v_count + (v - v_base)) * t_count + (if (t != 0) t - t_base else 0);
                    if (font.glyph(s) != null) {
                        b.replaceGlyphs(if (t != 0) 3 else 2, &.{s});
                        end = start + 1;
                        continue;
                    }
                }
                b.cur().aux = ljmo;
                b.nextGlyph();
                b.cur().aux = vjmo;
                b.nextGlyph();
                end = start + 2;
                if (t != 0) {
                    b.cur().aux = tjmo;
                    b.nextGlyph();
                    end = start + 3;
                }
                if (!b.ok) break;
                b.mergeOutGraphemeClusters(start, end);
                continue;
            }
        } else if (u >= s_base and u < s_base + s_count) {
            const has = font.glyph(u) != null;
            const s = u - s_base;
            const t = s % t_count;
            const next = if (b.idx + 1 < count) b.info[b.idx + 1].glyph else 0;
            if (t == 0 and combinesT(next)) {
                const whole = u + (next - t_base);
                if (font.glyph(whole) != null) {
                    b.replaceGlyphs(2, &.{whole});
                    end = start + 1;
                    continue;
                }
                b.unsafeToBreak(b.idx, b.idx + 2);
            }
            const trailing = t == 0 and isT(next);
            if (!has or trailing) {
                const parts = [3]u32{ l_base + s / (v_count * t_count), v_base + s % (v_count * t_count) / t_count, t_base + t };
                if (font.glyph(parts[0]) != null and font.glyph(parts[1]) != null and (t == 0 or font.glyph(parts[2]) != null)) {
                    var n: usize = if (t != 0) 3 else 2;
                    b.replaceGlyphs(1, parts[0..n]);
                    // An old final after a syllable without one belongs to it.
                    if (has and t == 0) {
                        b.nextGlyph();
                        n += 1;
                    }
                    if (!b.ok) break;
                    end = start + n;
                    const o = b.out();
                    o[start].aux = ljmo;
                    o[start + 1].aux = vjmo;
                    if (n > 2) o[start + 2].aux = tjmo;
                    b.mergeOutGraphemeClusters(start, end);
                    continue;
                } else if (trailing) b.unsafeToBreak(b.idx, b.idx + 2);
            }
            if (has) end = start + 1;
        } else if (u == 0x25CC) end = start + 1;
        b.nextGlyph();
    }
    b.sync();
}

fn setupMasks(p: *const Plan, _: *const Font, b: *Buffer) void {
    const d = p.shaper_data.hangul;
    for (b.text()) |*i| {
        i.mask |= d.masks[i.aux & 3];
        if (isL(i.glyph) or isV(i.glyph) or isT(i.glyph)) i.mask &= ~d.calt;
    }
}
