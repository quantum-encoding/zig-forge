//! The bytes between two peers: handshake and messages of BEP 3, 6 (fast), 10 (extensions)
//! and 52 (hashes). Reading checks form and size; what a message means is `Swarm`'s business.

const std = @import("std");
const merkle = @import("merkle.zig");

pub const block_length = merkle.block_length;
pub const protocol_name = "BitTorrent protocol";
pub const handshake_length = 68;

/// Most hashes in one request (BEP 52), and most proof layers.
pub const max_hashes = 512;
pub const max_proof_layers = merkle.max_layers;
/// An extended message: metadata comes in blocks of 16 KiB behind a short dictionary.
pub const max_extended = 64 << 10;

pub const Reserved = packed struct {
    extensions: bool = false,
    fast: bool = false,
    dht: bool = false,
    /// With a version 1 hash: version 2 would do too.
    v2: bool = false,

    fn encode(r: Reserved) [8]u8 {
        var b: [8]u8 = @splat(0);
        if (r.extensions) b[5] |= 0x10;
        if (r.fast) b[7] |= 0x04;
        if (r.dht) b[7] |= 0x01;
        if (r.v2) b[7] |= 0x10;
        return b;
    }
    fn decode(b: *const [8]u8) Reserved {
        return .{
            .extensions = b[5] & 0x10 != 0,
            .fast = b[7] & 0x04 != 0,
            .dht = b[7] & 0x01 != 0,
            .v2 = b[7] & 0x10 != 0,
        };
    }
};

pub const Handshake = struct {
    reserved: Reserved,
    hash: [20]u8,
    peer_id: [20]u8,

    pub fn encode(h: Handshake) [handshake_length]u8 {
        return .{protocol_name.len} ++ protocol_name.* ++ h.reserved.encode() ++ h.hash ++ h.peer_id;
    }

    pub fn decode(b: *const [handshake_length]u8) error{ProtocolError}!Handshake {
        try checkStart(b);
        return .{ .reserved = .decode(b[20..28]), .hash = b[28..48].*, .peer_id = b[48..68].* };
    }

    /// Whether `b`, which may be only the beginning, can be a handshake.
    pub fn checkStart(b: []const u8) error{ProtocolError}!void {
        const want = [_]u8{protocol_name.len} ++ protocol_name;
        const n = @min(b.len, want.len);
        if (!std.mem.eql(u8, b[0..n], want[0..n])) return error.ProtocolError;
    }
};

pub const Block = struct {
    piece: u32,
    begin: u32,
    length: u32,

    pub fn eql(a: Block, b: Block) bool {
        return a.piece == b.piece and a.begin == b.begin and a.length == b.length;
    }
};

pub const HashRange = struct {
    root: merkle.Hash,
    /// Layers above the leaves.
    base: u32,
    index: u32,
    length: u32,
    proof_layers: u32,

    pub fn eql(a: *const HashRange, b: *const HashRange) bool {
        return std.mem.eql(u8, &a.root, &b.root) and a.base == b.base and a.index == b.index and
            a.length == b.length and a.proof_layers == b.proof_layers;
    }

    /// Hashes in the answer: the range, and the uncles above it. The proof layers inside the
    /// range are counted but not sent.
    pub fn uncles(r: *const HashRange) u32 {
        const inside = @ctz(r.length) - 1;
        return r.proof_layers -| inside;
    }

    fn valid(r: *const HashRange) bool {
        return r.length >= 2 and r.length <= max_hashes and @popCount(r.length) == 1 and
            r.index % r.length == 0 and r.base < merkle.max_layers and r.proof_layers <= max_proof_layers;
    }
};

pub const Message = union(enum) {
    keep_alive,
    choke,
    unchoke,
    interested,
    not_interested,
    have: u32,
    bitfield: []const u8,
    request: Block,
    piece: struct { piece: u32, begin: u32, data: []const u8 },
    cancel: Block,
    port: u16,
    suggest: u32,
    have_all,
    have_none,
    reject: Block,
    allowed_fast: u32,
    extended: struct { id: u8, payload: []const u8 },
    hash_request: HashRange,
    hashes: struct { range: HashRange, hashes: []const u8 },
    hash_reject: HashRange,
    unknown: u8,
};

pub const Error = error{ProtocolError};

/// The longest message a peer may send when the torrent has `pieces` pieces.
pub fn maxMessage(pieces: u32) u32 {
    return @max(max_extended, pieces / 8 + 2);
}

/// The first message in `bytes` and how many bytes it takes; null if it is not all there.
pub fn decode(bytes: []const u8, max: u32) Error!?struct { message: Message, len: usize } {
    if (bytes.len < 4) return null;
    const n = std.mem.readInt(u32, bytes[0..4], .big);
    if (n == 0) return .{ .message = .keep_alive, .len = 4 };
    if (n > max) return error.ProtocolError;
    if (bytes.len - 4 < n) return null;
    return .{ .message = try body(bytes[4], bytes[5..][0 .. n - 1]), .len = 4 + @as(usize, n) };
}

