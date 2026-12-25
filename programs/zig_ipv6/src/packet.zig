//! The IPv6 header and the extension header chain (RFC 8200), read with hard limits.
//!
//! `Packet.parse` checks the fixed header; `walk` then steps through the extension headers in
//! order and says what the packet is: something for an upper layer, a fragment, or a packet to
//! refuse, with the ICMPv6 Parameter Problem RFC 8200 asks for where it asks for one.

const std = @import("std");
const Address = @import("address.zig").Address;

pub const header_len = 40;
pub const fragment_header_len = 8;
/// Every IPv6 link carries at least this much (RFC 8200 section 5).
pub const min_mtu = 1280;

/// Next Header values this library knows.
pub const proto = struct {
    pub const hop_by_hop: u8 = 0;
    pub const tcp: u8 = 6;
    pub const udp: u8 = 17;
    pub const routing: u8 = 43;
    pub const fragment: u8 = 44;
    pub const esp: u8 = 50;
    pub const auth: u8 = 51;
    pub const icmpv6: u8 = 58;
    pub const none: u8 = 59;
    pub const destination_options: u8 = 60;
};

pub const Header = struct {
    traffic_class: u8 = 0,
    flow_label: u20 = 0,
    payload_len: u16 = 0,
    next_header: u8,
    hop_limit: u8,
    src: Address,
    dst: Address,

    pub fn write(h: Header, out: *[header_len]u8) void {
        const first = @as(u32, 6) << 28 | @as(u32, h.traffic_class) << 20 | h.flow_label;
        std.mem.writeInt(u32, out[0..4], first, .big);
        std.mem.writeInt(u16, out[4..6], h.payload_len, .big);
        out[6] = h.next_header;
        out[7] = h.hop_limit;
        out[8..24].* = h.src.bytes;
        out[24..40].* = h.dst.bytes;
    }
};

pub const Packet = struct {
    header: Header,
    /// The packet from its first header octet to the end its Payload Length gives; link-layer
    /// padding after that is cut off.
    bytes: []const u8,

    pub const Error = error{ TooShort, NotIpv6, LengthMismatch };

    pub fn parse(data: []const u8) Error!Packet {
        if (data.len < header_len) return error.TooShort;
        const first = std.mem.readInt(u32, data[0..4], .big);
        if (first >> 28 != 6) return error.NotIpv6;
        const payload_len = std.mem.readInt(u16, data[4..6], .big);
        const total = header_len + @as(usize, payload_len);
        if (total > data.len) return error.LengthMismatch;
        return .{
            .header = .{
                .traffic_class = @truncate(first >> 20),
                .flow_label = @truncate(first),
                .payload_len = payload_len,
                .next_header = data[6],
                .hop_limit = data[7],
                .src = .{ .bytes = data[8..24].* },
                .dst = .{ .bytes = data[24..40].* },
            },
            .bytes = data[0..total],
        };
    }
};

/// Bounds on what a header chain may cost. RFC 8504 section 5.3 lets a host set these; the
/// packets they refuse are dropped without an answer.
pub const Limits = struct {
    /// Extension headers before the upper layer.
    max_headers: u8 = 8,
    /// Octets of extension headers.
    max_header_bytes: u16 = 512,
    /// Options, padding aside, in one options header.
    max_options: u8 = 8,
};

pub const FragmentHeader = struct {
    next_header: u8,
    /// Of this fragment within the Fragmentable Part, in octets.
    offset: u16,
    more: bool,
    id: u32,

    pub fn parse(b: *const [fragment_header_len]u8) FragmentHeader {
        const field = std.mem.readInt(u16, b[2..4], .big);
        return .{
            .next_header = b[0],
            .offset = field & 0xfff8,
            .more = field & 1 != 0,
            .id = std.mem.readInt(u32, b[4..8], .big),
        };
    }

    pub fn write(h: FragmentHeader, out: *[fragment_header_len]u8) void {
        std.debug.assert(h.offset & 7 == 0);
        out[0] = h.next_header;
        out[1] = 0;
        std.mem.writeInt(u16, out[2..4], h.offset | @intFromBool(h.more), .big);
        std.mem.writeInt(u32, out[4..8], h.id, .big);
    }
};

