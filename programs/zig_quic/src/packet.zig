//! QUIC packet headers (RFC 9000 section 17), packet number coding (sections 17.1, A.2, A.3)
//! and the version-independent parts of RFC 8999. Parsing here covers only what is readable
//! before header protection is removed; `protection.zig` does the rest.
const std = @import("std");
const wire = @import("wire.zig");

pub const version_1: u32 = 0x0000_0001;
pub const max_cid_len = 20;
/// Smallest UDP payload that may carry an Initial packet (section 14.1).
pub const min_initial_datagram = 1200;
pub const retry_tag_len = 16;
/// Bytes a packet needs after its packet number offset: 4 for the longest packet number and 16
/// for the header protection sample (RFC 9001 section 5.4.2).
pub const min_protected_len = 4 + 16;

pub const ConnId = struct {
    buf: [max_cid_len]u8 = @splat(0),
    len: u8 = 0,

    pub const empty: ConnId = .{};

    /// Null when `b` is longer than the 20 bytes QUIC v1 allows.
    pub fn from(b: []const u8) ?ConnId {
        if (b.len > max_cid_len) return null;
        var c: ConnId = .{ .len = @intCast(b.len) };
        @memcpy(c.buf[0..b.len], b);
        return c;
    }

    pub fn slice(c: *const ConnId) []const u8 {
        return c.buf[0..c.len];
    }

    pub fn eql(a: *const ConnId, b: *const ConnId) bool {
        return std.mem.eql(u8, a.slice(), b.slice());
    }
};

/// The three packet number spaces (section 12.3).
pub const Space = enum(u2) { initial, handshake, application };

pub const LongType = enum(u2) { initial = 0, zero_rtt = 1, handshake = 2, retry = 3 };

/// A packet that carries a protected packet number: Initial, 0-RTT or Handshake.
pub const Long = struct {
    type: LongType,
    dcid: ConnId,
    scid: ConnId,
    /// Initial only; empty otherwise.
    token: []const u8,
    /// Offset of the packet number in the packet.
    pn_offset: usize,
};

pub const Retry = struct {
    dcid: ConnId,
    scid: ConnId,
    token: []const u8,
    tag: [retry_tag_len]u8,
};

pub const VersionNegotiation = struct {
    /// Version-independent: up to 255 bytes each.
    dcid: []const u8,
    scid: []const u8,
    /// A non-empty multiple of four bytes, each group a version.
    versions: []const u8,

    pub fn contains(vn: VersionNegotiation, version: u32) bool {
        var i: usize = 0;
        while (i + 4 <= vn.versions.len) : (i += 4) {
            if (std.mem.readInt(u32, vn.versions[i..][0..4], .big) == version) return true;
        }
        return false;
    }
};

pub const Header = union(enum) {
    long: Long,
    retry: Retry,
    version_negotiation: VersionNegotiation,
    /// A long header of a version this library does not speak.
    unsupported: struct { version: u32, dcid: []const u8, scid: []const u8 },
    short: struct { dcid: ConnId, pn_offset: usize },
};

pub const Parsed = struct {
    header: Header,
    /// Bytes of the datagram this packet occupies; the next coalesced packet starts after it.
    len: usize,
};

/// The datagram, or the rest of it, is not a QUIC packet this endpoint can read; drop it.
pub const ParseError = error{InvalidPacket};

/// Read the header of the first packet in `datagram`. Short headers do not say how long their
/// connection ID is, so the caller gives the length it issues.
pub fn parse(datagram: []const u8, short_dcid_len: usize) ParseError!Parsed {
    return parseInner(datagram, short_dcid_len) catch return error.InvalidPacket;
}

fn parseInner(datagram: []const u8, short_dcid_len: usize) (ParseError || wire.ReadError)!Parsed {
    var r: wire.Reader = .init(datagram);
    const first = try r.byte();
    if (first & 0x80 == 0) {
        if (first & 0x40 == 0) return error.InvalidPacket;
        const dcid = ConnId.from(try r.bytes(short_dcid_len)) orelse return error.InvalidPacket;
        if (r.remaining() < min_protected_len) return error.InvalidPacket;
        return .{ .header = .{ .short = .{ .dcid = dcid, .pn_offset = r.pos } }, .len = datagram.len };
    }

    const version = try r.int(u32);
    const dcid_raw = try r.bytes(try r.byte());
    const scid_raw = try r.bytes(try r.byte());
    if (version == 0) {
        const versions = r.rest();
        if (versions.len == 0 or versions.len % 4 != 0) return error.InvalidPacket;
        return .{ .header = .{ .version_negotiation = .{
            .dcid = dcid_raw,
            .scid = scid_raw,
            .versions = versions,
        } }, .len = datagram.len };
    }
    if (version != version_1) return .{ .header = .{ .unsupported = .{
        .version = version,
        .dcid = dcid_raw,
        .scid = scid_raw,
    } }, .len = datagram.len };

    if (first & 0x40 == 0) return error.InvalidPacket;
    const dcid = ConnId.from(dcid_raw) orelse return error.InvalidPacket;
    const scid = ConnId.from(scid_raw) orelse return error.InvalidPacket;
    const kind: LongType = @fromBackingInt(@as(u2, @truncate(first >> 4)));
    if (kind == .retry) {
        const body = r.rest();
        // A Retry with no token is discarded (section 17.2.5.2).
        if (body.len <= retry_tag_len) return error.InvalidPacket;
        const token = body[0 .. body.len - retry_tag_len];
        return .{ .header = .{ .retry = .{
            .dcid = dcid,
            .scid = scid,
            .token = token,
            .tag = body[token.len..][0..retry_tag_len].*,
        } }, .len = datagram.len };
    }
    const token: []const u8 = if (kind == .initial) try r.varBytes() else "";
    const length = try r.varint();
    if (length > r.remaining() or length < min_protected_len) return error.InvalidPacket;
    return .{ .header = .{ .long = .{
        .type = kind,
        .dcid = dcid,
        .scid = scid,
        .token = token,
        .pn_offset = r.pos,
    } }, .len = r.pos + @as(usize, @intCast(length)) };
}