fn body(id: u8, b: []const u8) Error!Message {
    switch (id) {
        0 => return empty(.choke, b),
        1 => return empty(.unchoke, b),
        2 => return empty(.interested, b),
        3 => return empty(.not_interested, b),
        4 => return .{ .have = try single(b) },
        5 => return .{ .bitfield = b },
        6 => return .{ .request = try block(b) },
        7 => {
            if (b.len <= 8 or b.len > 8 + block_length) return error.ProtocolError;
            return .{ .piece = .{ .piece = int(b, 0), .begin = int(b, 4), .data = b[8..] } };
        },
        8 => return .{ .cancel = try block(b) },
        9 => {
            if (b.len != 2) return error.ProtocolError;
            return .{ .port = std.mem.readInt(u16, b[0..2], .big) };
        },
        13 => return .{ .suggest = try single(b) },
        14 => return empty(.have_all, b),
        15 => return empty(.have_none, b),
        16 => return .{ .reject = try block(b) },
        17 => return .{ .allowed_fast = try single(b) },
        20 => {
            if (b.len == 0) return error.ProtocolError;
            return .{ .extended = .{ .id = b[0], .payload = b[1..] } };
        },
        21 => {
            if (b.len != 48) return error.ProtocolError;
            return .{ .hash_request = try range(b[0..48]) };
        },
        22 => {
            if (b.len < 48) return error.ProtocolError;
            const r = try range(b[0..48]);
            if (b.len - 48 != @as(usize, r.length + r.uncles()) * 32) return error.ProtocolError;
            return .{ .hashes = .{ .range = r, .hashes = b[48..] } };
        },
        23 => {
            if (b.len != 48) return error.ProtocolError;
            return .{ .hash_reject = try range(b[0..48]) };
        },
        else => return .{ .unknown = id },
    }
}

fn empty(m: Message, b: []const u8) Error!Message {
    return if (b.len == 0) m else error.ProtocolError;
}
fn int(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}
fn single(b: []const u8) Error!u32 {
    return if (b.len == 4) int(b, 0) else error.ProtocolError;
}
fn block(b: []const u8) Error!Block {
    if (b.len != 12) return error.ProtocolError;
    const r: Block = .{ .piece = int(b, 0), .begin = int(b, 4), .length = int(b, 8) };
    if (r.length == 0 or r.length > block_length) return error.ProtocolError;
    return r;
}
fn range(b: *const [48]u8) Error!HashRange {
    const r: HashRange = .{ .root = b[0..32].*, .base = int(b, 32), .index = int(b, 36), .length = int(b, 40), .proof_layers = int(b, 44) };
    return if (r.valid()) r else error.ProtocolError;
}

/// Room for any message without its data.
pub const Header = struct {
    bytes: [64]u8 = undefined,
    len: usize = 5,

    pub fn slice(h: *const Header) []const u8 {
        return h.bytes[0..h.len];
    }
    fn put(h: *Header, n: u32) void {
        std.mem.writeInt(u32, h.bytes[h.len..][0..4], n, .big);
        h.len += 4;
    }
    fn finish(h: *Header, id: u8, data: usize) Header {
        std.mem.writeInt(u32, h.bytes[0..4], @intCast(h.len - 4 + data), .big);
        h.bytes[4] = id;
        return h.*;
    }
};

/// A message's bytes. Its data, for those that have any, comes after them.
pub fn encode(m: Message) Header {
    var h: Header = .{};
    var data: usize = 0;
    const id: u8 = switch (m) {
        .keep_alive => {
            h.len = 4;
            h.bytes[0..4].* = @splat(0);
            return h;
        },
        .choke => 0,
        .unchoke => 1,
        .interested => 2,
        .not_interested => 3,
        .have_all => 14,
        .have_none => 15,
        inline .have, .suggest, .allowed_fast => |n, tag| id: {
            h.put(n);
            break :id switch (tag) {
                .have => 4,
                .suggest => 13,
                else => 17,
            };
        },
        .bitfield => |b| id: {
            data = b.len;
            break :id 5;
        },
        inline .request, .cancel, .reject => |b, tag| id: {
            h.put(b.piece);
            h.put(b.begin);
            h.put(b.length);
            break :id switch (tag) {
                .request => 6,
                .cancel => 8,
                else => 16,
            };
        },
        .piece => |p| id: {
            h.put(p.piece);
            h.put(p.begin);
            data = p.data.len;
            break :id 7;
        },
        .port => |p| id: {
            std.mem.writeInt(u16, h.bytes[5..7], p, .big);
            h.len += 2;
            break :id 9;
        },
        .extended => |e| id: {
            h.bytes[5] = e.id;
            h.len += 1;
            data = e.payload.len;
            break :id 20;
        },
        .hash_request, .hash_reject => |r| id: {
            putRange(&h, r);
            break :id if (m == .hash_request) 21 else 23;
        },
        .hashes => |x| id: {
            putRange(&h, x.range);
            data = x.hashes.len;
            break :id 22;
        },
        .unknown => unreachable, // never sent
    };
    return h.finish(id, data);
}

fn putRange(h: *Header, r: HashRange) void {
    h.bytes[h.len..][0..32].* = r.root;
    h.len += 32;
    h.put(r.base);
    h.put(r.index);
    h.put(r.length);
    h.put(r.proof_layers);
}
