//! Reads one IP packet, starting at its IP header. Every byte is hostile: a packet is
//! either understood completely, as far as the filter needs, or refused with a reason.
//!
//! Strictness matters more than coverage here. A header this parser reads differently from
//! the host behind it is a way past the rules, so anything ambiguous is refused.

const std = @import("std");
const t = @import("types.zig");

const Addr = t.Addr;
const Reason = t.Reason;
const be16 = t.be16;
const be32 = t.be32;

/// IPv6 extension headers in one packet. RFC 8200 section 4.1 lists seven in a full chain.
pub const max_extension_headers = 8;

pub const Flags = packed struct(u8) {
    fin: bool = false,
    syn: bool = false,
    rst: bool = false,
    psh: bool = false,
    ack: bool = false,
    urg: bool = false,
    ece: bool = false,
    cwr: bool = false,

    /// Combinations a real sender uses (RFC 9293 section 3.10.7): exactly one of SYN, FIN
    /// and RST at most, and ACK on everything except a first SYN or a RST.
    pub fn sane(f: Flags) bool {
        const kinds = @as(u8, @intFromBool(f.syn)) + @intFromBool(f.fin) + @intFromBool(f.rst);
        if (kinds > 1) return false;
        if (f.rst) return !f.urg;
        if (f.syn) return !(f.ack and f.urg);
        return f.ack;
    }
};

pub const Tcp = struct {
    seq: u32,
    ack: u32,
    flags: Flags,
    window: u16,
    /// Window scale option, on a SYN only.
    scale: ?u8,
    /// Payload bytes in this packet.
    len: u32,
};

pub const Icmp = struct {
    type: u8,
    code: u8,
    /// Identifier of a query; meaningless for other types.
    id: u16,
};

pub const L4 = union(enum) {
    tcp: Tcp,
    udp,
    icmp: Icmp,
    icmpv6: Icmp,
    /// Any other protocol; its header is not looked at.
    other,
    /// IPv6 "no next header".
    none,
    /// A later fragment: its first bytes are not a header.
    fragment,
};

pub const Fragment = struct {
    id: u32,
    /// Position and size in the reassembled payload, in bytes.
    offset: u32,
    len: u32,
    more: bool,
};

pub const Packet = struct {
    family: t.Family,
    src: Addr,
    dst: Addr,
    /// The upper-layer protocol. For a later IPv6 fragment, the fragment header's next header.
    protocol: u8,
    hop_limit: u8,
    sport: u16 = 0,
    dport: u16 = 0,
    l4: L4,
    /// The upper-layer header and what follows, trimmed to the length the IP header gives.
    payload: []const u8,
    /// Set for a real fragment, not for an IPv6 atomic one (RFC 6946).
    fragment: ?Fragment = null,
    /// There was an IPv6 Fragment header, atomic ones included.
    fragment_header: bool = false,
};

pub const Result = union(enum) { ok: Packet, bad: Reason };

pub const Options = struct {
    /// Off for packets whose transport checksum the network card has yet to fill in, or has
    /// already checked. The IPv4 header checksum is always verified.
    verify_checksum: bool = true,
};

pub fn parse(data: []const u8, options: Options) Result {
    if (data.len == 0) return .{ .bad = .truncated };
    return switch (data[0] >> 4) {
        4 => parse4(data, options),
        6 => parse6(data, options),
        else => .{ .bad = .not_ip },
    };
}

fn parse4(data: []const u8, options: Options) Result {
    if (data.len < 20) return .{ .bad = .truncated };
    const header_len: usize = @as(usize, data[0] & 0x0F) * 4;
    const total_len: usize = be16(data, 2);
    if (header_len < 20 or total_len < header_len) return .{ .bad = .bad_ip_header };
    if (data.len < total_len) return .{ .bad = .truncated };
    if (sum(data[0..header_len], 0) != 0xFFFF) return .{ .bad = .bad_ip_checksum };
    if (checkOptions(data[20..header_len])) |reason| return .{ .bad = reason };

    var p: Packet = .{
        .family = .v4,
        .src = .v4(data[12..16].*),
        .dst = .v4(data[16..20].*),
        .protocol = data[9],
        .hop_limit = data[8],
        .l4 = .other,
        .payload = data[header_len..total_len],
    };
    if (!p.src.mayBeSource() or !p.dst.mayBeDestination()) return .{ .bad = .bad_address };
    const field = be16(data, 6);
    const more = field & 0x2000 != 0;
    const offset: u32 = @as(u32, field & 0x1FFF) * 8;
    if (more or offset != 0) {
        p.fragment = checkFragment(be16(data, 4), offset, p.payload.len, more, header_len) orelse
            return .{ .bad = .fragment_bad };
    }
    return finish(p, options);
}