/// Bytes (1..4) that `full_pn` must be sent in so a receiver that has seen nothing newer than
/// `largest_acked` recovers it (section A.2).
pub fn pnLen(full_pn: u64, largest_acked: ?u64) u3 {
    const unacked = if (largest_acked) |a| full_pn - a else full_pn + 1;
    if (unacked < 1 << 7) return 1;
    if (unacked < 1 << 15) return 2;
    if (unacked < 1 << 23) return 3;
    return 4;
}

/// Recover a full packet number from its `len` low bytes (section A.3). `expected` is one more
/// than the largest packet number processed in the space, or 0 before the first.
pub fn decodePn(expected: u64, truncated: u32, len: u3) u64 {
    const win = @as(u64, 1) << (@as(u6, len) * 8);
    const half = win / 2;
    const candidate = (expected & ~(win - 1)) | truncated;
    if (candidate + half <= expected and candidate < (1 << 62) - win) return candidate + win;
    if (candidate > expected + half and candidate >= win) return candidate - win;
    return candidate;
}

/// Where a long header's Length field landed, so the caller can fill it once the payload size
/// is known.
pub const LongWritten = struct { length_offset: usize, pn_offset: usize };

/// Write an Initial or Handshake header up to and including the packet number, with a two-byte
/// Length field left as zero.
pub fn writeLong(
    w: *wire.Writer,
    kind: LongType,
    dcid: ConnId,
    scid: ConnId,
    token: []const u8,
    pn: u64,
    pn_len: u3,
) wire.WriteError!LongWritten {
    std.debug.assert(kind == .initial or kind == .handshake);
    try w.byte(0xc0 | @as(u8, @backingInt(kind)) << 4 | (pn_len - 1));
    try w.int(u32, version_1);
    try w.byte(dcid.len);
    try w.bytes(dcid.slice());
    try w.byte(scid.len);
    try w.bytes(scid.slice());
    if (kind == .initial) try w.varBytes(token);
    const length_offset = w.pos;
    try w.varintSized(0, 2);
    const pn_offset = w.pos;
    try writePn(w, pn, pn_len);
    return .{ .length_offset = length_offset, .pn_offset = pn_offset };
}

/// Fill the Length field: packet number, payload and tag. At most 16383.
pub fn patchLength(buf: []u8, at: LongWritten, length: usize) void {
    std.debug.assert(length < 1 << 14);
    std.mem.writeInt(u16, buf[at.length_offset..][0..2], @as(u16, @intCast(length)) | 0x4000, .big);
}

/// Write a short header; returns the packet number offset.
pub fn writeShort(w: *wire.Writer, dcid: ConnId, key_phase: u1, pn: u64, pn_len: u3) wire.WriteError!usize {
    try w.byte(0x40 | @as(u8, key_phase) << 2 | (pn_len - 1));
    try w.bytes(dcid.slice());
    const at = w.pos;
    try writePn(w, pn, pn_len);
    return at;
}

fn writePn(w: *wire.Writer, pn: u64, pn_len: u3) wire.WriteError!void {
    var tmp: [8]u8 = undefined;
    std.mem.writeInt(u64, &tmp, pn, .big);
    try w.bytes(tmp[8 - @as(usize, pn_len) ..]);
}

/// A Version Negotiation packet answering a packet that carried `dcid` and `scid` (which are
/// swapped, section 17.2.1). `random` fills the unused bits; `grease` is a reserved version
/// listed beside version 1.
pub fn writeVersionNegotiation(w: *wire.Writer, dcid: []const u8, scid: []const u8, random: u8, grease: u32) wire.WriteError!void {
    try w.byte(0xc0 | (random & 0x3f));
    try w.int(u32, 0);
    try w.byte(@intCast(scid.len));
    try w.bytes(scid);
    try w.byte(@intCast(dcid.len));
    try w.bytes(dcid);
    try w.int(u32, version_1);
    try w.int(u32, (grease & 0xf0f0_f0f0) | 0x0a0a_0a0a);
}
