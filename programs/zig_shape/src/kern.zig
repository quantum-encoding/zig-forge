//! The old `kern` table, for fonts without GPOS kerning: OpenType and Apple headers, subtable
//! formats 0 (pairs), 2 (classes) and 3 (compact classes). Format 1, Apple's state machine, is
//! recognised and skipped.
const std = @import("std");
const Data = @import("data.zig").Data;
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const Props = buf.Props;
const Font = @import("face.zig").Font;

const Sub = struct {
    d: Data,
    header: usize,
    format: u8,
    horizontal: bool,
    cross_stream: bool,
    variation: bool,

    fn value(s: Sub, left: u32, right: u32) i16 {
        const t = s.d.from(s.header);
        switch (s.format) {
            0 => {
                const key = @as(u64, left) << 16 | right;
                if (left > 0xFFFF or right > 0xFFFF) return 0;
                var lo: usize = 0;
                var hi = t.clamp(8, t.u16At(0), 6);
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    const k = t.u32At(8 + mid * 6);
                    if (k < key) lo = mid + 1 else if (k > key) hi = mid else return t.i16At(8 + mid * 6 + 4);
                }
                return 0;
            },
            2 => {
                // Class values are byte offsets; every offset counts from the subtable.
                const l: usize = class(s.d.from(t.u16At(2)), left);
                const r: usize = class(s.d.from(t.u16At(4)), right);
                const array: usize = t.u16At(6);
                if (l + r < array) return 0;
                return s.d.i16At(array + (l + r - array) / 2 * 2);
            },
            3 => {
                const glyphs: usize = t.u16At(0);
                const values: usize = t.u8At(2);
                const lefts: usize = t.u8At(3);
                const rights: usize = t.u8At(4);
                if (left >= glyphs or right >= glyphs) return 0;
                const classes = 6 + values * 2;
                const l: usize = t.u8At(classes + left);
                const r: usize = t.u8At(classes + glyphs + right);
                if (l >= lefts or r >= rights) return 0;
                const i: usize = t.u8At(classes + glyphs * 2 + l * rights + r);
                return if (i < values) t.i16At(6 + i * 2) else 0;
            },
            else => return 0,
        }
    }

    fn class(t: Data, gid: u32) u16 {
        const first = t.u16At(0);
        if (gid < first or gid - first >= t.u16At(2)) return 0;
        return t.u16At(4 + @as(usize, gid - first) * 2);
    }
};

pub const Kern = struct {
    d: Data,
    apple: bool,

    pub fn init(d: Data) Kern {
        return .{ .d = d, .apple = d.u32At(0) == 0x00010000 };
    }

    pub fn present(k: Kern) bool {
        return k.apple or (k.d.u16At(0) == 0 and k.d.u16At(2) != 0);
    }

    const Iterator = struct {
        k: Kern,
        at: usize,
        left: u32,

        fn next(it: *Iterator) ?Sub {
            if (it.left == 0) return null;
            it.left -= 1;
            const d = it.k.d.from(it.at);
            if (it.k.apple) {
                const len = d.u32At(0);
                if (len < 8 or len > d.b.len) return null;
                it.at += len;
                const cover = d.u8At(4);
                return .{
                    .d = d.sub(0, len),
                    .header = 8,
                    .format = d.u8At(5),
                    .horizontal = cover & 0x80 == 0,
                    .cross_stream = cover & 0x40 != 0,
                    .variation = cover & 0x20 != 0,
                };
            }
            var len: usize = d.u16At(2);
            if (len < 6) return null;
            // A single subtable may be longer than its 16-bit length can say.
            if (it.left == 0) len = d.b.len;
            if (len > d.b.len) return null;
            it.at += len;
            const cover = d.u8At(5);
            return .{
                .d = d.sub(0, len),
                .header = 6,
                .format = d.u8At(4),
                .horizontal = cover & 1 != 0,
                .cross_stream = cover & 4 != 0,
                .variation = false,
            };
        }
    };

    fn subtables(k: Kern) Iterator {
        if (!k.present()) return .{ .k = k, .at = 0, .left = 0 };
        return if (k.apple)
            .{ .k = k, .at = 8, .left = k.d.u32At(4) }
        else
            .{ .k = k, .at = 4, .left = k.d.u16At(2) };
    }

    pub fn hasStateMachine(k: Kern) bool {
        var it = k.subtables();
        while (it.next()) |s| if (s.format == 1) return true;
        return false;
    }

    pub fn hasCrossStream(k: Kern) bool {
        var it = k.subtables();
        while (it.next()) |s| if (s.cross_stream) return true;
        return false;
    }

    /// `with_gpos`: GPOS has positioned the text too, and then only simple kerning along the line
    /// is added to it.
    pub fn apply(k: Kern, font: *const Font, b: *Buffer, mask: u32, with_gpos: bool) void {
        // Two runs may kern where they meet, even if nothing in this one does.
        b.unsafeToConcat(0, std.math.maxInt(usize));
        if (mask == 0) return;
        var seen_cross = false;
        var it = k.subtables();
        while (it.next()) |s| {
            if (s.variation or s.format == 1 or s.format > 3) continue;
            if (s.horizontal != b.direction.horizontal()) continue;
            if (s.cross_stream and with_gpos) continue;
            if (s.cross_stream and !seen_cross) {
                seen_cross = true;
                // A cross-stream shift carries on to the glyphs after it.
                for (b.positions()) |*p| {
                    p.attach = .cursive;
                    p.chain = if (b.direction.backward()) 1 else -1;
                }
            }
            const back = b.direction.backward();
            if (back) b.reverse();
            kernRun(s, font, b, mask);
            if (back) b.reverse();
            if (!b.ok) return;
        }
        if (seen_cross and b.scratch.has_attachment) b.unsafeToBreakAll();
    }

    fn kernRun(s: Sub, font: *const Font, b: *Buffer, mask: u32) void {
        b.charge(b.len);
        const info = b.text();
        const pos = b.positions();
        const horizontal = b.direction.horizontal();
        var i: usize = 0;
        while (i < info.len) {
            if (info[i].mask & mask == 0) {
                i += 1;
                continue;
            }
            // Marks and hidden characters do not come between a pair.
            var j = i + 1;
            const found = while (j < info.len) : (j += 1) {
                if (info[j].glyph_props & Props.mark != 0) continue;
                if (info[j].isIgnorable()) continue;
                break info[j].mask & mask != 0;
            } else false;
            if (!found) {
                i = @min(j + 1, info.len);
                continue;
            }
            const v: i32 = s.value(info[i].glyph, info[j].glyph);
            if (v != 0) {
                if (s.cross_stream) {
                    if (v == -0x8000) {
                        pos[j].attach = .none;
                        pos[j].chain = 0;
                        if (horizontal) pos[j].y_offset = 0 else pos[j].x_offset = 0;
                    } else {
                        if (horizontal) pos[j].y_offset = font.scaleY(v) else pos[j].x_offset = font.scaleX(v);
                        b.scratch.has_attachment = true;
                    }
                } else {
                    // Half to each side, so that a caret between the two sits in the middle.
                    const d = if (horizontal) font.scaleX(v) else font.scaleY(v);
                    const d1 = d >> 1;
                    const d2 = d - d1;
                    if (horizontal) {
                        pos[i].x_advance +|= d1;
                        pos[j].x_advance +|= d2;
                        pos[j].x_offset +|= d2;
                    } else {
                        pos[i].y_advance +|= d1;
                        pos[j].y_advance +|= d2;
                        pos[j].y_offset +|= d2;
                    }
                }
                b.unsafeToBreak(i, j + 1);
            }
            i = j;
        }
    }
};
