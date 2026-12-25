//! Hebrew: presentation forms for old fonts, and the order of points under a letter.
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const unicode = @import("unicode.zig");
const Plan = @import("plan.zig").Plan;
const Shaper = @import("shapers.zig").Shaper;
const tag = @import("data.zig").tag;

pub const shaper: Shaper = .{
    .compose = compose,
    .reorder_marks = reorderMarks,
    .gpos_tag = tag("hebr"),
};

/// Letters with dagesh, U+05D0..U+05EA; 0 where Unicode has none.
const dagesh_forms = [27]u16{
    0xFB30, 0xFB31, 0xFB32, 0xFB33, 0xFB34, 0xFB35, 0xFB36, 0, 0xFB38, 0xFB39, 0xFB3A, 0xFB3B, 0xFB3C, 0,
    0xFB3E, 0,      0xFB40, 0xFB41, 0,      0xFB43, 0xFB44, 0, 0xFB46, 0xFB47, 0xFB48, 0xFB49, 0xFB4A,
};

fn compose(p: *const Plan, a: u32, b: u32) ?u32 {
    if (unicode.compose(a, b)) |c| return c;
    if (p.has_gpos_mark) return null;
    // Unicode excludes these from composition, but fonts without mark positioning need them.
    return switch (b) {
        0x05B4 => if (a == 0x05D9) 0xFB1D else null, // hiriq
        0x05B7 => switch (a) { // patah
            0x05F2 => 0xFB1F,
            0x05D0 => 0xFB2E,
            else => null,
        },
        0x05B8 => if (a == 0x05D0) 0xFB2F else null, // qamats
        0x05B9 => if (a == 0x05D5) 0xFB4B else null, // holam
        0x05BC => switch (a) { // dagesh
            0x05D0...0x05EA => if (dagesh_forms[a - 0x05D0] != 0) dagesh_forms[a - 0x05D0] else null,
            0xFB2A => 0xFB2C,
            0xFB2B => 0xFB2D,
            else => null,
        },
        0x05BF => switch (a) { // rafe
            0x05D1 => 0xFB4C,
            0x05DB => 0xFB4D,
            0x05E4 => 0xFB4E,
            else => null,
        },
        0x05C1 => switch (a) { // shin dot
            0x05E9 => 0xFB2A,
            0xFB49 => 0xFB2C,
            else => null,
        },
        0x05C2 => switch (a) { // sin dot
            0x05E9 => 0xFB2B,
            0xFB49 => 0xFB2D,
            else => null,
        },
        else => null,
    };
}

/// Patah or qamats, sheva or hiriq, meteg: the meteg goes before the second vowel. (Classes
/// are the renumbered ones of unicode.modifiedClass.)
fn reorderMarks(b: *Buffer, start: usize, end: usize) void {
    var i = start + 2;
    while (i < end) : (i += 1) {
        const c0 = b.info[i - 2].cc();
        const c1 = b.info[i - 1].cc();
        const c2 = b.info[i].cc();
        if ((c0 == 20 or c0 == 21) and (c1 == 22 or c1 == 23) and (c2 == 25 or c2 == 220)) {
            b.mergeClusters(i - 1, i + 1);
            b.rotateRight(i - 1, i);
            break;
        }
    }
}
