//! The bundled-font rule (GUI_SPEC §3.5): sfnt version 0x00010000 with `glyf` and `loca`
//! tables, no `CFF `/`CFF2`, and no variation tables (`fvar`, `gvar`). Runs at compile time on
//! the embedded fonts, and at run time in tests.

const std = @import("std");

pub const Error = error{ Truncated, NotStaticTrueType, CffOutlines, VariableFont, MissingGlyf, MissingLoca };

pub fn require(data: []const u8) Error!void {
    if (data.len < 12) return error.Truncated;
    if (std.mem.readInt(u32, data[0..4], .big) != 0x00010000) return error.NotStaticTrueType;
    const n = std.mem.readInt(u16, data[4..6], .big);
    if (data.len < 12 + @as(usize, n) * 16) return error.Truncated;
    var glyf = false;
    var loca = false;
    for (0..n) |i| {
        const tag = data[12 + i * 16 ..][0..4];
        if (std.mem.eql(u8, tag, "CFF ") or std.mem.eql(u8, tag, "CFF2")) return error.CffOutlines;
        if (std.mem.eql(u8, tag, "fvar") or std.mem.eql(u8, tag, "gvar")) return error.VariableFont;
        glyf = glyf or std.mem.eql(u8, tag, "glyf");
        loca = loca or std.mem.eql(u8, tag, "loca");
    }
    if (!glyf) return error.MissingGlyf;
    if (!loca) return error.MissingLoca;
}
