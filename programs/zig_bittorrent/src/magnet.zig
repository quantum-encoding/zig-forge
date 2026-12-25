//! Magnet links (BEP 9): the hash of a torrent and where to ask for the rest.

const std = @import("std");
const limits = @import("limits.zig");
const metainfo = @import("metainfo.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidMagnet, OutOfMemory };

pub const Magnet = struct {
    v1: ?[20]u8 = null,
    v2: ?[32]u8 = null,
    /// Any bytes: for display only, and only after checking.
    name: []const u8 = "",
    trackers: []const []const u8 = &.{},
    /// "host:port", unparsed.
    peers: []const []const u8 = &.{},
};

/// Results are in `arena`.
pub fn parse(arena: Allocator, link: []const u8) Error!Magnet {
    if (link.len > limits.max_magnet) return error.InvalidMagnet;
    const scheme = "magnet:?";
    if (link.len < scheme.len or !std.ascii.eqlIgnoreCase(link[0..scheme.len], scheme)) return error.InvalidMagnet;
    var m: Magnet = .{};
    var trackers: std.ArrayList([]const u8) = .empty;
    var peers: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, link[scheme.len..], '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const value = try unescape(arena, pair[eq + 1 ..]);
        // "xt.1" and the like number repeated parameters. "x.pe" is a name of its own.
        const key = if (std.mem.startsWith(u8, pair, "x.pe=")) "x.pe" else pair[0 .. std.mem.indexOfScalar(u8, pair[0..eq], '.') orelse eq];
        if (std.mem.eql(u8, key, "xt")) {
            try topic(&m, value);
        } else if (std.mem.eql(u8, key, "dn")) {
            m.name = value;
        } else if (std.mem.eql(u8, key, "tr")) {
            if (trackers.items.len == limits.max_trackers) return error.InvalidMagnet;
            try trackers.append(arena, metainfo.trackerUrl(value) catch return error.InvalidMagnet);
        } else if (std.mem.eql(u8, key, "x.pe")) {
            if (peers.items.len == limits.max_magnet_peers) return error.InvalidMagnet;
            try peers.append(arena, value);
        }
    }
    if (m.v1 == null and m.v2 == null) return error.InvalidMagnet;
    m.trackers = trackers.items;
    m.peers = peers.items;
    return m;
}

fn topic(m: *Magnet, xt: []const u8) error{InvalidMagnet}!void {
    if (std.mem.startsWith(u8, xt, "urn:btih:")) {
        const text = xt["urn:btih:".len..];
        if (m.v1 != null) return error.InvalidMagnet;
        var hash: [20]u8 = undefined;
        switch (text.len) {
            40 => _ = std.fmt.hexToBytes(&hash, text) catch return error.InvalidMagnet,
            32 => try base32(&hash, text),
            else => return error.InvalidMagnet,
        }
        m.v1 = hash;
    } else if (std.mem.startsWith(u8, xt, "urn:btmh:")) {
        // A multihash: 0x12 for SHA-256, 0x20 for its length.
        const text = xt["urn:btmh:".len..];
        if (m.v2 != null or text.len != 68 or !std.mem.eql(u8, text[0..4], "1220")) return error.InvalidMagnet;
        var hash: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&hash, text[4..]) catch return error.InvalidMagnet;
        m.v2 = hash;
    }
}

fn base32(out: *[20]u8, text: []const u8) error{InvalidMagnet}!void {
    var bits: u16 = 0;
    var have: u4 = 0;
    var n: usize = 0;
    for (text) |c| {
        const digit: u5 = @intCast(switch (c) {
            'A'...'Z' => c - 'A',
            'a'...'z' => c - 'a',
            '2'...'7' => c - '2' + 26,
            else => return error.InvalidMagnet,
        });
        bits = bits << 5 | digit;
        have += 5;
        if (have >= 8) {
            have -= 8;
            out[n] = @truncate(bits >> have);
            n += 1;
        }
    }
}

fn unescape(arena: Allocator, text: []const u8) Error![]const u8 {
    if (std.mem.indexOfAny(u8, text, "%+") == null) return text;
    const out = try arena.alloc(u8, text.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        if (text[i] == '%') {
            if (text.len - i < 3) return error.InvalidMagnet;
            var byte: [1]u8 = undefined;
            _ = std.fmt.hexToBytes(&byte, text[i + 1 ..][0..2]) catch return error.InvalidMagnet;
            out[n] = byte[0];
            i += 3;
        } else {
            out[n] = if (text[i] == '+') ' ' else text[i];
            i += 1;
        }
    }
    return out[0..n];
}

/// The link of a torrent, with its trackers.
pub fn write(w: *std.Io.Writer, m: *const metainfo.Metainfo) std.Io.Writer.Error!void {
    try w.writeAll("magnet:?");
    var separator: []const u8 = "";
    if (m.v1) |h| {
        try w.print("xt=urn:btih:{x}", .{&h});
        separator = "&";
    }
    if (m.v2) |h| try w.print("{s}xt=urn:btmh:1220{x}", .{ separator, &h });
    try w.writeAll("&dn=");
    try escape(w, m.name);
    for (m.trackers) |tier| for (tier) |t| {
        try w.writeAll("&tr=");
        try escape(w, t);
    };
}

/// Percent-encoding of everything but RFC 3986's unreserved characters; trackers want it too.
pub fn escape(w: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    for (bytes) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => try w.writeByte(c),
        else => try w.print("%{X:0>2}", .{c}),
    };
}
