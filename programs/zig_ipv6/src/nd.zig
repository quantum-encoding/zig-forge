//! Neighbor Discovery messages on Ethernet (RFC 4861 section 4): reading them with every
//! validity check of sections 6.1.2, 7.1 and 8.1, and writing the ones a host sends.

const std = @import("std");
const packet = @import("packet.zig");
const address = @import("address.zig");
const icmpv6 = @import("icmpv6.zig");
const Address = address.Address;
const Mac = address.Mac;

pub const nonce_len = 6;
pub const Nonce = [nonce_len]u8;

const option = struct {
    const source_lladdr = 1;
    const target_lladdr = 2;
    const prefix = 3;
    const mtu = 5;
    const nonce = 14; // RFC 3971 section 5.3.2, used by RFC 7527
};

pub const Solicitation = struct {
    target: Address,
    source_lladdr: ?Mac,
    /// The nonce of an Enhanced DAD probe (RFC 7527).
    nonce: ?[]const u8,
};

pub const Advertisement = struct {
    target: Address,
    router: bool,
    solicited: bool,
    override: bool,
    target_lladdr: ?Mac,
};

pub const RouterAdvertisement = struct {
    hop_limit: u8,
    managed: bool,
    other: bool,
    /// Seconds; 0 means not a default router.
    lifetime_s: u16,
    /// 0 means unspecified, for this and `retrans_ms`.
    reachable_ms: u32,
    retrans_ms: u32,
    source_lladdr: ?Mac,
    mtu: ?u32,
    options: []const u8,

    pub fn prefixes(ra: RouterAdvertisement) Prefixes {
        return .{ .options = .{ .rest = ra.options } };
    }
};

pub const PrefixInfo = struct {
    prefix: address.Prefix,
    on_link: bool,
    autonomous: bool,
    valid_s: u32,
    preferred_s: u32,
};

pub const Prefixes = struct {
    options: Options,

    pub fn next(p: *Prefixes) ?PrefixInfo {
        while (p.options.next() catch null) |o| {
            if (o.kind != option.prefix or o.bytes.len != 32 or o.bytes[2] > 128) continue;
            return .{
                .prefix = .of(.{ .bytes = o.bytes[16..32].* }, o.bytes[2]),
                .on_link = o.bytes[3] & 0x80 != 0,
                .autonomous = o.bytes[3] & 0x40 != 0,
                .valid_s = std.mem.readInt(u32, o.bytes[4..8], .big),
                .preferred_s = std.mem.readInt(u32, o.bytes[8..12], .big),
            };
        }
        return null;
    }
};

pub const Redirect = struct {
    target: Address,
    destination: Address,
    target_lladdr: ?Mac,
};

pub const Message = union(enum) {
    solicitation: Solicitation,
    advertisement: Advertisement,
    router_advertisement: RouterAdvertisement,
    redirect: Redirect,
};

const Option = struct { kind: u8, bytes: []const u8 };

const Options = struct {
    rest: []const u8,

    fn next(o: *Options) error{Invalid}!?Option {
        if (o.rest.len == 0) return null;
        if (o.rest.len < 2) return error.Invalid;
        const len = @as(usize, o.rest[1]) * 8;
        if (len == 0 or len > o.rest.len) return error.Invalid;
        defer o.rest = o.rest[len..];
        return .{ .kind = o.rest[0], .bytes = o.rest[0..len] };
    }
};

const Found = struct { source: ?Mac = null, target: ?Mac = null, mtu: ?u32 = null, nonce: ?[]const u8 = null };

/// Check every option's length and pick out the ones messages use. The first of each counts.
fn scan(bytes: []const u8) error{Invalid}!Found {
    var it: Options = .{ .rest = bytes };
    var f: Found = .{};
    while (try it.next()) |o| switch (o.kind) {
        option.source_lladdr, option.target_lladdr => {
            // Ethernet: one unit (RFC 2464 section 6). A group address is nobody's own.
            if (o.bytes.len != 8 or o.bytes[2] & 1 != 0) return error.Invalid;
            const slot = if (o.kind == option.source_lladdr) &f.source else &f.target;
            if (slot.* == null) slot.* = o.bytes[2..8].*;
        },
        option.mtu => if (o.bytes.len == 8 and f.mtu == null) {
            f.mtu = std.mem.readInt(u32, o.bytes[4..8], .big);
        },
        option.nonce => if (f.nonce == null) {
            f.nonce = o.bytes[2..];
        },
        else => {}, // unrecognized options are ignored (section 9)
    };
    return f;
}

