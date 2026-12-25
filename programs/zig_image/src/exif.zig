//! The orientation tag of an EXIF block (CIPA DC-008), the only thing read from one.

const std = @import("std");
const Orientation = @import("types.zig").Orientation;

/// `d` starts at the TIFF header. Anything wrong with the block means an upright picture.
pub fn orientation(d: []const u8) Orientation {
    if (d.len < 8) return .normal;
    const endian: std.builtin.Endian = if (std.mem.eql(u8, d[0..4], "II*\x00")) .little else if (std.mem.eql(u8, d[0..4], "MM\x00*")) .big else return .normal;
    const at = std.mem.readInt(u32, d[4..8], endian);
    if (at > d.len or d.len - at < 2) return .normal;
    const n = std.mem.readInt(u16, d[at..][0..2], endian);
    var rest = d[at + 2 ..];
    for (0..n) |_| {
        if (rest.len < 12) return .normal;
        const e = rest[0..12];
        rest = rest[12..];
        if (std.mem.readInt(u16, e[0..2], endian) != 0x112) continue;
        // One SHORT.
        if (std.mem.readInt(u16, e[2..4], endian) != 3 or std.mem.readInt(u32, e[4..8], endian) != 1) return .normal;
        const v = std.mem.readInt(u16, e[8..10], endian);
        return if (v >= 1 and v <= 8) @enumFromInt(v) else .normal;
    }
    return .normal;
}
