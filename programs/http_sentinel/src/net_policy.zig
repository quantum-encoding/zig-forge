// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Destination classification for outbound requests (SSRF defence).
//!
//! An address is refused when the IANA IPv4 / IPv6 Special-Purpose Address
//! Registries (created by RFC 6890) mark its block as not globally reachable,
//! plus a few blocks that are never valid HTTP destinations (multicast,
//! reserved, deprecated transition prefixes). Transition prefixes that embed
//! an IPv4 address (IPv4-mapped, IPv4-compatible, NAT64, 6to4) are judged by
//! the embedded address, so `::ffff:127.0.0.1` is loopback.
//!
//! Host strings are read the way a resolver would read them: every numeric
//! IPv4 form of the WHATWG URL Standard IPv4 parser (`127.1`, `0x7f.1`,
//! `0177.0.0.1`, `2130706433`), bracketed IPv6 with an optional zone, a
//! trailing root dot, percent-encoding and ASCII case.

const std = @import("std");
const IpAddress = std.Io.net.IpAddress;
const HostName = std.Io.net.HostName;

/// Which destinations a client may connect to.
pub const AddressPolicy = enum {
    /// The first request goes wherever the caller pointed it. A redirect may
    /// not move the request into a special-purpose address unless the first
    /// request already targeted one.
    default,
    /// Every hop, the first included, must resolve only to globally reachable
    /// addresses. The connection is made to the address that was checked, so
    /// a second DNS answer cannot swap it (DNS rebinding).
    public_only,
};

/// An IP literal read out of a URL host.
pub const Literal = union(enum) {
    ip4: [4]u8,
    ip6: [16]u8,
};

// ---------------------------------------------------------------------------
// Address classification
// ---------------------------------------------------------------------------

const Block4 = struct { net: [4]u8, len: u6 };
const Block6 = struct { net: [16]u8, len: u8 };

/// IPv4 blocks that are not globally reachable or never a unicast HTTP peer.
const blocked4 = [_]Block4{
    .{ .net = .{ 0, 0, 0, 0 }, .len = 8 }, // RFC 791 "this network"
    .{ .net = .{ 10, 0, 0, 0 }, .len = 8 }, // RFC 1918
    .{ .net = .{ 100, 64, 0, 0 }, .len = 10 }, // RFC 6598 shared address space
    .{ .net = .{ 127, 0, 0, 0 }, .len = 8 }, // RFC 1122 loopback
    .{ .net = .{ 169, 254, 0, 0 }, .len = 16 }, // RFC 3927 link-local
    .{ .net = .{ 172, 16, 0, 0 }, .len = 12 }, // RFC 1918
    .{ .net = .{ 192, 0, 0, 0 }, .len = 24 }, // RFC 6890 IETF protocol assignments
    .{ .net = .{ 192, 0, 2, 0 }, .len = 24 }, // RFC 5737 TEST-NET-1
    .{ .net = .{ 192, 88, 99, 0 }, .len = 24 }, // RFC 7526 deprecated 6to4 relay anycast
    .{ .net = .{ 192, 168, 0, 0 }, .len = 16 }, // RFC 1918
    .{ .net = .{ 198, 18, 0, 0 }, .len = 15 }, // RFC 2544 benchmarking
    .{ .net = .{ 198, 51, 100, 0 }, .len = 24 }, // RFC 5737 TEST-NET-2
    .{ .net = .{ 203, 0, 113, 0 }, .len = 24 }, // RFC 5737 TEST-NET-3
    .{ .net = .{ 224, 0, 0, 0 }, .len = 4 }, // RFC 5771 multicast
    .{ .net = .{ 240, 0, 0, 0 }, .len = 4 }, // RFC 1112 reserved, includes 255.255.255.255
};

fn hex16(comptime s: []const u8) [16]u8 {
    @setEvalBranchQuota(10_000);
    var out: [16]u8 = @splat(0);
    var i: usize = 0;
    var o: usize = 0;
    while (i < s.len) : (i += 2) {
        out[o] = std.fmt.parseInt(u8, s[i .. i + 2], 16) catch @compileError("bad hex: " ++ s);
        o += 1;
    }
    return out;
}

/// Blocks inside the IPv6 global unicast range 2000::/3 that are not globally
/// reachable or never a unicast HTTP peer. Everything outside 2000::/3 is
/// refused outright (see `isSpecialPurpose6`).
const blocked6 = [_]Block6{
    .{ .net = hex16("20010000000000000000000000000000"), .len = 23 }, // RFC 2928 IETF protocol assignments, incl. Teredo
    .{ .net = hex16("20010db8000000000000000000000000"), .len = 32 }, // RFC 3849 documentation
    .{ .net = hex16("20020000000000000000000000000000"), .len = 16 }, // RFC 3056 6to4, deprecated relays (RFC 7526)
    .{ .net = hex16("3fff0000000000000000000000000000"), .len = 20 }, // RFC 9637 documentation
};

