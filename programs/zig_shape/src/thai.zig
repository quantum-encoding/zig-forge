//! Thai and Lao: SARA AM comes apart, and fonts without Thai rules get contextual forms from
//! the private-use glyphs Windows and Mac fonts used to carry.
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const Plan = @import("plan.zig").Plan;
const Shaper = @import("shapers.zig").Shaper;
const Font = @import("face.zig").Font;

pub const shaper: Shaper = .{
    .preprocess = preprocess,
    .fallback_position = false,
};

/// Lao mirrors Thai at an offset of 0x80.
fn isSaraAm(u: u32) bool {
    return u & ~@as(u32, 0x80) == 0x0E33;
}

fn isAboveBase(u: u32) bool {
    return switch (u & ~@as(u32, 0x80)) {
        0x0E31, 0x0E34...0x0E37, 0x0E3B, 0x0E47...0x0E4E => true,
        else => false,
    };
}

fn preprocess(p: *const Plan, font: *const Font, b: *Buffer) void {
    // SARA AM is NIKHAHIT and SARA AA; the NIKHAHIT goes under any marks before it.
    b.clearOutput();
    const count = b.len;
    while (b.idx < count and b.ok) {
        const u = b.cur().glyph;
        if (!isSaraAm(u)) {
            b.nextGlyph();
            continue;
        }
        b.outputGlyph(u - 0x0E33 + 0x0E4D);
        if (!b.ok) break;
        b.setContinuation(b.prev());
        b.replaceGlyph(u - 1);
        if (!b.ok) break;
        const o = b.out();
        const end = b.out_len;
        // A mark of class 0, so that its width goes to zero.
        o[end - 2].setGc(.mn);
        var start = end - 2;
        while (start > 0 and isAboveBase(o[start - 1].glyph)) start -= 1;
        if (start + 2 < end) {
            b.mergeOutClusters(start, end);
            const t = o[end - 2];
            @memmove(o[start + 1 .. end - 1], o[start .. end - 2]);
            o[start] = t;
        }
        if (start > 0) b.mergeOutGraphemeClusters(start - 1, end);
    }
    b.sync();
    if (p.props.script == .thai and !p.found_script[0]) privateForms(font, b);
}

const Consonant = enum { normal, ascender, removable_descender, descender, none };

fn consonant(u: u32) Consonant {
    return switch (u) {
        0x0E1B, 0x0E1D, 0x0E1F => .ascender,
        0x0E0D, 0x0E10 => .removable_descender,
        0x0E0E, 0x0E0F => .descender,
        0x0E01...0x0E0C, 0x0E11...0x0E1A, 0x0E1C, 0x0E1E, 0x0E20...0x0E2E => .normal,
        else => .none,
    };
}

const Mark = enum(u2) { above, below, tone };

fn markOf(u: u32) ?Mark {
    return switch (u) {
        0x0E31, 0x0E34...0x0E37, 0x0E47, 0x0E4D, 0x0E4E => .above,
        0x0E38...0x0E3A => .below,
        0x0E48...0x0E4C => .tone,
        else => null,
    };
}

/// Shift the mark down, left, or both; or take the descender off the base.
const Action = enum { none, down, left, down_left, remove_descender };
const Edge = struct { Action, u2 };

/// Above the base, by state (0 free, 1 tall consonant, 2 mark on one, 3 taken) and mark.
const above = [4][3]Edge{
    .{ .{ .none, 3 }, .{ .none, 0 }, .{ .down, 3 } },
    .{ .{ .left, 2 }, .{ .none, 1 }, .{ .down_left, 2 } },
    .{ .{ .none, 3 }, .{ .none, 2 }, .{ .left, 3 } },
    .{ .{ .none, 3 }, .{ .none, 3 }, .{ .none, 3 } },
};
/// Below it, by state (0 free, 1 removable descender, 2 taken).
const below = [3][3]Edge{
    .{ .{ .none, 0 }, .{ .none, 2 }, .{ .none, 0 } },
    .{ .{ .none, 1 }, .{ .remove_descender, 2 }, .{ .none, 1 } },
    .{ .{ .none, 2 }, .{ .down, 2 }, .{ .none, 2 } },
};

fn privateForms(font: *const Font, b: *Buffer) void {
    var up: u2 = 3;
    var down: u2 = 2;
    var base: usize = 0;
    for (b.text(), 0..) |*i, k| {
        const m = markOf(i.glyph) orelse {
            const c = consonant(i.glyph);
            up = switch (c) {
                .normal, .removable_descender, .descender => 0,
                .ascender => 1,
                .none => 3,
            };
            down = switch (c) {
                .normal, .ascender => 0,
                .removable_descender => 1,
                .descender, .none => 2,
            };
            base = k;
            continue;
        };
        const a = above[up][@backingInt(m)];
        const d = below[down][@backingInt(m)];
        up = a[1];
        down = d[1];
        const action = if (a[0] != .none) a[0] else d[0];
        b.unsafeToBreak(base, k);
        const g = if (action == .remove_descender) &b.info[base] else i;
        g.glyph = privateForm(font, g.glyph, action);
    }
}

fn privateForm(font: *const Font, u: u32, action: Action) u32 {
    const Form = struct { u16, u16, u16 };
    // Character, then its form in Windows and in Mac fonts.
    const forms: []const Form = switch (action) {
        .none => return u,
        .down => &.{
            .{ 0x0E48, 0xF70A, 0xF88B }, .{ 0x0E49, 0xF70B, 0xF88E }, .{ 0x0E4A, 0xF70C, 0xF891 },
            .{ 0x0E4B, 0xF70D, 0xF894 }, .{ 0x0E4C, 0xF70E, 0xF897 }, .{ 0x0E38, 0xF718, 0xF89B },
            .{ 0x0E39, 0xF719, 0xF89C }, .{ 0x0E3A, 0xF71A, 0xF89D },
        },
        .down_left => &.{
            .{ 0x0E48, 0xF705, 0xF88C }, .{ 0x0E49, 0xF706, 0xF88F }, .{ 0x0E4A, 0xF707, 0xF892 },
            .{ 0x0E4B, 0xF708, 0xF895 }, .{ 0x0E4C, 0xF709, 0xF898 },
        },
        .left => &.{
            .{ 0x0E48, 0xF713, 0xF88A }, .{ 0x0E49, 0xF714, 0xF88D }, .{ 0x0E4A, 0xF715, 0xF890 },
            .{ 0x0E4B, 0xF716, 0xF893 }, .{ 0x0E4C, 0xF717, 0xF896 }, .{ 0x0E31, 0xF710, 0xF884 },
            .{ 0x0E34, 0xF701, 0xF885 }, .{ 0x0E35, 0xF702, 0xF886 }, .{ 0x0E36, 0xF703, 0xF887 },
            .{ 0x0E37, 0xF704, 0xF888 }, .{ 0x0E47, 0xF712, 0xF889 }, .{ 0x0E4D, 0xF711, 0xF899 },
        },
        .remove_descender => &.{ .{ 0x0E0D, 0xF70F, 0xF89A }, .{ 0x0E10, 0xF700, 0xF89E } },
    };
    for (forms) |f| if (f[0] == u) {
        if (font.glyph(f[1]) != null) return f[1];
        if (font.glyph(f[2]) != null) return f[2];
        break;
    };
    return u;
}
