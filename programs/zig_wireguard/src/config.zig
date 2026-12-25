//! wg-quick style configuration files. Strict on purpose: a key this program does not act on is
//! an error with its line, never skipped, because a skipped `PostUp` may be the firewall rule
//! somebody relies on.

const std = @import("std");
const wire = @import("wire.zig");
const Prefix = @import("allowed_ips.zig").Prefix;
const Ip = wire.Ip;

pub const max_file = 1 << 20;
pub const max_peers = 4096;
pub const max_prefixes = 65536;

pub const Table = enum { auto, off };

pub const Peer = struct {
    public_key: [32]u8,
    preshared_key: [32]u8 = @splat(0),
    endpoint: ?wire.Endpoint = null,
    persistent_keepalive: u16 = 0,
    allowed_ips: []const Prefix = &.{},
};

pub const Config = struct {
    private_key: [32]u8,
    listen_port: u16 = 0,
    fwmark: u32 = 0,
    mtu: ?u16 = null,
    table: Table = .auto,
    addresses: []const Prefix = &.{},
    peers: []const Peer = &.{},
};

pub const Error = error{
    OutOfMemory,
    FileTooLarge,
    UnknownSection,
    UnknownKey,
    /// Known to wg-quick, not done here: DNS, PreUp, PostUp, PreDown, PostDown, SaveConfig,
    /// a numeric Table.
    UnsupportedKey,
    KeyOutsideSection,
    MissingValue,
    DuplicateSection,
    DuplicateKey,
    DuplicatePeer,
    MissingPrivateKey,
    MissingPublicKey,
    InvalidKey,
    InvalidPort,
    InvalidNumber,
    InvalidAddress,
    /// Endpoints are numeric: `192.0.2.1:51820` or `[2001:db8::1]:51820`. No name lookup.
    InvalidEndpoint,
    TooManyPeers,
    TooManyPrefixes,
};

/// Where parsing stopped, for the message.
pub const Diagnostic = struct { line: usize = 0 };

const Key = enum {
    PrivateKey,
    ListenPort,
    FwMark,
    Address,
    MTU,
    Table,
    PublicKey,
    PresharedKey,
    AllowedIPs,
    Endpoint,
    PersistentKeepalive,

    fn inInterface(k: Key) bool {
        return @backingInt(k) <= @backingInt(Key.Table);
    }

    fn repeats(k: Key) bool {
        return k == .Address or k == .AllowedIPs;
    }
};

const unsupported = [_][]const u8{ "DNS", "PreUp", "PostUp", "PreDown", "PostDown", "SaveConfig" };

const PeerDraft = struct {
    peer: Peer = .{ .public_key = @splat(0) },
    seen: std.EnumSet(Key) = .empty,
    prefixes: std.ArrayList(Prefix) = .empty,
};

/// `arena` keeps everything the result points to.
pub fn parse(arena: std.mem.Allocator, text: []const u8, diagnostic: *Diagnostic) Error!Config {
    if (text.len > max_file) return error.FileTooLarge;
    var config: Config = .{ .private_key = @splat(0) };
    var seen: std.EnumSet(Key) = .empty;
    var addresses: std.ArrayList(Prefix) = .empty;
    var peers: std.ArrayList(Peer) = .empty;
    var keys: std.AutoHashMapUnmanaged([32]u8, void) = .empty;
    var draft: ?PeerDraft = null;
    var section: enum { none, interface, peer } = .none;
    var had_interface = false;
    var prefixes_left: usize = max_prefixes;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        diagnostic.line += 1;
        const no_comment = raw[0 .. std.mem.findScalar(u8, raw, '#') orelse raw.len];
        const line = trim(no_comment);
        if (line.len == 0) continue;
        if (line[0] == '[') {
            if (draft) |*d| try finish(arena, d, &peers, &keys);
            draft = null;
            if (std.ascii.eqlIgnoreCase(line, "[Interface]")) {
                if (had_interface) return error.DuplicateSection;
                had_interface = true;
                section = .interface;
            } else if (std.ascii.eqlIgnoreCase(line, "[Peer]")) {
                if (peers.items.len >= max_peers) return error.TooManyPeers;
                draft = .{};
                section = .peer;
            } else return error.UnknownSection;
            continue;
        }
        const eq = std.mem.findScalar(u8, line, '=') orelse return error.MissingValue;
        const name = trim(line[0..eq]);
        const value = trim(line[eq + 1 ..]);
        for (unsupported) |u| if (std.ascii.eqlIgnoreCase(name, u)) return error.UnsupportedKey;
        const key = for (std.enums.values(Key)) |k| {
            if (std.ascii.eqlIgnoreCase(name, @tagName(k))) break k;
        } else return error.UnknownKey;
        if (section == .none) return error.KeyOutsideSection;
        if (key.inInterface() != (section == .interface)) return error.UnknownKey;
        if (value.len == 0) return error.MissingValue;
        const marks = if (draft) |*d| &d.seen else &seen;
        if (marks.contains(key) and !key.repeats()) return error.DuplicateKey;
        marks.insert(key);

        if (draft) |*d| switch (key) {
            .PublicKey => d.peer.public_key = try parseKey(value),
            .PresharedKey => d.peer.preshared_key = try parseKey(value),
            .AllowedIPs => try parsePrefixes(arena, value, &d.prefixes, &prefixes_left),
            .Endpoint => d.peer.endpoint = try parseEndpoint(value),
            .PersistentKeepalive => d.peer.persistent_keepalive = if (isOff(value)) 0 else try number(u16, value, 10),
            else => return error.UnknownKey,
        } else switch (key) {
            .PrivateKey => config.private_key = try parseKey(value),
            .ListenPort => config.listen_port = number(u16, value, 10) catch return error.InvalidPort,
            .FwMark => config.fwmark = if (isOff(value)) 0 else if (std.mem.startsWith(u8, value, "0x"))
                try number(u32, value[2..], 16)
            else
                try number(u32, value, 10),
            .Address => try parsePrefixes(arena, value, &addresses, &prefixes_left),
            .MTU => {
                // 1280 is the least IPv6 allows; the most leaves room for the overhead.
                const mtu = try number(u16, value, 10);
                if (mtu < 576 or mtu > 65535 - 80) return error.InvalidNumber;
                config.mtu = mtu;
            },
            .Table => config.table = if (isOff(value)) .off else if (std.ascii.eqlIgnoreCase(value, "auto")) .auto else return error.UnsupportedKey,
            else => return error.UnknownKey,
        }
    }
    if (draft) |*d| try finish(arena, d, &peers, &keys);
    if (!seen.contains(.PrivateKey)) return error.MissingPrivateKey;
    config.addresses = addresses.items;
    config.peers = peers.items;
    return config;
}