/// Null when the options are well formed and harmless.
fn checkOptions(opts: []const u8) ?Reason {
    var i: usize = 0;
    while (i < opts.len) {
        const kind = opts[i];
        if (kind == 0) return null; // end of list
        if (kind == 1) { // no operation
            i += 1;
            continue;
        }
        if (i + 1 >= opts.len) return .bad_ip_option;
        const len = opts[i + 1];
        if (len < 2 or len > opts.len - i) return .bad_ip_option;
        // Loose (131) and strict (137) source routing choose a path past the rules.
        if (kind == 131 or kind == 137) return .source_route;
        i += len;
    }
    return null;
}

/// `overhead` is what the reassembled packet carries besides the fragmented payload.
fn checkFragment(id: u32, offset: u32, len: usize, more: bool, overhead: usize) ?Fragment {
    if (len == 0) return null;
    if (more and len % 8 != 0) return null;
    if (overhead + offset + len > 65535) return null; // "ping of death"
    return .{ .id = id, .offset = offset, .len = @intCast(len), .more = more };
}

fn parse6(data: []const u8, options: Options) Result {
    if (data.len < 40) return .{ .bad = .truncated };
    const total_len = 40 + @as(usize, be16(data, 4));
    if (data.len < total_len) return .{ .bad = .truncated };
    var p: Packet = .{
        .family = .v6,
        .src = .v6(data[8..24].*),
        .dst = .v6(data[24..40].*),
        .protocol = data[6],
        .hop_limit = data[7],
        .l4 = .other,
        .payload = &.{},
    };
    if (!p.src.mayBeSource() or !p.dst.mayBeDestination()) return .{ .bad = .bad_address };
    const chain = walkExtensions(data[40..total_len], data[6], true);
    switch (chain) {
        .bad => |reason| return .{ .bad = reason },
        .ok => |c| {
            p.protocol = c.protocol;
            p.payload = data[40 + c.offset .. total_len];
            p.fragment = c.fragment;
            p.fragment_header = c.fragment_header;
            if (c.none) {
                p.l4 = .none;
                return .{ .ok = p };
            }
        },
    }
    return finish(p, options);
}

const Chain = union(enum) {
    ok: struct { protocol: u8, offset: usize, fragment: ?Fragment, fragment_header: bool = false, none: bool },
    bad: Reason,
};