/// What the upper layer gets.
pub const Upper = struct {
    protocol: u8,
    /// Where the upper-layer header starts in `Packet.bytes`.
    offset: usize,
    /// Where the Next Header octet that named `protocol` is, for a Parameter Problem.
    named_at: usize,
    /// The Router Alert option's value (RFC 2711), when the packet carried one.
    router_alert: ?u16,
    /// The packet had a Fragment header, atomic fragments (RFC 6946) included.
    fragmented: bool,
};

pub const Fragment = struct {
    header: FragmentHeader,
    /// Where the Fragment header starts in `Packet.bytes`.
    offset: usize,
    /// Where the Next Header octet that named the Fragment header is.
    named_at: usize,
};

/// An ICMPv6 Parameter Problem to answer with.
pub const Problem = struct {
    code: Code,
    /// Octet offset of the fault within the packet.
    pointer: u32,
    /// Sent even when the packet's destination was multicast (option action 10).
    even_multicast: bool = false,

    pub const Code = enum(u8) {
        erroneous_field = 0,
        unrecognized_next_header = 1,
        unrecognized_option = 2,
        incomplete_first_fragment = 3,
    };
};

pub const Walk = union(enum) {
    upper: Upper,
    fragment: Fragment,
    /// Discard and report.
    problem: Problem,
    /// Discard in silence.
    discard: Reason,

    pub const Reason = enum {
        /// A header runs past the end of the packet.
        truncated,
        /// No Next Header: there is nothing to deliver (RFC 8200 section 4.7).
        no_next_header,
        /// An option said to drop the packet without an answer (action 01).
        option,
        /// More headers, octets or options than `Limits` allows, or suspicious padding.
        limit,
        /// A second Fragment header in one packet.
        nested_fragment,
    };
};

/// Step through the extension headers of `p`.
pub fn walk(p: Packet, limits: Limits) Walk {
    return walkFrom(p.bytes, limits, false);
}

/// `walk` for a packet that has been put back together: the result says it was fragmented, and
/// a further Fragment header is refused.
pub fn walkReassembled(p: Packet, limits: Limits) Walk {
    return walkFrom(p.bytes, limits, true);
}

fn walkFrom(b: []const u8, limits: Limits, reassembled: bool) Walk {
    var next = b[6];
    var named_at: usize = 6;
    var at: usize = header_len;
    var router_alert: ?u16 = null;
    var fragmented = reassembled;
    var headers: usize = 0;

    while (true) {
        switch (next) {
            proto.hop_by_hop, proto.routing, proto.fragment, proto.destination_options => {},
            proto.none => return .{ .discard = .no_next_header },
            else => return .{ .upper = .{
                .protocol = next,
                .offset = at,
                .named_at = named_at,
                .router_alert = router_alert,
                .fragmented = fragmented,
            } },
        }
        // Hop-by-Hop Options is only allowed right after the IPv6 header (section 4.1); anywhere
        // else it is an unrecognized Next Header (section 4).
        if (next == proto.hop_by_hop and at != header_len) {
            return .{ .problem = .{ .code = .unrecognized_next_header, .pointer = @intCast(named_at) } };
        }
        headers += 1;
        if (headers > limits.max_headers) return .{ .discard = .limit };
        if (b.len - at < 8) return .{ .discard = .truncated };

        if (next == proto.fragment) {
            const fh: FragmentHeader = .parse(b[at..][0..8]);
            if (fragmented) return .{ .discard = .nested_fragment };
            if (fh.offset != 0 or fh.more) {
                return .{ .fragment = .{ .header = fh, .offset = at, .named_at = named_at } };
            }
            // An atomic fragment is a whole packet, taken on its own (RFC 6946 section 4).
            fragmented = true;
            next = fh.next_header;
            named_at = at;
            at += fragment_header_len;
            continue;
        }

        const len = (@as(usize, b[at + 1]) + 1) * 8;
        if (len > b.len - at) return .{ .discard = .truncated };
        if (at + len - header_len > limits.max_header_bytes) return .{ .discard = .limit };
        switch (next) {
            proto.routing => if (b[at + 3] != 0) {
                // No routing type is implemented; with segments left that is an error pointing
                // at the Routing Type (section 4.4). Type 0 is refused the same way (RFC 5095).
                return .{ .problem = .{ .code = .erroneous_field, .pointer = @intCast(at + 2) } };
            },
            else => switch (walkOptions(b, at, len, limits, next == proto.hop_by_hop)) {
                .ok => |alert| router_alert = alert orelse router_alert,
                .stop => |w| return w,
            },
        }
        next = b[at];
        named_at = at;
        at += len;
    }
}