fn prefixMatches(addr: []const u8, net: []const u8, len: usize) bool {
    const full = len / 8;
    if (!std.mem.eql(u8, addr[0..full], net[0..full])) return false;
    const rem: u3 = @intCast(len % 8);
    if (rem == 0) return true;
    const mask: u8 = @as(u8, 0xff) << @intCast(8 - @as(u4, rem));
    return (addr[full] & mask) == (net[full] & mask);
}

/// True when the IPv4 address is in a block that is not globally reachable.
pub fn isSpecialPurpose4(a: [4]u8) bool {
    for (blocked4) |b| {
        if (prefixMatches(&a, &b.net, b.len)) return true;
    }
    return false;
}

/// True when the IPv6 address is not a globally reachable unicast address.
/// IPv4-mapped and NAT64 addresses are judged by the IPv4 address they carry.
pub fn isSpecialPurpose6(a: [16]u8) bool {
    const zero10: [10]u8 = @splat(0);
    // ::ffff:0:0/96 IPv4-mapped (RFC 4291 §2.5.5.2)
    if (std.mem.eql(u8, a[0..10], &zero10) and a[10] == 0xff and a[11] == 0xff)
        return isSpecialPurpose4(a[12..16].*);
    // 64:ff9b::/96 well-known NAT64 prefix (RFC 6052)
    if (std.mem.eql(u8, a[0..12], &[_]u8{ 0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 }))
        return isSpecialPurpose4(a[12..16].*);
    // Only 2000::/3 is global unicast (RFC 4291 §2.4, IANA IPv6 Address
    // Space). Outside it: ::/128, ::1, deprecated IPv4-compatible ::/96,
    // 64:ff9b:1::/48, 100::/64, 100:0:0:1::/64, 5f00::/16, fc00::/7,
    // fe80::/10, fec0::/10, ff00::/8 and unassigned space.
    if ((a[0] & 0xe0) != 0x20) return true;
    for (blocked6) |b| {
        if (prefixMatches(&a, &b.net, b.len)) return true;
    }
    return false;
}

pub fn isSpecialPurpose(addr: IpAddress) bool {
    return switch (addr) {
        .ip4 => |a| isSpecialPurpose4(a.bytes),
        .ip6 => |a| isSpecialPurpose6(a.bytes),
    };
}

pub fn isSpecialPurposeLiteral(lit: Literal) bool {
    return switch (lit) {
        .ip4 => |a| isSpecialPurpose4(a),
        .ip6 => |a| isSpecialPurpose6(a),
    };
}

// ---------------------------------------------------------------------------
// Host strings
// ---------------------------------------------------------------------------

/// Parse one WHATWG URL "IPv4 number": decimal, `0x`/`0X` hex, or octal with
/// a leading zero. An empty hex part (`0x`) is zero, as the standard says.
fn parseIp4Number(part: []const u8) ?u64 {
    if (part.len == 0) return null;
    var digits = part;
    var radix: u8 = 10;
    if (digits.len >= 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) {
        digits = digits[2..];
        radix = 16;
        if (digits.len == 0) return 0;
    } else if (digits.len >= 2 and digits[0] == '0') {
        digits = digits[1..];
        radix = 8;
    }
    var value: u64 = 0;
    for (digits) |c| {
        const d = std.fmt.charToDigit(c, radix) catch return null;
        value = std.math.mul(u64, value, radix) catch return null;
        value = std.math.add(u64, value, d) catch return null;
        if (value > 0xffff_ffff) return null;
    }
    return value;
}

/// The WHATWG URL Standard IPv4 parser: one to four dot-separated numbers,
/// the last one filling the remaining bytes. A single trailing dot is allowed.
pub fn parseIp4Whatwg(host: []const u8) ?[4]u8 {
    var text = host;
    if (text.len > 0 and text[text.len - 1] == '.') text = text[0 .. text.len - 1];
    if (text.len == 0) return null;

    var parts: [4]u64 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, '.');
    while (it.next()) |part| {
        if (count == 4) return null;
        parts[count] = parseIp4Number(part) orelse return null;
        count += 1;
    }
    for (parts[0 .. count - 1]) |p| if (p > 255) return null;
    const last_limit: u64 = @as(u64, 1) << @intCast(8 * (5 - count));
    if (parts[count - 1] >= last_limit) return null;

    var value: u32 = @intCast(parts[count - 1]);
    for (parts[0 .. count - 1], 0..) |p, i| {
        value |= @as(u32, @intCast(p)) << @intCast(8 * (3 - i));
    }
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, value, .big);
    return out;
}

/// Read an IP literal out of a URL host: IPv4 in any WHATWG form, or IPv6 in
/// brackets (or bare) with an optional `%zone`.
pub fn parseHostLiteral(host: []const u8) ?Literal {
    var text = host;
    if (text.len >= 2 and text[0] == '[' and text[text.len - 1] == ']') text = text[1 .. text.len - 1];
    if (std.mem.indexOfScalar(u8, text, ':') != null) {
        if (std.mem.indexOfScalar(u8, text, '%')) |zone| text = text[0..zone];
        const a = std.Io.net.Ip6Address.parse(text, 0) catch return null;
        return .{ .ip6 = a.bytes };
    }
    if (parseIp4Whatwg(text)) |a| return .{ .ip4 = a };
    return null;
}