fn finish(arena: std.mem.Allocator, d: *PeerDraft, peers: *std.ArrayList(Peer), keys: *std.AutoHashMapUnmanaged([32]u8, void)) Error!void {
    if (!d.seen.contains(.PublicKey)) return error.MissingPublicKey;
    if ((try keys.getOrPut(arena, d.peer.public_key)).found_existing) return error.DuplicatePeer;
    d.peer.allowed_ips = d.prefixes.items;
    try peers.append(arena, d.peer);
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\x0b\x0c");
}

fn isOff(value: []const u8) bool {
    return std.ascii.eqlIgnoreCase(value, "off");
}

/// Digits only: std.fmt would also take signs and underscores.
fn number(comptime T: type, s: []const u8, base: u8) error{InvalidNumber}!T {
    if (s.len == 0 or s.len > 20) return error.InvalidNumber;
    for (s) |c| _ = std.fmt.charToDigit(c, base) catch return error.InvalidNumber;
    return std.fmt.parseInt(T, s, base) catch return error.InvalidNumber;
}

pub fn parseKey(s: []const u8) error{InvalidKey}![32]u8 {
    var out: [32]u8 = undefined;
    const decoder = std.base64.standard.Decoder;
    if (s.len != 44) return error.InvalidKey;
    if ((decoder.calcSizeForSlice(s) catch return error.InvalidKey) != 32) return error.InvalidKey;
    decoder.decode(&out, s) catch return error.InvalidKey;
    return out;
}

pub fn formatKey(key: *const [32]u8) [44]u8 {
    var out: [44]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, key);
    return out;
}

fn parsePrefixes(arena: std.mem.Allocator, value: []const u8, list: *std.ArrayList(Prefix), left: *usize) Error!void {
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |part| {
        if (left.* == 0) return error.TooManyPrefixes;
        left.* -= 1;
        try list.append(arena, try parsePrefix(trim(part)));
    }
}

/// `address` or `address/length`; without a length it is that one address.
pub fn parsePrefix(s: []const u8) error{InvalidAddress}!Prefix {
    const slash = std.mem.findScalar(u8, s, '/');
    const ip = parseIp(s[0 .. slash orelse s.len]) orelse return error.InvalidAddress;
    const max = Prefix.maxBits(ip);
    const cidr = if (slash) |i| number(u8, s[i + 1 ..], 10) catch return error.InvalidAddress else max;
    if (cidr > max) return error.InvalidAddress;
    return .{ .ip = ip, .cidr = cidr };
}

pub fn parseEndpoint(s: []const u8) error{InvalidEndpoint}!wire.Endpoint {
    const colon = std.mem.findScalarLast(u8, s, ':') orelse return error.InvalidEndpoint;
    const port = number(u16, s[colon + 1 ..], 10) catch return error.InvalidEndpoint;
    const host = s[0..colon];
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
        const ip = parseIp6(host[1 .. host.len - 1]) orelse return error.InvalidEndpoint;
        return .{ .v6 = .{ .addr = ip, .port = port } };
    }
    return .{ .v4 = .{ .addr = parseIp4(host) orelse return error.InvalidEndpoint, .port = port } };
}