/// Follow the extension headers in `body` to the upper-layer header. `strict` is off for the
/// packet quoted inside an ICMP error, whose tail is missing.
fn walkExtensions(body: []const u8, first: u8, strict: bool) Chain {
    var next = first;
    var at: usize = 0;
    var fragment: ?Fragment = null;
    var seen_fragment = false;
    var count: usize = 0;
    while (true) : (count += 1) {
        switch (next) {
            0, 43, 44, 51, 60 => {},
            59 => return .{ .ok = .{ .protocol = 59, .offset = at, .fragment = fragment, .fragment_header = seen_fragment, .none = true } },
            else => return .{ .ok = .{ .protocol = next, .offset = at, .fragment = fragment, .fragment_header = seen_fragment, .none = false } },
        }
        if (count == max_extension_headers) return .{ .bad = .bad_extension_header };
        if (body.len - at < 8) return .{ .bad = if (fragment != null) .fragment_header_split else .bad_extension_header };
        const this = next;
        next = body[at];
        var len: usize = 8;
        switch (this) {
            // Hop-by-hop options come first or not at all (RFC 8200 section 4.1).
            0 => {
                if (count != 0) return .{ .bad = .bad_extension_header };
                len = (@as(usize, body[at + 1]) + 1) * 8;
            },
            60 => len = (@as(usize, body[at + 1]) + 1) * 8,
            43 => {
                len = (@as(usize, body[at + 1]) + 1) * 8;
                // With segments left the packet is not yet at its destination, so neither the
                // address nor the checksum describe where it is going (RFC 5095, RFC 8200 4.4).
                if (body[at + 3] != 0) return .{ .bad = .source_route };
            },
            51 => {
                len = (@as(usize, body[at + 1]) + 2) * 4;
                if (len % 8 != 0) return .{ .bad = .bad_extension_header };
            },
            44 => {
                if (seen_fragment) return .{ .bad = .bad_extension_header };
                seen_fragment = true;
                const field = be16(body, at + 2);
                const more = field & 1 != 0;
                const offset: u32 = field & 0xFFF8;
                if (more or offset != 0) {
                    const rest = body.len - at - 8;
                    if (strict) {
                        fragment = checkFragment(be32(body, at + 4), offset, rest, more, at) orelse
                            return .{ .bad = .fragment_bad };
                    } else {
                        fragment = .{ .id = be32(body, at + 4), .offset = offset, .len = @intCast(@min(rest, 65535)), .more = more };
                    }
                    if (offset != 0) return .{ .ok = .{ .protocol = next, .offset = at + 8, .fragment = fragment, .fragment_header = true, .none = false } };
                }
            },
            else => unreachable,
        }
        if (len > body.len - at) return .{ .bad = if (fragment != null) .fragment_header_split else .bad_extension_header };
        at += len;
    }
}

/// The upper-layer header, once the IP layer is understood.
fn finish(packet: Packet, options: Options) Result {
    var p = packet;
    const body = p.payload;
    const whole = p.fragment == null;
    if (p.fragment) |f| if (f.offset != 0) {
        p.l4 = .fragment;
        return .{ .ok = p };
    };
    // RFC 1858, RFC 7112: a first fragment without the whole header hides the ports.
    const short: Result = .{ .bad = if (whole) .bad_l4_header else .fragment_header_split };
    // The checksum of a fragmented payload spans packets, so the receiving host checks it.
    const verify = options.verify_checksum and whole;

    switch (p.protocol) {
        t.proto.tcp => {
            if (body.len < 20) return short;
            const header_len: usize = @as(usize, body[12] >> 4) * 4;
            if (header_len < 20) return .{ .bad = .bad_l4_header };
            if (header_len > body.len) return short;
            if (verify and transportSum(&p, body) != 0xFFFF) return .{ .bad = .bad_l4_checksum };
            const flags: Flags = @bitCast(body[13]);
            if (!flags.sane()) return .{ .bad = .bad_tcp_flags };
            p.sport = be16(body, 0);
            p.dport = be16(body, 2);
            p.l4 = .{ .tcp = .{
                .seq = be32(body, 4),
                .ack = be32(body, 8),
                .flags = flags,
                .window = be16(body, 14),
                .scale = if (flags.syn) windowScale(body[20..header_len]) else null,
                .len = @intCast(body.len - header_len),
            } };
        },
        t.proto.udp => {
            if (body.len < 8) return short;
            const len: usize = be16(body, 4);
            if (len < 8 or (whole and len > body.len)) return .{ .bad = .bad_l4_header };
            const checksum = be16(body, 6);
            // Optional over IPv4 (RFC 768), required over IPv6 (RFC 8200 section 8.1).
            if (checksum == 0) {
                if (p.family == .v6) return .{ .bad = .bad_l4_checksum };
            } else if (verify and transportSum(&p, body[0..len]) != 0xFFFF) {
                return .{ .bad = .bad_l4_checksum };
            }
            p.sport = be16(body, 0);
            p.dport = be16(body, 2);
            p.l4 = .udp;
        },
        t.proto.icmp => {
            if (p.family == .v6) return .{ .bad = .bad_l4_header };
            if (body.len < 8) return short;
            if (verify and sum(body, 0) != 0xFFFF) return .{ .bad = .bad_l4_checksum };
            p.l4 = .{ .icmp = .{ .type = body[0], .code = body[1], .id = be16(body, 4) } };
        },
        t.proto.icmpv6 => {
            if (p.family == .v4) return .{ .bad = .bad_l4_header };
            if (body.len < 8) return short;
            if (verify and transportSum(&p, body) != 0xFFFF) return .{ .bad = .bad_l4_checksum };
            p.l4 = .{ .icmpv6 = .{ .type = body[0], .code = body[1], .id = be16(body, 4) } };
        },
        else => p.l4 = .other,
    }
    return .{ .ok = p };
}

