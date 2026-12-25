//! Positioning without help from the font: marks from glyph boxes, spaces from the em.
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const face_mod = @import("face.zig");
const Font = face_mod.Font;
const Extents = face_mod.Extents;
const saturate = face_mod.saturate;
const unicode = @import("unicode.zig");

/// Canonical combining classes with a place.
const Class = struct {
    const attached_below_left = 200;
    const attached_below = 202;
    const attached_above = 214;
    const attached_above_right = 216;
    const below_left = 218;
    const below = 220;
    const below_right = 222;
    const above_left = 228;
    const above = 230;
    const above_right = 232;
    const double_below = 233;
    const double_above = 234;
};

/// Where the script-specific classes sit; arguments are unicode.modifiedClass values.
fn place(u: u32, class: u8) u8 {
    if (class >= 200) return class;
    if (u & ~@as(u32, 0xFF) == 0x0E00) {
        if (class == 0) return switch (u) {
            0x0E31, 0x0E34...0x0E37, 0x0E47, 0x0E4C...0x0E4E => Class.above_right,
            0x0EB1, 0x0EB4...0x0EB7, 0x0EBB, 0x0ECC, 0x0ECD => Class.above,
            0x0EBC => Class.below,
            else => class,
        };
        if (u == 0x0E3A) return Class.below_right;
    }
    return switch (class) {
        // Hebrew
        22, 15, 16, 17, 23, 18, 19, 20, 21, 24, 25 => Class.below,
        13 => Class.attached_above,
        10 => Class.above_right,
        11, 14 => Class.above_left,
        26 => Class.above,
        // Arabic and Syriac
        28, 29, 31, 32, 27, 34, 35, 36 => Class.above,
        30, 33 => Class.below,
        // Thai, Lao, Tibetan
        3 => Class.below_right,
        107 => Class.above_right,
        118 => Class.below,
        122 => Class.above,
        129, 131 => Class.below,
        132 => Class.above,
        else => class,
    };
}

/// Before glyph ids replace the characters.
pub fn classifyMarks(b: *Buffer) void {
    for (b.text()) |*i| if (i.gc() == .mn) i.setCc(place(i.glyph, i.cc()));
}

pub fn placeMarks(font: *const Font, b: *Buffer, adjust: bool) void {
    var start: usize = 0;
    for (1..@max(b.len, 1)) |i| {
        const g = b.info[i];
        if (g.isUnicodeMark() or g.isHidden() or g.isIgnorable()) continue;
        cluster(font, b, start, i, adjust);
        start = i;
    }
    cluster(font, b, start, b.len, adjust);
}

fn cluster(font: *const Font, b: *Buffer, start: usize, end: usize, adjust: bool) void {
    if (end < start + 2) return;
    var i = start;
    while (i < end) : (i += 1) {
        if (b.info[i].isUnicodeMark()) continue;
        var j = i + 1;
        while (j < end) : (j += 1) {
            const g = b.info[j];
            if (!g.isHidden() and !g.isIgnorable() and !g.isUnicodeMark()) break;
        }
        aroundBase(font, b, i, j, adjust);
        i = j - 1;
    }
}

fn aroundBase(font: *const Font, b: *Buffer, base: usize, end: usize, adjust: bool) void {
    b.unsafeToBreak(base, end);
    const info = b.info;
    const pos = b.pos;
    var box = font.extents(info[base].glyph) orelse {
        for (info[base + 1 .. end], pos[base + 1 .. end]) |i, *p| if (i.gc() == .mn) {
            if (adjust) {
                p.x_offset -|= p.x_advance;
                p.y_offset -|= p.y_advance;
            }
            p.x_advance = 0;
            p.y_advance = 0;
        };
        return;
    };
    box.y_bearing +|= pos[base].y_offset;
    // Centre on the advance, not the ink: it also works for a base without any.
    box.x_bearing = pos[base].x_offset;
    box.width = font.hAdvance(info[base].glyph);

    const lig = info[base].ligId();
    const parts: i32 = @intCast(info[base].ligCount());
    const forward = !b.direction.backward();
    var x: i32 = if (forward) 0 -| pos[base].x_advance else 0;
    var y: i32 = if (forward) 0 -| pos[base].y_advance else 0;
    const ltr = if (b.direction.horizontal())
        b.direction == .ltr
    else
        (unicode.horizontalDirection(b.script) orelse .rtl) == .ltr;

    var part_box = box;
    var last_part: i32 = -1;
    var last_class: u32 = 255;
    var stack = box;
    for (base + 1..end) |i| {
        const class = info[i].cc();
        if (class == 0) {
            if (forward) {
                x -|= pos[i].x_advance;
                y -|= pos[i].y_advance;
            } else {
                x +|= pos[i].x_advance;
                y +|= pos[i].y_advance;
            }
            continue;
        }
        if (parts > 1) {
            var part = @as(i32, @intCast(info[i].ligComp())) - 1;
            if (lig == 0 or lig != info[i].ligId() or part >= parts) part = parts - 1;
            if (part != last_part) {
                last_part = part;
                last_class = 255;
                part_box = box;
                const from_left = if (ltr) part else parts - 1 - part;
                part_box.x_bearing = saturate(@as(i64, box.x_bearing) + @divTrunc(@as(i64, from_left) * box.width, parts));
                part_box.width = @divTrunc(box.width, parts);
            }
        }
        if (class != last_class) {
            last_class = class;
            stack = part_box;
        }
        placeMark(font, b, &stack, i, class);
        pos[i].x_advance = 0;
        pos[i].y_advance = 0;
        pos[i].x_offset +|= x;
        pos[i].y_offset +|= y;
    }
}

