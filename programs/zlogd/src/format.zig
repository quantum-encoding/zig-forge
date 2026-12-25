//! The segment file: a 128-byte header, then frames.
//!
//! All integers are little-endian. A segment is divided into 64 KiB blocks counted from the start
//! of the file, and a frame never crosses a block boundary: the space left at the end of a block
//! is zero. After damage a reader therefore resumes at the next block boundary, which is always
//! a frame's start and never the inside of a message. Searching for a frame magic instead would
//! let a sender put a complete, checksummed frame inside a message and have it read as an entry
//! once the bytes before it are damaged.
//!
//!   header  0  magic "ZLOGSEG\x01"     8  version u32      12 header length u32
//!          16  segment number u64     24  first entry's sequence number u64
//!          32  created, ns i64        40  boot id [16]
//!          56  chain value at the end of the previous segment [32]
//!          88  zero [36]             124  CRC-32C of bytes 0..124
//!
//!   frame   0  magic u32               4  payload length u32
//!           8  sequence number u64    16  chain value [32]
//!          48  zero u32               52  CRC-32C of bytes 0..52 and the payload
//!          56  payload, then zeros to the next multiple of 8
//!
//! Chain: the value after the header is SHA-256("zlog segment 1" || header bytes 0..124); after a
//! frame it is SHA-256("zlog entry 1" || previous value || sequence || length || payload).
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
/// CRC-32C (Castagnoli), as in RFC 3720 (iSCSI).
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const block_len = 64 * 1024;
pub const header_len = 128;
pub const frame_head_len = 56;
pub const version = 1;
pub const max_payload = @import("entry.zig").max_len;
pub const Chain = [32]u8;
pub const zero_chain: Chain = @splat(0);

const segment_magic = "ZLOGSEG\x01";
/// "zRec" as bytes on disk.
const frame_magic: u32 = std.mem.readInt(u32, "zRec", .little);

comptime {
    // The largest frame must fit in the first block, after the header.
    std.debug.assert(header_len + frame_head_len + max_payload <= block_len);
}

pub const Header = struct {
    segment: u64,
    first_seq: u64,
    created: i64,
    boot: [16]u8,
    prev_chain: Chain,
};

pub fn encodeHeader(h: Header) [header_len]u8 {
    var b: [header_len]u8 = @splat(0);
    b[0..8].* = segment_magic.*;
    std.mem.writeInt(u32, b[8..12], version, .little);
    std.mem.writeInt(u32, b[12..16], header_len, .little);
    std.mem.writeInt(u64, b[16..24], h.segment, .little);
    std.mem.writeInt(u64, b[24..32], h.first_seq, .little);
    std.mem.writeInt(i64, b[32..40], h.created, .little);
    b[40..56].* = h.boot;
    b[56..88].* = h.prev_chain;
    std.mem.writeInt(u32, b[124..128], Crc32c.hash(b[0..124]), .little);
    return b;
}

pub const HeaderError = error{ BadHeader, UnsupportedVersion };

pub fn decodeHeader(b: *const [header_len]u8) HeaderError!Header {
    if (std.mem.readInt(u32, b[124..128], .little) != Crc32c.hash(b[0..124])) return error.BadHeader;
    if (!std.mem.eql(u8, b[0..8], segment_magic)) return error.BadHeader;
    if (std.mem.readInt(u32, b[8..12], .little) != version) return error.UnsupportedVersion;
    if (std.mem.readInt(u32, b[12..16], .little) != header_len) return error.BadHeader;
    if (!allZero(b[88..124])) return error.BadHeader;
    return .{
        .segment = std.mem.readInt(u64, b[16..24], .little),
        .first_seq = std.mem.readInt(u64, b[24..32], .little),
        .created = std.mem.readInt(i64, b[32..40], .little),
        .boot = b[40..56].*,
        .prev_chain = b[56..88].*,
    };
}

