//! The LUKS2 binary header: 4096 big-endian bytes in front of each copy of the JSON area.
const std = @import("std");
const Hash = @import("hash.zig").Hash;

pub const bin_size = 4096;
pub const min_size = 0x4000;
pub const max_size = 0x400000;
/// Where a second copy may start, and so the sizes one copy may have.
pub const sizes = [_]u64{ 0x4000, 0x8000, 0x10000, 0x20000, 0x40000, 0x80000, 0x100000, 0x200000, 0x400000 };

const magic_primary = "LUKS\xba\xbe";
const magic_secondary = "SKUL\xba\xbe";
const csum_offset = 448;
const csum_len = 64;

pub const Copy = enum {
    primary,
    secondary,

    pub fn other(c: Copy) Copy {
        return if (c == .primary) .secondary else .primary;
    }
};

pub const Error = error{
    /// No LUKS magic at this place.
    NotLuks,
    /// LUKS, but not version 2 (version 1 is not supported).
    UnsupportedVersion,
    /// The fields contradict each other or the place they were read from.
    InvalidHeader,
    /// The checksum names a hash this library does not have.
    UnsupportedHash,
    /// The checksum does not match: torn write, corruption or tampering without a fix-up.
    ChecksumMismatch,
};

pub const Binary = struct {
    hdr_size: u64,
    seqid: u64,
    label: [48]u8,
    checksum_hash: Hash,
    salt: [64]u8,
    uuid: [40]u8,
    subsystem: [48]u8,

    /// Read the fields and check everything that can be checked before the JSON is available.
    pub fn parse(raw: *const [bin_size]u8, copy: Copy, offset: u64) Error!Binary {
        const magic = if (copy == .primary) magic_primary else magic_secondary;
        if (!std.mem.eql(u8, raw[0..6], magic)) return error.NotLuks;
        if (std.mem.readInt(u16, raw[6..8], .big) != 2) return error.UnsupportedVersion;
        const hdr_size = std.mem.readInt(u64, raw[8..16], .big);
        if (std.mem.indexOfScalar(u64, &sizes, hdr_size) == null) return error.InvalidHeader;
        if (std.mem.readInt(u64, raw[256..264], .big) != offset) return error.InvalidHeader;
        if (offset != (if (copy == .primary) 0 else hdr_size)) return error.InvalidHeader;
        return .{
            .hdr_size = hdr_size,
            .seqid = std.mem.readInt(u64, raw[16..24], .big),
            .label = raw[24..72].*,
            .checksum_hash = Hash.parse(text(raw[72..104])) orelse return error.UnsupportedHash,
            .salt = raw[104..168].*,
            .uuid = raw[168..208].*,
            .subsystem = raw[208..256].*,
        };
    }

    /// Lay the header out with the checksum over it and `json_area`.
    pub fn serialize(b: *const Binary, copy: Copy, json_area: []const u8, raw: *[bin_size]u8) void {
        std.debug.assert(json_area.len == b.hdr_size - bin_size);
        @memset(raw, 0);
        raw[0..6].* = (if (copy == .primary) magic_primary else magic_secondary).*;
        std.mem.writeInt(u16, raw[6..8], 2, .big);
        std.mem.writeInt(u64, raw[8..16], b.hdr_size, .big);
        std.mem.writeInt(u64, raw[16..24], b.seqid, .big);
        raw[24..72].* = b.label;
        const alg = b.checksum_hash.name();
        @memcpy(raw[72..][0..alg.len], alg);
        raw[104..168].* = b.salt;
        raw[168..208].* = b.uuid;
        raw[208..256].* = b.subsystem;
        std.mem.writeInt(u64, raw[256..264], if (copy == .primary) 0 else b.hdr_size, .big);
        var digest: [Hash.max_digest]u8 = undefined;
        const d = checksum(b.checksum_hash, raw, json_area, &digest);
        @memcpy(raw[csum_offset..][0..d.len], d);
    }

    /// The checksum detects accidents. It is keyed by nothing, so anyone can recompute it.
    pub fn verify(b: *const Binary, raw: *const [bin_size]u8, json_area: []const u8) Error!void {
        var digest: [Hash.max_digest]u8 = undefined;
        const d = checksum(b.checksum_hash, raw, json_area, &digest);
        if (!std.mem.eql(u8, d, raw[csum_offset..][0..d.len])) return error.ChecksumMismatch;
    }
};

fn checksum(hash: Hash, raw: *const [bin_size]u8, json_area: []const u8, out: *[Hash.max_digest]u8) []u8 {
    const zeros: [csum_len]u8 = @splat(0);
    return hash.digest(&.{ raw[0..csum_offset], &zeros, raw[csum_offset + csum_len ..], json_area }, out);
}

/// The text of a NUL-padded field. The last byte never counts, as in cryptsetup.
pub fn text(field: []const u8) []const u8 {
    const body = field[0 .. field.len - 1];
    return body[0 .. std.mem.indexOfScalar(u8, body, 0) orelse body.len];
}