/// Names that only ever resolve inside the caller's own network.
fn isLocalName(name: []const u8) bool {
    const exact = [_][]const u8{ "localhost", "metadata.google.internal", "metadata" };
    for (exact) |e| if (std.ascii.eqlIgnoreCase(name, e)) return true;
    // RFC 6761 §6.3 .localhost, RFC 6762 .local (mDNS), RFC 8375 .home.arpa,
    // ICANN-reserved private-use .internal.
    const suffixes = [_][]const u8{ ".localhost", ".local", ".home.arpa", ".internal" };
    for (suffixes) |s| if (std.ascii.endsWithIgnoreCase(name, s)) return true;
    // A single-label name is completed by the resolver's search list, so it
    // lands on whatever the local network calls it.
    return std.mem.indexOfScalar(u8, name, '.') == null;
}

/// Percent-decode a host into `buf`. Returns null on malformed escapes or
/// overflow.
fn decodeHost(raw: std.Uri.Component, buf: []u8) ?[]const u8 {
    return switch (raw) {
        .raw => |s| if (s.len <= buf.len) blk: {
            @memcpy(buf[0..s.len], s);
            break :blk buf[0..s.len];
        } else null,
        .percent_encoded => |s| blk: {
            var o: usize = 0;
            var i: usize = 0;
            while (i < s.len) : (o += 1) {
                if (o >= buf.len) return null;
                if (s[i] == '%') {
                    if (i + 3 > s.len) return null;
                    buf[o] = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return null;
                    i += 3;
                } else {
                    buf[o] = s[i];
                    i += 1;
                }
            }
            break :blk buf[0..o];
        },
    };
}

/// String-level SSRF check, no DNS: true when `url` is not an http(s) URL,
/// has no host, or names a special-purpose IP literal or a local-only name.
/// A name that passes here can still resolve to a private address; the
/// client's `public_only` policy resolves and checks every address.
pub fn isPrivateRedirect(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return true;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    const component = uri.host orelse return true;
    var buf: [256]u8 = undefined;
    var host = decodeHost(component, &buf) orelse return true;
    if (host.len == 0) return true;
    if (parseHostLiteral(host)) |lit| return isSpecialPurposeLiteral(lit);
    // A bracketed host that is not an IPv6 literal is malformed.
    if (host[0] == '[') return true;
    while (host.len > 0 and host[host.len - 1] == '.') host = host[0 .. host.len - 1];
    if (host.len == 0) return true;
    return isLocalName(host);
}

// ---------------------------------------------------------------------------
// Resolution
// ---------------------------------------------------------------------------

pub const ResolveError = error{SsrfBlocked} || HostName.LookupError || std.Io.QueueClosedError;

/// Resolve `host` and return the address to connect to, refusing the host
/// when any address it resolves to is special-purpose. Checking every answer,
/// not just the one used, keeps a name with one public and one private record
/// from being accepted on a lucky ordering.
pub fn resolveGlobal(io: std.Io, host: []const u8, port: u16) ResolveError!IpAddress {
    if (parseHostLiteral(host)) |lit| {
        if (isSpecialPurposeLiteral(lit)) return error.SsrfBlocked;
        return switch (lit) {
            .ip4 => |a| .{ .ip4 = .{ .bytes = a, .port = port } },
            .ip6 => |a| .{ .ip6 = .{ .bytes = a, .port = port } },
        };
    }
    var trimmed = host;
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '.') trimmed = trimmed[0 .. trimmed.len - 1];
    if (trimmed.len == 0 or isLocalName(trimmed)) return error.SsrfBlocked;

    const name = HostName.init(host) catch return error.UnknownHostName;
    var results: [32]HostName.LookupResult = undefined;
    var queue: std.Io.Queue(HostName.LookupResult) = .init(&results);
    try name.lookup(io, &queue, .{ .port = port });

    var addrs: [results.len]IpAddress = undefined;
    var n: usize = 0;
    while (queue.getOne(io)) |result| switch (result) {
        .address => |addr| {
            if (n < addrs.len) {
                addrs[n] = addr;
                n += 1;
            }
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Closed => {},
        else => |e| return e,
    }
    return pickGlobal(addrs[0..n]);
}

/// The address to connect to from a resolver's answers: the first one, and
/// only if none of them is special-purpose.
pub fn pickGlobal(addrs: []const IpAddress) error{ SsrfBlocked, NoAddressReturned }!IpAddress {
    if (addrs.len == 0) return error.NoAddressReturned;
    for (addrs) |addr| if (isSpecialPurpose(addr)) return error.SsrfBlocked;
    return addrs[0];
}

/// Format an address as the bare text `HostName.connect` parses back without
/// a DNS query: dotted quad, or IPv6 without brackets.
pub fn formatAddress(addr: IpAddress, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    switch (addr) {
        .ip4 => |a| try w.print("{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }),
        .ip6 => |a| {
            var i: usize = 0;
            while (i < 16) : (i += 2) {
                if (i != 0) try w.writeByte(':');
                try w.print("{x}", .{std.mem.readInt(u16, a.bytes[i..][0..2], .big)});
            }
        },
    }
    return w.buffered();
}