pub fn chainHeader(b: *const [header_len]u8) Chain {
    var h = Sha256.init(.{});
    h.update("zlog segment 1");
    h.update(b[0..124]);
    return h.finalResult();
}

pub fn chainEntry(prev: *const Chain, seq: u64, payload: []const u8) Chain {
    var n: [12]u8 = undefined;
    std.mem.writeInt(u64, n[0..8], seq, .little);
    std.mem.writeInt(u32, n[8..12], @intCast(payload.len), .little);
    var h = Sha256.init(.{});
    h.update("zlog entry 1");
    h.update(prev);
    h.update(&n);
    h.update(payload);
    return h.finalResult();
}

/// Bytes a frame takes on disk, with its padding.
pub fn frameLen(payload_len: usize) usize {
    return std.mem.alignForward(usize, frame_head_len + payload_len, 8);
}

/// Where the next frame goes when the file ends at `end`: there, or at the next block.
pub fn placeFrame(end: u64, payload_len: usize) u64 {
    const left = block_len - end % block_len;
    return if (frameLen(payload_len) <= left) end else end + left;
}

/// Fill in the 56 bytes before `payload` and the padding after it. `buf` is exactly one frame
/// with the payload already in place.
pub fn sealFrame(buf: []u8, payload_len: usize, seq: u64, chain: *const Chain) void {
    std.debug.assert(buf.len == frameLen(payload_len));
    std.mem.writeInt(u32, buf[0..4], frame_magic, .little);
    std.mem.writeInt(u32, buf[4..8], @intCast(payload_len), .little);
    std.mem.writeInt(u64, buf[8..16], seq, .little);
    buf[16..48].* = chain.*;
    std.mem.writeInt(u32, buf[48..52], 0, .little);
    @memset(buf[frame_head_len + payload_len ..], 0);
    var crc = Crc32c.init();
    crc.update(buf[0..52]);
    crc.update(buf[frame_head_len..][0..payload_len]);
    std.mem.writeInt(u32, buf[52..56], crc.final(), .little);
}

pub const Frame = struct { seq: u64, chain: Chain, payload: []const u8, len: usize };

pub const Parsed = union(enum) {
    frame: Frame,
    /// Nothing but zeros from here to the end of the bytes given.
    zeros,
    /// Neither a whole valid frame nor zeros.
    invalid,
};

/// Read the frame at the start of `b`, the bytes from here to the end of the block (or file).
pub fn parseFrame(b: []const u8) Parsed {
    if (allZero(b[0..@min(b.len, 8)])) return if (allZero(b)) .zeros else .invalid;
    if (b.len < frame_head_len) return .invalid;
    if (std.mem.readInt(u32, b[0..4], .little) != frame_magic) return .invalid;
    const payload_len: usize = std.mem.readInt(u32, b[4..8], .little);
    if (payload_len > max_payload) return .invalid;
    const len = frameLen(payload_len);
    if (len > b.len) return .invalid;
    const payload = b[frame_head_len..][0..payload_len];
    var crc = Crc32c.init();
    crc.update(b[0..52]);
    crc.update(payload);
    if (std.mem.readInt(u32, b[52..56], .little) != crc.final()) return .invalid;
    if (std.mem.readInt(u32, b[48..52], .little) != 0) return .invalid;
    if (!allZero(b[frame_head_len + payload_len .. len])) return .invalid;
    return .{ .frame = .{
        .seq = std.mem.readInt(u64, b[8..16], .little),
        .chain = b[16..48].*,
        .payload = payload,
        .len = len,
    } };
}

/// Whether a frame could begin anywhere in `b` at a multiple of 8. Used only to decide that
/// bytes must be kept, never to read an entry.
pub fn holdsFrameMagic(b: []const u8) bool {
    var i: usize = 0;
    while (i + 4 <= b.len) : (i += 8) {
        if (std.mem.readInt(u32, b[i..][0..4], .little) == frame_magic) return true;
    }
    return false;
}

fn allZero(b: []const u8) bool {
    return std.mem.allEqual(u8, b, 0);
}