pub fn parseIp(s: []const u8) ?Ip {
    if (std.mem.findScalar(u8, s, ':') != null) return .{ .v6 = parseIp6(s) orelse return null };
    return .{ .v4 = parseIp4(s) orelse return null };
}

/// Four decimal numbers without leading zeros, as inet_pton takes them.
fn parseIp4(s: []const u8) ?[4]u8 {
    if (s.len > 15) return null;
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    for (&out) |*b| {
        const part = it.next() orelse return null;
        if (part.len == 0 or part.len > 3 or (part.len > 1 and part[0] == '0')) return null;
        b.* = number(u8, part, 10) catch return null;
    }
    return if (it.next() == null) out else null;
}

/// RFC 4291 section 2.2, all three text forms. No scope.
fn parseIp6(s: []const u8) ?[16]u8 {
    if (s.len < 2 or s.len > 45) return null;
    var out: [16]u8 = @splat(0);
    // Bytes before `::` fill from the front, those after it from the back.
    const gap = std.mem.find(u8, s, "::");
    const head = s[0 .. gap orelse s.len];
    const head_len = groups(head, gap == null, out[0..]) orelse return null;
    const at = gap orelse return if (head_len == 16) out else null;
    var tail: [16]u8 = undefined;
    const tail_len = groups(s[at + 2 ..], true, &tail) orelse return null;
    // `::` stands for at least one group.
    if (head_len + tail_len > 14) return null;
    @memcpy(out[16 - tail_len ..], tail[0..tail_len]);
    return out;
}

/// Colon-separated groups, the last of which may be an IPv4 address when `last`. Returns the
/// number of bytes, or null.
fn groups(s: []const u8, last: bool, out: *[16]u8) ?usize {
    if (s.len == 0) return 0;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, s, ':');
    while (it.next()) |g| {
        if (last and it.peek() == null and std.mem.findScalar(u8, g, '.') != null) {
            if (n > 12) return null;
            out[n..][0..4].* = parseIp4(g) orelse return null;
            return n + 4;
        }
        if (g.len == 0 or g.len > 4 or n > 14) return null;
        std.mem.writeInt(u16, out[n..][0..2], number(u16, g, 16) catch return null, .big);
        n += 2;
    }
    return n;
}

// ---- output, in the form of `wg showconf` ----

pub fn writeIp(w: *std.Io.Writer, ip: Ip) std.Io.Writer.Error!void {
    switch (ip) {
        .v4 => |a| try w.print("{d}.{d}.{d}.{d}", .{ a[0], a[1], a[2], a[3] }),
        // Uncompressed: valid, and there is only one way to write it.
        .v6 => |a| for (0..8) |i| {
            if (i > 0) try w.writeByte(':');
            try w.print("{x}", .{std.mem.readInt(u16, a[i * 2 ..][0..2], .big)});
        },
    }
}

pub fn writeEndpoint(w: *std.Io.Writer, e: wire.Endpoint) std.Io.Writer.Error!void {
    switch (e) {
        .v4 => |v| {
            try writeIp(w, .{ .v4 = v.addr });
            try w.print(":{d}", .{v.port});
        },
        .v6 => |v| {
            try w.writeByte('[');
            try writeIp(w, .{ .v6 = v.addr });
            try w.print("]:{d}", .{v.port});
        },
    }
}

/// Includes the private and preshared keys, as `wg showconf` does.
pub fn write(w: *std.Io.Writer, c: *const Config) std.Io.Writer.Error!void {
    try w.writeAll("[Interface]\n");
    if (c.listen_port != 0) try w.print("ListenPort = {d}\n", .{c.listen_port});
    if (c.fwmark != 0) try w.print("FwMark = 0x{x}\n", .{c.fwmark});
    try w.print("PrivateKey = {s}\n", .{&formatKey(&c.private_key)});
    for (c.peers) |*p| {
        try w.print("\n[Peer]\nPublicKey = {s}\n", .{&formatKey(&p.public_key)});
        if (!std.mem.allEqual(u8, &p.preshared_key, 0)) try w.print("PresharedKey = {s}\n", .{&formatKey(&p.preshared_key)});
        if (p.allowed_ips.len > 0) try w.writeAll("AllowedIPs = ");
        for (p.allowed_ips, 0..) |a, i| {
            if (i > 0) try w.writeAll(", ");
            try writeIp(w, a.ip);
            try w.print("/{d}", .{a.cidr});
        }
        if (p.allowed_ips.len > 0) try w.writeByte('\n');
        if (p.endpoint) |e| {
            try w.writeAll("Endpoint = ");
            try writeEndpoint(w, e);
            try w.writeByte('\n');
        }
        if (p.persistent_keepalive != 0) try w.print("PersistentKeepalive = {d}\n", .{p.persistent_keepalive});
    }
}