/// Read a message a host acts on. `fragmented` says the packet had a Fragment header, which
/// RFC 6980 forbids for these. The caller has verified the checksum. Null: silently discard;
/// Router Solicitations are always discarded, as section 6.1.1 tells hosts to.
pub fn parse(ip: packet.Header, fragmented: bool, m: []const u8) ?Message {
    if (m.len < 8 or ip.hop_limit != 255 or m[1] != 0 or fragmented) return null;
    switch (@as(icmpv6.Type, @enumFromInt(m[0]))) {
        .neighbor_solicitation => {
            if (m.len < 24) return null;
            const target: Address = .{ .bytes = m[8..24].* };
            if (target.isMulticast()) return null;
            const f = scan(m[24..]) catch return null;
            if (ip.src.isUnspecified() and (!ip.dst.isSolicitedNode() or f.source != null)) return null;
            return .{ .solicitation = .{ .target = target, .source_lladdr = f.source, .nonce = f.nonce } };
        },
        .neighbor_advertisement => {
            if (m.len < 24) return null;
            const target: Address = .{ .bytes = m[8..24].* };
            const solicited = m[4] & 0x40 != 0;
            if (target.isMulticast() or (ip.dst.isMulticast() and solicited)) return null;
            const f = scan(m[24..]) catch return null;
            return .{ .advertisement = .{
                .target = target,
                .router = m[4] & 0x80 != 0,
                .solicited = solicited,
                .override = m[4] & 0x20 != 0,
                .target_lladdr = f.target,
            } };
        },
        .router_advertisement => {
            if (m.len < 16 or !ip.src.isLinkLocal()) return null;
            const f = scan(m[16..]) catch return null;
            return .{ .router_advertisement = .{
                .hop_limit = m[4],
                .managed = m[5] & 0x80 != 0,
                .other = m[5] & 0x40 != 0,
                .lifetime_s = std.mem.readInt(u16, m[6..8], .big),
                .reachable_ms = std.mem.readInt(u32, m[8..12], .big),
                .retrans_ms = std.mem.readInt(u32, m[12..16], .big),
                .source_lladdr = f.source,
                .mtu = f.mtu,
                .options = m[16..],
            } };
        },
        .redirect => {
            if (m.len < 40 or !ip.src.isLinkLocal()) return null;
            const target: Address = .{ .bytes = m[8..24].* };
            const destination: Address = .{ .bytes = m[24..40].* };
            if (destination.isMulticast()) return null;
            if (!target.isLinkLocal() and !target.eql(destination)) return null;
            const f = scan(m[40..]) catch return null;
            return .{ .redirect = .{ .target = target, .destination = destination, .target_lladdr = f.target } };
        },
        else => return null,
    }
}

/// The longest message the writers below produce.
pub const max_written = 24 + 8 + 8;

fn start(out: *[max_written]u8, kind: icmpv6.Type) void {
    out[0..8].* = .{ @intFromEnum(kind), 0, 0, 0, 0, 0, 0, 0 };
}

fn lladdr(out: *[max_written]u8, at: usize, kind: u8, mac: Mac) usize {
    out[at..][0..2].* = .{ kind, 1 };
    out[at + 2 ..][0..6].* = mac;
    return at + 8;
}

/// A Neighbor Solicitation, checksum zero. A DAD probe has a nonce and no link-layer address.
pub fn writeSolicitation(out: *[max_written]u8, target: Address, source: ?Mac, nonce: ?Nonce) []u8 {
    start(out, .neighbor_solicitation);
    out[8..24].* = target.bytes;
    var len: usize = 24;
    if (source) |mac| len = lladdr(out, len, option.source_lladdr, mac);
    if (nonce) |n| {
        out[len..][0..2].* = .{ option.nonce, 1 };
        out[len + 2 ..][0..nonce_len].* = n;
        len += 8;
    }
    return out[0..len];
}

/// A host's Neighbor Advertisement, Router clear, checksum zero. With `mac` it has the Target
/// Link-Layer Address option and Override set; without, neither (section 7.2.4).
pub fn writeAdvertisement(out: *[max_written]u8, target: Address, mac: ?Mac, solicited: bool) []u8 {
    start(out, .neighbor_advertisement);
    out[4] = @as(u8, if (mac != null) 0x20 else 0) | @as(u8, if (solicited) 0x40 else 0);
    out[8..24].* = target.bytes;
    return out[0..if (mac) |m| lladdr(out, 24, option.target_lladdr, m) else 24];
}

/// A Router Solicitation, checksum zero.
pub fn writeRouterSolicitation(out: *[max_written]u8, source: ?Mac) []u8 {
    start(out, .router_solicitation);
    return out[0..if (source) |mac| lladdr(out, 8, option.source_lladdr, mac) else 8];
}
