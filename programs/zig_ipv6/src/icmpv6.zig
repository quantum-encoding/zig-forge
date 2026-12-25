//! ICMPv6 (RFC 4443): message types, error messages in and out, and the rules on when a node may
//! send one.

const std = @import("std");
const packet = @import("packet.zig");
const Address = @import("address.zig").Address;

pub const Type = enum(u8) {
    destination_unreachable = 1,
    packet_too_big = 2,
    time_exceeded = 3,
    parameter_problem = 4,
    echo_request = 128,
    echo_reply = 129,
    mld_query = 130,
    mld_report = 131,
    mld_done = 132,
    router_solicitation = 133,
    router_advertisement = 134,
    neighbor_solicitation = 135,
    neighbor_advertisement = 136,
    redirect = 137,
    mldv2_report = 143,
    _,

    /// Error messages are the types below 128 (section 2.1).
    pub fn isError(t: Type) bool {
        return @intFromEnum(t) < 128;
    }
};

pub const Unreachable = enum(u8) {
    no_route = 0,
    prohibited = 1,
    beyond_scope = 2,
    address = 3,
    port = 4,
    source_policy = 5,
    reject_route = 6,
    _,
};

/// The type, code, checksum and four further octets every message here starts with.
pub const header_len = 8;
/// How much of the packet that caused an error goes back with it: the answer must fit the
/// minimum MTU (section 2.4 (c)).
pub const max_invoking = packet.min_mtu - packet.header_len - header_len;

/// An error this node reports.
pub const Error = union(enum) {
    unreachable_: Unreachable,
    /// Fragment reassembly time exceeded.
    reassembly_timeout,
    problem: packet.Problem,

    /// Write the message, checksum zero, about `invoking`. `out` needs `header_len` and
    /// `max_invoking` octets at most.
    pub fn write(e: Error, out: []u8, invoking: []const u8) []u8 {
        const kind: Type, const code: u8, const value: u32 = switch (e) {
            .unreachable_ => |c| .{ .destination_unreachable, @intFromEnum(c), 0 },
            .reassembly_timeout => .{ .time_exceeded, 1, 0 },
            .problem => |p| .{ .parameter_problem, @intFromEnum(p.code), p.pointer },
        };
        const part = invoking[0..@min(invoking.len, max_invoking)];
        out[0..4].* = .{ @intFromEnum(kind), code, 0, 0 };
        std.mem.writeInt(u32, out[4..8], value, .big);
        @memcpy(out[header_len..][0..part.len], part);
        return out[0 .. header_len + part.len];
    }

    fn evenMulticast(e: Error) bool {
        return switch (e) {
            .problem => |p| p.even_multicast,
            else => false,
        };
    }

    /// Whether section 2.4 (e) lets a node send this about `invoking`. `link_multicast` says the
    /// frame came to a group or broadcast link-layer address.
    pub fn allowed(e: Error, invoking: []const u8, link_multicast: bool) bool {
        if (invoking.len < packet.header_len) return false;
        const src: Address = .{ .bytes = invoking[8..24].* };
        const dst: Address = .{ .bytes = invoking[24..40].* };
        if (src.isUnspecified() or src.isMulticast() or src.isLoopback()) return false;
        if ((dst.isMulticast() or link_multicast) and !e.evenMulticast()) return false;
        // Never about an ICMPv6 error or a Redirect. When the type cannot be seen, assume one.
        const upper = packet.skim(invoking) orelse return true;
        if (upper.protocol != packet.proto.icmpv6) return true;
        if (!upper.first_fragment or upper.offset >= invoking.len) return false;
        const kind: Type = @enumFromInt(invoking[upper.offset]);
        return !kind.isError() and kind != .redirect;
    }
};

/// An error message received.
pub const Report = struct {
    type: Type,
    code: u8,
    /// The MTU of a Packet Too Big, the pointer of a Parameter Problem.
    value: u32,
    /// The start of the packet it is about.
    invoking: []const u8,

    pub fn parse(message: []const u8) ?Report {
        if (message.len < header_len + packet.header_len) return null;
        const kind: Type = @enumFromInt(message[0]);
        if (!kind.isError()) return null;
        return .{
            .type = kind,
            .code = message[1],
            .value = std.mem.readInt(u32, message[4..8], .big),
            .invoking = message[header_len..],
        };
    }
};

/// The token bucket section 2.4 (f) recommends, never above its example defaults: bursts of 10,
/// 10 a second on average. A message costs one token or two, at random: everyone shares the
/// bucket, and from an exact count a stranger could tell what others were sent, and with that
/// which ports are open (CVE-2020-25705).
pub const TokenBucket = struct {
    burst: u32 = 10,
    interval_ms: u32 = 100,
    tokens: u32 = 10,
    refilled: u64 = 0,

    pub fn take(b: *TokenBucket, now: u64, rng: std.Random) bool {
        const due = (now -| b.refilled) / b.interval_ms;
        if (due != 0) {
            b.tokens = @intCast(@min(b.burst, b.tokens + due));
            b.refilled += due * b.interval_ms;
        }
        if (b.tokens == 0) return false;
        b.tokens -|= 1 + @as(u32, rng.int(u1));
        return true;
    }
};