/// Put mark `i` against `box`, and grow the box by it so that the next one stacks.
fn placeMark(font: *const Font, b: *Buffer, box: *Extents, i: usize, class: u8) void {
    const mark = font.extents(b.info[i].glyph) orelse return;
    const gap = @divTrunc(font.y_scale, 16);
    const p = &b.pos[i];
    p.x_offset = 0;
    p.y_offset = 0;
    const left: i64 = box.x_bearing;
    const width: i64 = box.width;
    const double = class == Class.double_below or class == Class.double_above;
    p.x_offset = saturate(if (double and b.direction == .ltr)
        left + width - @divTrunc(mark.width, 2) - mark.x_bearing
    else if (double and b.direction == .rtl)
        left - @divTrunc(mark.width, 2) - mark.x_bearing
    else switch (class) {
        Class.attached_below_left, Class.below_left, Class.above_left => left - mark.x_bearing,
        Class.attached_above_right, Class.below_right, Class.above_right => left + width - mark.width - mark.x_bearing,
        else => left + @divTrunc(width - mark.width, 2) - mark.x_bearing,
    });

    switch (class) {
        Class.double_below, Class.below_left, Class.below, Class.below_right, Class.attached_below_left, Class.attached_below => {
            if (class != Class.attached_below_left and class != Class.attached_below) box.height -|= gap;
            p.y_offset = saturate(@as(i64, box.y_bearing) + box.height - mark.y_bearing);
            // Never lift a mark that already hangs lower.
            if ((gap > 0) == (p.y_offset > 0)) {
                box.height -|= p.y_offset;
                p.y_offset = 0;
            }
            box.height +|= mark.height;
        },
        Class.double_above, Class.above_left, Class.above, Class.above_right, Class.attached_above, Class.attached_above_right => {
            if (class != Class.attached_above and class != Class.attached_above_right) {
                box.y_bearing +|= gap;
                box.height -|= gap;
            }
            p.y_offset = saturate(@as(i64, box.y_bearing) - mark.y_bearing - mark.height);
            // Lower a high mark only half way.
            if ((gap > 0) != (p.y_offset > 0)) {
                const correction = -@divTrunc(p.y_offset, 2);
                box.y_bearing +|= correction;
                box.height -|= correction;
                p.y_offset +|= correction;
            }
            box.y_bearing -|= mark.height;
            box.height +|= mark.height;
        },
        else => {},
    }
}

/// Widths for spaces the font lacks, which were mapped to its ordinary one.
pub fn spaces(font: *const Font, b: *Buffer) void {
    const horizontal = b.direction.horizontal();
    for (b.text(), b.positions()) |i, *p| {
        if (!i.isSpace() or i.ligated()) continue;
        if (b.invisible) |g| if (i.glyph == g) {
            if (horizontal) p.x_advance = @divTrunc(font.x_scale, 4) else p.y_advance = saturate(@divTrunc(-@as(i64, font.y_scale), 4));
        };
        const kind = i.spaceKind();
        const scale: i64 = if (horizontal) font.x_scale else font.y_scale;
        const sign: i64 = if (horizontal) 1 else -1;
        const advance = if (horizontal) &p.x_advance else &p.y_advance;
        switch (kind) {
            .none, .space => {},
            .em, .em_2, .em_3, .em_4, .em_5, .em_6, .em_16 => {
                const n: i64 = @backingInt(kind);
                advance.* = saturate(sign * @divTrunc(scale + @divTrunc(n, 2), n));
            },
            .em_4_18 => advance.* = saturate(sign * @divTrunc(scale * 4, 18)),
            .figure => for ('0'..'9' + 1) |u| if (font.glyph(@intCast(u))) |g| {
                advance.* = if (horizontal) font.hAdvance(g) else font.vAdvance(g);
                break;
            },
            .punctuation => if (font.glyph('.') orelse font.glyph(',')) |g| {
                advance.* = if (horizontal) font.hAdvance(g) else font.vAdvance(g);
            },
            .narrow => advance.* = @divTrunc(advance.*, 2),
        }
    }
}