const OptionsResult = union(enum) { ok: ?u16, stop: Walk };

fn walkOptions(b: []const u8, start: usize, len: usize, limits: Limits, hop_by_hop: bool) OptionsResult {
    const end = start + len;
    var at = start + 2;
    var count: usize = 0;
    var padding: usize = 0;
    var router_alert: ?u16 = null;
    while (at < end) {
        const kind = b[at];
        if (kind == 0) { // Pad1
            at += 1;
            padding += 1;
            if (padding > 7) return .{ .stop = .{ .discard = .limit } };
            continue;
        }
        if (end - at < 2) return .{ .stop = .{ .discard = .truncated } };
        const data_len: usize = b[at + 1];
        if (data_len > end - at - 2) return .{ .stop = .{ .discard = .truncated } };
        const data = b[at + 2 ..][0..data_len];
        if (kind == 1) { // PadN
            // Padding aligns to 8 octets, so a run never needs more than 7, and it is zero
            // (section 4.2). Anything else is a covert channel or a waste of time.
            padding += 2 + data_len;
            if (padding > 7 or !std.mem.allEqual(u8, data, 0)) return .{ .stop = .{ .discard = .limit } };
            at += 2 + data_len;
            continue;
        }
        padding = 0;
        count += 1;
        if (count > limits.max_options) return .{ .stop = .{ .discard = .limit } };
        if (hop_by_hop and kind == 5 and data_len == 2) { // Router Alert (RFC 2711)
            router_alert = std.mem.readInt(u16, data[0..2], .big);
        } else switch (kind >> 6) {
            0 => {},
            1 => return .{ .stop = .{ .discard = .option } },
            2, 3 => return .{ .stop = .{ .problem = .{
                .code = .unrecognized_option,
                .pointer = @intCast(at),
                .even_multicast = kind >> 6 == 2,
            } } },
            else => unreachable, // two bits
        }
        at += 2 + data_len;
    }
    return .{ .ok = router_alert };
}

/// The least an upper-layer header needs, for the RFC 7112 rule that a first fragment holds the
/// whole header chain.
pub fn minUpperLen(protocol: u8) usize {
    return switch (protocol) {
        proto.tcp => 20,
        proto.udp, proto.icmpv6 => 8,
        else => 1,
    };
}

/// What a packet carries, found without judging the headers on the way. `offset` is the end of the
/// packet when that is cut before the upper-layer header.
pub const Skim = struct { protocol: u8, offset: usize, first_fragment: bool };

/// Find the upper-layer header of a packet that may be cut short or refused by `walk`: the packet
/// inside an ICMPv6 error, or one about to be answered with an error. Null when it is cut before
/// the upper layer is named.
pub fn skim(b: []const u8) ?Skim {
    if (b.len < header_len) return null;
    var next = b[6];
    var at: usize = header_len;
    while (true) switch (next) {
        proto.hop_by_hop, proto.routing, proto.destination_options => {
            if (b.len - at < 2) return null;
            const len = (@as(usize, b[at + 1]) + 1) * 8;
            next = b[at];
            at = @min(at + len, b.len);
        },
        proto.fragment => {
            if (b.len - at < fragment_header_len) return null;
            const fh: FragmentHeader = .parse(b[at..][0..fragment_header_len]);
            next = fh.next_header;
            at += fragment_header_len;
            if (fh.offset != 0) return .{ .protocol = next, .offset = at, .first_fragment = false };
        },
        else => return .{ .protocol = next, .offset = at, .first_fragment = true },
    };
}