/// RFC 7323 section 2: the shift is at most 14; larger values mean 14.
fn windowScale(opts: []const u8) ?u8 {
    var i: usize = 0;
    while (i < opts.len) {
        switch (opts[i]) {
            0 => return null,
            1 => i += 1,
            else => {
                if (i + 1 >= opts.len) return null;
                const len = opts[i + 1];
                if (len < 2 or len > opts.len - i) return null;
                if (opts[i] == 3 and len == 3) return @min(opts[i + 2], 14);
                i += len;
            },
        }
    }
    return null;
}

/// What an ICMP error says about the packet that caused it: enough to find its connection.
pub const Quoted = struct {
    src: Addr,
    dst: Addr,
    protocol: u8,
    sport: u16 = 0,
    dport: u16 = 0,
    /// The type, when the quoted packet is itself ICMP.
    icmp_type: u8 = 0,
};

/// Read the packet quoted in an ICMP error's body. It is cut short by design, so lengths and
/// transport checksums are not checked, but its first eight transport bytes must be there.
pub fn parseQuoted(family: t.Family, body: []const u8) ?Quoted {
    var q: Quoted = undefined;
    var rest: []const u8 = undefined;
    if (body.len < 20 or body[0] >> 4 != @intFromEnum(family)) return null;
    switch (family) {
        .v4 => {
            const header_len: usize = @as(usize, body[0] & 0x0F) * 4;
            if (header_len < 20 or body.len < header_len) return null;
            if (be16(body, 6) & 0x1FFF != 0) return null; // a later fragment has no ports
            q = .{ .src = .v4(body[12..16].*), .dst = .v4(body[16..20].*), .protocol = body[9] };
            rest = body[header_len..];
        },
        .v6 => {
            if (body.len < 40) return null;
            q = .{ .src = .v6(body[8..24].*), .dst = .v6(body[24..40].*), .protocol = body[6] };
            switch (walkExtensions(body[40..], body[6], false)) {
                .bad => return null,
                .ok => |c| {
                    if (c.none) return null;
                    if (c.fragment) |f| if (f.offset != 0) return null;
                    q.protocol = c.protocol;
                    rest = body[40 + c.offset ..];
                },
            }
        },
    }
    if (rest.len < 8) return null;
    switch (q.protocol) {
        t.proto.tcp, t.proto.udp => {
            q.sport = be16(rest, 0);
            q.dport = be16(rest, 2);
        },
        t.proto.icmp, t.proto.icmpv6 => {
            if (rest[1] != 0) return null; // a query or its answer has code 0, and nothing else is quoted
            q.icmp_type = rest[0];
            q.sport = be16(rest, 4);
        },
        else => {},
    }
    return q;
}

/// RFC 1071 ones' complement sum, folded to 16 bits. A valid checksummed block sums to 0xFFFF.
pub fn sum(data: []const u8, start: u32) u16 {
    // 65535 bytes are 32768 words of at most 0xFFFF: the total stays far below 2^64.
    var s: u64 = start;
    var i: usize = 0;
    while (i + 1 < data.len) : (i += 2) s += be16(data, i);
    if (i < data.len) s += @as(u16, data[i]) << 8;
    while (s > 0xFFFF) s = (s & 0xFFFF) + (s >> 16);
    return @intCast(s);
}

/// `body` summed with the pseudo header of its family (RFC 9293 3.1, RFC 8200 8.1).
fn transportSum(p: *const Packet, body: []const u8) u16 {
    const n: usize = if (p.family == .v4) 4 else 16;
    const pseudo = @as(u32, sum(p.src.bytes[0..n], 0)) + sum(p.dst.bytes[0..n], 0) + p.protocol + @as(u32, @intCast(body.len));
    return sum(body, pseudo);
}
