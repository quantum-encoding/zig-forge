//! An IPv6 host on one Ethernet interface: frames in, frames and events out.
//!
//! `Host` never blocks, allocates, reads a clock or calls out. The caller
//!
//!   1. passes each received frame to `receive`, and an event may come back;
//!   2. calls `poll` until it returns null, whenever `nextDeadline` says something is due;
//!   3. after either, or after `send`, takes frames from `nextFrame` until it returns null.
//!
//! Slices in events and frames are valid until the next call on the host. Times are
//! milliseconds on any clock that only goes forward.

const std = @import("std");
const address = @import("address.zig");
const addrconf = @import("addrconf.zig");
const checksum = @import("checksum.zig");
const icmpv6 = @import("icmpv6.zig");
const mld = @import("mld.zig");
const nd = @import("nd.zig");
const neighbor = @import("neighbor.zig");
const packet = @import("packet.zig");
const reassembly = @import("reassembly.zig");
const route = @import("route.zig");
const select = @import("select.zig");
const Address = address.Address;
const Mac = address.Mac;

pub const ethernet_header_len = 14;
pub const ethertype = 0x86dd;
/// The largest MTU of IPv6 on Ethernet (RFC 2464 section 2).
pub const max_mtu = 1500;
pub const max_frame = ethernet_header_len + max_mtu;

/// Table sizes. All storage is inside the `Host`.
pub const Options = struct {
    neighbors: usize = 64,
    addresses: usize = 16,
    groups: usize = 32,
    routers: usize = 4,
    prefixes: usize = 16,
    destinations: usize = 64,
    /// Frames waiting to be taken by `nextFrame`, or for address resolution.
    frames: usize = 32,
    reassembly: reassembly.Options = .{},
};

pub const Config = struct {
    addresses: addrconf.Settings,
    /// Secret and unpredictable: identifiers, fragment IDs and delays come from it.
    seed: [std.Random.DefaultCsprng.secret_seed_length]u8,
    mtu: u16 = max_mtu,
    hop_limit: u8 = 64,
    /// Router Advertisements may not set the hop limit below this (CVE-2015-2922: one forged
    /// advertisement with a hop limit of 1 cuts a host off).
    min_hop_limit: u8 = 32,
    /// Upper-layer protocols delivered to the caller. Anything else is answered with a Parameter
    /// Problem, code 1.
    protocols: []const u8 = &.{ packet.proto.tcp, packet.proto.udp },
    limits: packet.Limits = .{},
    policy: []const select.Policy = &select.default_policy,
};

pub const Datagram = struct {
    src: Address,
    dst: Address,
    protocol: u8,
    hop_limit: u8,
    traffic_class: u8,
    /// The upper-layer packet, header first. TCP and UDP checksums have been verified, and a
    /// UDP datagram is cut to its own length.
    payload: []const u8,
    /// The whole packet, for `Host.reject`.
    packet: []const u8,
    link_multicast: bool,
};

pub const EchoReply = struct {
    src: Address,
    dst: Address,
    hop_limit: u8,
    id: u16,
    sequence: u16,
    data: []const u8,
};

/// News about a packet this node sent: an ICMPv6 error, or address resolution failing here.
pub const Failure = struct {
    /// Who says so; the packet's own source when this node does.
    from: Address,
    type: icmpv6.Type,
    code: u8,
    /// The MTU of a Packet Too Big, the pointer of a Parameter Problem.
    value: u32,
    src: Address,
    dst: Address,
    protocol: u8,
    /// The start of the upper-layer packet. May be short, and comes from the network: check
    /// ports and sequence numbers before acting on it.
    payload: []const u8,
};

pub const Event = union(enum) {
    datagram: Datagram,
    echo_reply: EchoReply,
    failure: Failure,
};

pub const Outgoing = struct {
    dst: Address,
    /// Chosen by RFC 6724 when null.
    src: ?Address = null,
    protocol: u8,
    hop_limit: ?u8 = null,
    traffic_class: u8 = 0,
    flow_label: u20 = 0,
    /// Where in the payload the 16-bit checksum goes: 16 for TCP, 6 for UDP. The field must be
    /// zero; the pseudo-header is included.
    checksum_at: ?usize = null,
    /// Cut the packet up when it does not fit the path, instead of `error.TooBig`.
    fragment: bool = false,
    /// Prefer a stable source to a temporary one.
    prefer_public: bool = false,
    /// An answer to someone who has shown nothing yet, such as a SYN-ACK or a RST: it takes no
    /// room in the destination cache from the destinations of other packets.
    unproven: bool = false,
};

pub const SendError = error{
    /// No default router, and not on this link.
    NoRoute,
    /// No address to send from.
    NoSource,
    /// `src` is not an address of this interface.
    BadSource,
    /// Larger than the path MTU (ask `pathMtu`), or than this host can send at all.
    TooBig,
    /// Frames are waiting: take them with `nextFrame` first.
    QueueFull,
    /// To this node itself, or an interface-local group: the caller's loopback, not a matter for
    /// the link.
    Local,
    /// Duplicate address detection turned IPv6 off (see `addrconf.Addresses.disabled`).
    Disabled,
    /// The unspecified, loopback or an IPv4-mapped address, a multicast one of reserved scope, or
    /// a checksum position outside the payload.
    Invalid,
};

pub const Stats = struct {
    frames_received: u64 = 0,
    frames_sent: u64 = 0,
    /// Dropped: malformed IPv6 or header chain.
    malformed: u64 = 0,
    /// Dropped: to or from an address that does not belong here.
    not_ours: u64 = 0,
    bad_checksum: u64 = 0,
    /// Dropped: ICMPv6 that fails a validity check, or that nobody here asked for.
    icmp_ignored: u64 = 0,
    /// Dropped: fragments refused in silence.
    fragments_refused: u64 = 0,
    /// Replies not sent because no frame was free.
    no_frame: u64 = 0,
    /// Errors not sent because of the rate limit.
    errors_limited: u64 = 0,
};

pub fn Host(comptime o: Options) type {
    // A report about every group goes out in one packet, which any link must carry.
    comptime std.debug.assert(packet.header_len + 8 + mld.Listener(o.groups).max_message <= packet.min_mtu);
    return struct {
        const Self = @This();

        pub const Neighbors = neighbor.Cache(o.neighbors);
        pub const Addresses = addrconf.Addresses(o.addresses);
        const Groups = mld.Listener(o.groups);
        const Reassembler = reassembly.Reassembler(o.reassembly);

        const max_solicitations = 3;
        const solicitation_interval_ms = 4_000;
        /// Frames kept per unresolved neighbor: a datagram of `o.reassembly.max_payload` in
        /// fragments, but never most of the pool.
        const max_waiting = @max(1, @min(o.frames / 4, 8));
        const max_packet = packet.header_len + 8 + @max(o.reassembly.max_payload, max_mtu);

        const Frame = struct {
            state: enum { free, ready, waiting } = .free,
            /// Order of sending.
            number: u64 = 0,
            next_hop: Address = undefined,
            len: usize = 0,
            bytes: [max_frame]u8 = undefined,
        };

        config: Config,
        csprng: std.Random.DefaultCsprng,
        addresses: Addresses,
        neighbors: Neighbors = .{},
        routers: route.Routers(o.routers) = .{},
        prefixes: route.Prefixes(o.prefixes) = .{},
        destinations: route.Destinations(o.destinations) = .{},
        groups: Groups = .{},
        reassembler: Reassembler = .{},
        errors: icmpv6.TokenBucket = .{},
        stats: Stats = .{},

        link_mtu: u16,
        hop_limit: u8,
        base_reachable_ms: u32 = 30_000,
        /// ReachableTime is drawn again every few hours (RFC 4861 section 6.3.4).
        redraw_at: u64 = 0,
        solicitations_left: u8 = 0,
        solicit_at: u64 = 0,

        frames: [o.frames]Frame = @splat(.{}),
        frame_number: u64 = 0,
        scratch: [max_packet]u8 = undefined,

        /// Bring the interface up. Detection for the link-local address starts, and Router
        /// Solicitations follow once it is done. After a link change, start over with a new `init`.
        pub fn init(h: *Self, now: u64, config: Config) void {
            h.* = .{
                .config = config,
                .csprng = .init(config.seed),
                .addresses = .{ .settings = config.addresses },
                .link_mtu = std.math.clamp(config.mtu, packet.min_mtu, max_mtu),
                .hop_limit = config.hop_limit,
            };
            h.drawReachable(now);
            h.addresses.start(now, h.rng());
        }

        fn rng(h: *Self) std.Random {
            return h.csprng.random();
        }

        fn mac(h: *const Self) Mac {
            return h.config.addresses.mac;
        }

        fn drawReachable(h: *Self, now: u64) void {
            // Uniform between 0.5 and 1.5 times the base.
            const base = h.base_reachable_ms;
            h.neighbors.reachable_ms = base / 2 + h.rng().uintAtMost(u32, base);
            h.redraw_at = now +| 2 * 60 * 60 * 1000;
        }

        // ---- configuration by the caller ----

        /// Assign an address by hand. It is checked for duplicates first. Its prefix is taken to
        /// be on this link. False: known already, no room, or not a unicast address.
        pub fn addAddress(h: *Self, now: u64, addr: Address, prefix_len: u8) bool {
            if (!h.addresses.add(now, h.rng(), .{ .addr = addr, .prefix_len = @min(prefix_len, 128), .origin = .manual }))
                return false;
            if (!addr.isLinkLocal() and h.prefixes.update(now, .of(addr, prefix_len), route.forever))
                h.destinations.forgetChoices();
            return true;
        }

        /// Use `addr` as a default router without having heard from it.
        pub fn addRouter(h: *Self, now: u64, addr: Address) bool {
            const changed = h.routers.update(now, addr, route.forever);
            if (changed) h.destinations.forgetChoices();
            return changed;
        }

        /// Listen to a multicast group.
        pub fn join(h: *Self, now: u64, group: Address) error{ NotMulticast, NoRoom }!void {
            return h.groups.join(now, group);
        }

        pub fn leave(h: *Self, now: u64, group: Address) void {
            h.groups.leave(now, group);
        }

        /// An upper layer got something new acknowledged by `dst`: its next hop works
        /// (RFC 4861 section 7.3.1).
        pub fn confirmReachable(h: *Self, now: u64, dst: Address) void {
            const e = h.destinations.find(dst) orelse return;
            h.neighbors.confirm(now, e.next_hop orelse return);
        }

        // ---- sending ----

        /// The largest packet, IPv6 header included, that is known to reach `dst` whole.
        pub fn pathMtu(h: *Self, now: u64, dst: Address) u16 {
            return h.destinations.pathMtu(now, dst, h.link_mtu);
        }

        /// The source address `send` would use for `dst` (RFC 6724 section 5).
        pub fn sourceFor(h: *Self, now: u64, dst: Address, prefer_public: bool) ?Address {
            const hop = if (dst.isMulticast()) null else h.nextHop(dst);
            var list: [o.addresses]select.Source = undefined;
            var n: usize = 0;
            for (h.addresses.entries) |slot| if (slot) |e| {
                if (e.state != .assigned or now >= e.valid_until) continue;
                list[n] = .{
                    .addr = e.addr,
                    .prefix_len = e.prefix_len,
                    .deprecated = e.deprecated(now),
                    .temporary = e.origin == .temporary,
                    .from_next_hop = if (e.router) |r| hop != null and hop.?.eql(r) else false,
                };
                n += 1;
            };
            const best = select.source(dst, list[0..n], .{
                .policy = h.config.policy,
                .prefer_public = prefer_public,
            }) orelse return null;
            return list[best].addr;
        }

        /// Next-hop determination (RFC 4861 section 5.2), without remembering anything.
        fn nextHop(h: *Self, dst: Address) ?Address {
            if (h.destinations.find(dst)) |e| if (e.next_hop) |hop| return hop;
            if (h.prefixes.onLink(dst)) return dst;
            return h.routers.select(&h.neighbors);
        }

        /// Whether packets from upper layers may go to `dst` over the link.
        fn checkDestination(h: *const Self, dst: Address) SendError!void {
            if (h.addresses.disabled) return error.Disabled;
            if (dst.isUnspecified() or dst.isLoopback() or dst.isV4Mapped()) return error.Invalid;
            if (dst.isMulticast()) switch (dst.scope()) {
                .reserved0 => return error.Invalid,
                .interface_local => return error.Local,
                else => {},
            };
        }

        /// Send one packet. Everything goes out or nothing does.
        pub fn send(h: *Self, now: u64, s: Outgoing, payload: []const u8) SendError!void {
            try h.checkDestination(s.dst);
            if (s.checksum_at) |at| if (payload.len < 2 or at > payload.len - 2) return error.Invalid;
            const src = if (s.src) |src| blk: {
                if (!h.addresses.isAssigned(now, src)) return error.BadSource;
                break :blk src;
            } else h.sourceFor(now, s.dst, s.prefer_public) orelse return error.NoSource;
            if (payload.len > max_packet - packet.header_len) return error.TooBig;
            const body = h.scratch[packet.header_len..][0..payload.len];
            @memcpy(body, payload);
            if (s.checksum_at) |at| {
                const sum = checksum.compute(src, s.dst, s.protocol, body);
                // Zero would say there is no checksum (RFC 8200 section 8.1).
                std.mem.writeInt(u16, body[at..][0..2], if (sum == 0) 0xffff else sum, .big);
            }
            return h.transmit(now, .{
                .traffic_class = s.traffic_class,
                .flow_label = s.flow_label,
                .next_header = s.protocol,
                .hop_limit = s.hop_limit orelse h.hop_limit,
                .src = src,
                .dst = s.dst,
            }, payload.len, .{ .fragment = s.fragment, .proven = !s.unproven });
        }

        /// Send an ICMPv6 Echo Request; the answer is an `echo_reply` event.
        pub fn ping(h: *Self, now: u64, dst: Address, id: u16, sequence: u16, data: []const u8) SendError!void {
            try h.checkDestination(dst);
            const src = h.sourceFor(now, dst, false) orelse return error.NoSource;
            const len = icmpv6.header_len + data.len;
            if (len > max_packet - packet.header_len) return error.TooBig;
            const m = h.scratch[packet.header_len..][0..len];
            m[0..4].* = .{ @intFromEnum(icmpv6.Type.echo_request), 0, 0, 0 };
            std.mem.writeInt(u16, m[4..6], id, .big);
            std.mem.writeInt(u16, m[6..8], sequence, .big);
            @memcpy(m[icmpv6.header_len..], data);
            return h.sendIcmp(now, src, dst, h.hop_limit, len, .{ .fragment = true, .proven = true });
        }

        const How = struct {
            /// Cut the packet up when it does not fit.
            fragment: bool = false,
            /// This node wants something from the destination, rather than answering it.
            proven: bool = false,
        };

        /// Finish and send the ICMPv6 message of `len` octets in `scratch`, after the room for
        /// the IPv6 header; its checksum field is zero.
        fn sendIcmp(h: *Self, now: u64, src: Address, dst: Address, hop_limit: u8, len: usize, how: How) SendError!void {
            const m = h.scratch[packet.header_len..][0..len];
            std.mem.writeInt(u16, m[2..4], checksum.compute(src, dst, packet.proto.icmpv6, m), .big);
            return h.transmit(now, .{
                .next_header = packet.proto.icmpv6,
                .hop_limit = hop_limit,
                .src = src,
                .dst = dst,
            }, len, how);
        }

        /// Send the packet whose payload is in `scratch` after the room for its header.
        fn transmit(h: *Self, now: u64, header: packet.Header, payload_len: usize, how: How) SendError!void {
            const total = packet.header_len + payload_len;
            const dst = header.dst;
            // Also while duplicate detection for it is under way.
            if (h.addresses.find(dst) != null) return error.Local;
            const hop: Address = if (dst.isMulticast()) dst else h.nextHop(dst) orelse return error.NoRoute;
            const mtu = h.pathMtu(now, dst);
            if (total > mtu and (!how.fragment or payload_len > 65535)) return error.TooBig;

            var head = header;
            head.payload_len = @intCast(payload_len);
            head.write(h.scratch[0..packet.header_len]);
            const whole = h.scratch[0..total];

            var fragments: ?reassembly.Fragmenter = null;
            var need: usize = 1;
            if (total > mtu) {
                fragments = reassembly.Fragmenter.init(whole, mtu, h.rng().int(u32)) orelse return error.TooBig;
                need = fragments.?.count();
                if (need > o.frames) return error.TooBig;
            }
            if (h.freeFrames() < need) return error.QueueFull;

            if (!dst.isMulticast()) {
                if (h.destinations.touch(now, dst, how.proven)) |e| {
                    if (e.next_hop == null) h.routers.advance(hop);
                    e.next_hop = hop;
                } else h.routers.advance(hop);
            }
            const to: ?Mac = if (dst.isMulticast()) dst.multicastMac() else h.neighbors.use(now, hop);
            if (fragments) |*f| {
                for (0..need) |_| {
                    const frame = h.takeFrame() orelse return error.QueueFull;
                    const part = f.next(frame.bytes[ethernet_header_len..][0..mtu]) orelse break;
                    h.queue(frame, part.len, hop, to);
                }
            } else {
                const frame = h.takeFrame() orelse return error.QueueFull;
                @memcpy(frame.bytes[ethernet_header_len..][0..total], whole);
                h.queue(frame, total, hop, to);
            }
        }

        fn freeFrames(h: *const Self) usize {
            var n: usize = 0;
            for (&h.frames) |*f| n += @intFromBool(f.state == .free);
            return n;
        }

        fn takeFrame(h: *Self) ?*Frame {
            for (&h.frames) |*f| if (f.state == .free) return f;
            return null;
        }

        fn queue(h: *Self, frame: *Frame, packet_len: usize, hop: Address, to: ?Mac) void {
            frame.bytes[0..6].* = to orelse @splat(0);
            frame.bytes[6..12].* = h.mac();
            std.mem.writeInt(u16, frame.bytes[12..14], ethertype, .big);
            frame.len = ethernet_header_len + packet_len;
            frame.next_hop = hop;
            frame.number = h.frame_number;
            h.frame_number += 1;
            frame.state = if (to == null) .waiting else .ready;
            if (to != null) return;
            // Section 7.2.2: a small queue per neighbor, the oldest replaced. All of them
            // together get half the pool, so unreachable neighbors cannot stop other traffic.
            h.dropOldestWaiting(hop, max_waiting);
            h.dropOldestWaiting(null, @max(1, o.frames / 2));
        }

        fn dropOldestWaiting(h: *Self, hop: ?Address, max: usize) void {
            var n: usize = 0;
            var oldest: ?*Frame = null;
            for (&h.frames) |*f| {
                if (f.state != .waiting or (hop != null and !f.next_hop.eql(hop.?))) continue;
                n += 1;
                if (oldest == null or f.number < oldest.?.number) oldest = f;
            }
            if (n > max) oldest.?.state = .free;
        }

        /// The link-layer address of `hop` is known: what waited for it can go, unless its
        /// source address has expired meanwhile (RFC 4862 section 5.5.4).
        fn release(h: *Self, now: u64, hop: Address) void {
            const e = h.neighbors.find(hop) orelse return;
            for (&h.frames) |*f| {
                if (f.state != .waiting or !f.next_hop.eql(hop)) continue;
                const src: Address = .{ .bytes = f.bytes[ethernet_header_len + 8 ..][0..16].* };
                f.bytes[0..6].* = e.mac;
                f.state = if (h.addresses.isAssigned(now, src)) .ready else .free;
            }
        }

        /// The next frame for the wire, in the order they were made. Null: none.
        pub fn nextFrame(h: *Self) ?[]const u8 {
            var first: ?*Frame = null;
            for (&h.frames) |*f| {
                if (f.state == .ready and (first == null or f.number < first.?.number)) first = f;
            }
            const f = first orelse return null;
            f.state = .free;
            h.stats.frames_sent += 1;
            return f.bytes[0..f.len];
        }

        /// For replies: a full queue or a missing route is not the sender's to know.
        fn reply(h: *Self, result: SendError!void) void {
            result catch |err| switch (err) {
                error.QueueFull => h.stats.no_frame += 1,
                else => {},
            };
        }

        // ---- errors ----

        /// Answer a datagram nobody wants, for instance with `.{ .unreachable_ = .port }`.
        pub fn reject(h: *Self, now: u64, d: Datagram, reason: icmpv6.Error) void {
            h.sendError(now, reason, d.packet, d.link_multicast);
        }

        fn sendError(h: *Self, now: u64, e: icmpv6.Error, invoking: []const u8, link_multicast: bool) void {
            if (!e.allowed(invoking, link_multicast)) return;
            const src: Address = .{ .bytes = invoking[8..24].* };
            const dst: Address = .{ .bytes = invoking[24..40].* };
            // Section 2.2: from the address it was sent to, when that is ours.
            const from = if (h.addresses.isAssigned(now, dst)) dst else h.sourceFor(now, src, false) orelse return;
            if (!h.errors.take(now, h.rng())) {
                h.stats.errors_limited += 1;
                return;
            }
            const m = e.write(h.scratch[packet.header_len..], invoking);
            h.reply(h.sendIcmp(now, from, src, h.hop_limit, m.len, .{}));
        }

        // ---- receiving ----

        /// Take a frame from the wire.
        pub fn receive(h: *Self, now: u64, frame: []const u8) ?Event {
            if (frame.len < ethernet_header_len) return null;
            if (std.mem.readInt(u16, frame[12..14], .big) != ethertype) return null;
            const to_group = frame[0] & 1 != 0;
            if (!to_group and !std.mem.eql(u8, frame[0..6], &h.mac())) return null;
            h.stats.frames_received += 1;
            if (h.addresses.disabled) return null;
            const p = packet.Packet.parse(frame[ethernet_header_len..]) catch {
                h.stats.malformed += 1;
                return null;
            };
            const src = p.header.src;
            const dst = p.header.dst;
            const for_us = if (dst.isMulticast())
                // Interface-local and reserved scopes never cross a link (RFC 4291 section 2.7).
                @intFromEnum(dst.scope()) > 1 and (h.groups.isMember(dst) or h.addresses.listensTo(dst))
            else
                h.addresses.isAssigned(now, dst);
            if (!for_us or src.isMulticast() or src.isLoopback() or src.isV4Mapped()) {
                h.stats.not_ours += 1;
                return null;
            }

            switch (packet.walk(p, h.config.limits)) {
                .fragment => |f| switch (h.reassembler.add(now, p, f, h.config.limits, to_group)) {
                    .pending => return null,
                    .problem => |problem| h.sendError(now, .{ .problem = problem }, p.bytes, to_group),
                    .discard => h.stats.fragments_refused += 1,
                    .complete => |whole| {
                        const w = packet.Packet.parse(whole) catch return null;
                        return h.deliver(now, w, packet.walkReassembled(w, h.config.limits), to_group);
                    },
                },
                else => |found| return h.deliver(now, p, found, to_group),
            }
            return null;
        }

        fn deliver(h: *Self, now: u64, p: packet.Packet, found: packet.Walk, to_group: bool) ?Event {
            const u = switch (found) {
                .upper => |u| u,
                .problem => |problem| {
                    h.sendError(now, .{ .problem = problem }, p.bytes, to_group);
                    return null;
                },
                .fragment, .discard => {
                    h.stats.malformed += 1;
                    return null;
                },
            };
            var payload = p.bytes[u.offset..];
            if (u.protocol == packet.proto.icmpv6) return h.receiveIcmp(now, p, u, payload, to_group);
            if (p.header.src.isUnspecified() or h.addresses.isAssigned(now, p.header.src)) {
                h.stats.not_ours += 1;
                return null;
            }
            if (std.mem.findScalar(u8, h.config.protocols, u.protocol) == null) {
                h.sendError(now, .{ .problem = .{
                    .code = .unrecognized_next_header,
                    .pointer = @intCast(u.named_at),
                } }, p.bytes, to_group);
                return null;
            }
            switch (u.protocol) {
                packet.proto.udp => {
                    if (payload.len < 8) return h.badChecksum();
                    const len = std.mem.readInt(u16, payload[4..6], .big);
                    // A zero checksum is not allowed (RFC 8200 section 8.1).
                    if (len < 8 or len > payload.len or std.mem.readInt(u16, payload[6..8], .big) == 0)
                        return h.badChecksum();
                    payload = payload[0..len];
                    if (!checksum.verify(p.header.src, p.header.dst, u.protocol, payload)) return h.badChecksum();
                },
                packet.proto.tcp => {
                    if (payload.len < 20 or !checksum.verify(p.header.src, p.header.dst, u.protocol, payload))
                        return h.badChecksum();
                },
                else => {},
            }
            return .{ .datagram = .{
                .src = p.header.src,
                .dst = p.header.dst,
                .protocol = u.protocol,
                .hop_limit = p.header.hop_limit,
                .traffic_class = p.header.traffic_class,
                .payload = payload,
                .packet = p.bytes,
                .link_multicast = to_group,
            } };
        }

        fn badChecksum(h: *Self) ?Event {
            h.stats.bad_checksum += 1;
            return null;
        }

        fn ignored(h: *Self) ?Event {
            h.stats.icmp_ignored += 1;
            return null;
        }

        fn receiveIcmp(h: *Self, now: u64, p: packet.Packet, u: packet.Upper, m: []const u8, to_group: bool) ?Event {
            const src = p.header.src;
            const dst = p.header.dst;
            if (m.len < icmpv6.header_len or !checksum.verify(src, dst, packet.proto.icmpv6, m)) return h.badChecksum();
            const kind: icmpv6.Type = @enumFromInt(m[0]);
            switch (kind) {
                .echo_request => {
                    if (src.isUnspecified() or m[1] != 0) return h.ignored();
                    if (m.len > max_packet - packet.header_len) return h.ignored();
                    const from = if (dst.isMulticast()) h.sourceFor(now, src, false) orelse return null else dst;
                    const out = h.scratch[packet.header_len..][0..m.len];
                    @memcpy(out, m);
                    out[0..4].* = .{ @intFromEnum(icmpv6.Type.echo_reply), 0, 0, 0 };
                    h.reply(h.sendIcmp(now, from, src, h.hop_limit, m.len, .{ .fragment = true }));
                    return null;
                },
                .echo_reply => {
                    if (src.isUnspecified() or m[1] != 0) return h.ignored();
                    return .{ .echo_reply = .{
                        .src = src,
                        .dst = dst,
                        .hop_limit = p.header.hop_limit,
                        .id = std.mem.readInt(u16, m[4..6], .big),
                        .sequence = std.mem.readInt(u16, m[6..8], .big),
                        .data = m[icmpv6.header_len..],
                    } };
                },
                .mld_query => {
                    if (!src.isLinkLocal() or p.header.hop_limit != 1 or u.router_alert != 0 or m.len < 24)
                        return h.ignored();
                    h.groups.query(now, h.rng(), m);
                    return null;
                },
                .mld_report => {
                    if (!src.isLinkLocal() or p.header.hop_limit != 1 or m.len < 24) return h.ignored();
                    h.groups.overheard(now, .{ .bytes = m[8..24].* });
                    return null;
                },
                .mld_done, .mldv2_report => return null, // for routers
                .router_solicitation, .router_advertisement, .neighbor_solicitation, .neighbor_advertisement, .redirect => {
                    switch (nd.parse(p.header, u.fragmented, m) orelse return h.ignored()) {
                        .solicitation => |ns| h.solicited(now, src, ns, dst.isMulticast()),
                        .advertisement => |na| h.advertised(now, na),
                        .router_advertisement => |ra| h.routerAdvertised(now, src, ra),
                        .redirect => |r| h.redirected(now, src, r),
                    }
                    return null;
                },
                else => {
                    if (!kind.isError() or to_group) return h.ignored();
                    return h.receiveError(now, src, m);
                },
            }
        }

        fn receiveError(h: *Self, now: u64, from: Address, m: []const u8) ?Event {
            const r = icmpv6.Report.parse(m) orelse return h.ignored();
            const src: Address = .{ .bytes = r.invoking[8..24].* };
            const dst: Address = .{ .bytes = r.invoking[24..40].* };
            // Only about packets we can have sent.
            if (!h.addresses.isAssigned(now, src) or h.destinations.find(dst) == null and !dst.isMulticast())
                return h.ignored();
            if (r.type == .packet_too_big) {
                if (r.value < packet.min_mtu) return h.ignored(); // RFC 8201 section 4
                _ = h.destinations.tooBig(now, dst, r.value, h.link_mtu);
            }
            return h.failure(from, r, src, dst) orelse h.ignored();
        }

        fn failure(h: *Self, from: Address, r: icmpv6.Report, src: Address, dst: Address) ?Event {
            _ = h;
            const upper = packet.skim(r.invoking) orelse return null;
            if (!upper.first_fragment or upper.offset == r.invoking.len) return null;
            return .{ .failure = .{
                .from = from,
                .type = r.type,
                .code = r.code,
                .value = r.value,
                .src = src,
                .dst = dst,
                .protocol = upper.protocol,
                .payload = r.invoking[upper.offset..],
            } };
        }

        // ---- neighbor discovery ----

        fn learned(h: *Self, now: u64, addr: Address, lladdr: Mac) void {
            if (h.addresses.find(addr) != null) return; // a forgery, or our own coming back
            if (h.neighbors.learn(now, addr, lladdr)) h.release(now, addr);
        }

        fn solicited(h: *Self, now: u64, src: Address, ns: nd.Solicitation, multicast: bool) void {
            switch (h.addresses.solicited(now, h.rng(), ns.target, src, ns.nonce, h.neighbors.retrans_ms)) {
                .not_ours, .ignore => {},
                .answer => {
                    if (!src.isUnspecified()) {
                        if (ns.source_lladdr) |lladdr| h.learned(now, src, lladdr);
                    }
                    const to: Address = if (src.isUnspecified()) .all_nodes else src;
                    // Whoever asked by unicast has the link-layer address already.
                    const lladdr: ?Mac = if (multicast) h.mac() else null;
                    const m = nd.writeAdvertisement(h.scratch[packet.header_len..][0..nd.max_written], ns.target, lladdr, !src.isUnspecified());
                    h.reply(h.sendIcmp(now, ns.target, to, 255, m.len, .{}));
                },
            }
        }

        fn advertised(h: *Self, now: u64, na: nd.Advertisement) void {
            if (h.addresses.advertised(now, h.rng(), na.target, h.neighbors.retrans_ms)) return;
            const result = h.neighbors.advertised(now, na);
            if (result.resolved) h.release(now, na.target);
            if (result.router_lost) {
                _ = h.routers.update(now, na.target, 0);
                h.destinations.forgetNextHop(na.target);
            }
        }

        fn routerAdvertised(h: *Self, now: u64, src: Address, ra: nd.RouterAdvertisement) void {
            if (h.addresses.find(src) != null) return; // a forgery: this node is no router
            const changed = h.routers.update(now, src, now +| @as(u64, ra.lifetime_s) * 1000);
            if (changed) {
                h.destinations.forgetNextHop(src);
                h.destinations.forgetChoices();
            }
            if (ra.lifetime_s != 0) h.solicitations_left = 0; // section 6.3.7
            if (ra.hop_limit >= h.config.min_hop_limit) h.hop_limit = ra.hop_limit;
            // The most a router may advertise is an hour (section 6.2.1).
            if (ra.reachable_ms != 0 and ra.reachable_ms <= 3_600_000 and ra.reachable_ms != h.base_reachable_ms) {
                h.base_reachable_ms = ra.reachable_ms;
                h.drawReachable(now);
            }
            // Bounded, so that no advertisement makes this node flood the link or wait for hours.
            if (ra.retrans_ms != 0) h.neighbors.retrans_ms = std.math.clamp(ra.retrans_ms, 100, 60_000);
            if (ra.mtu) |mtu| if (mtu >= packet.min_mtu and mtu <= @max(h.config.mtu, packet.min_mtu)) {
                h.link_mtu = @intCast(@min(mtu, max_mtu));
            };
            if (ra.source_lladdr) |lladdr| h.learned(now, src, lladdr);
            if (h.neighbors.find(src)) |e| e.is_router = true;

            var it = ra.prefixes();
            while (it.next()) |info| {
                if (info.prefix.addr.isMulticast()) continue;
                if (info.on_link and !info.prefix.addr.isLinkLocal()) {
                    if (h.prefixes.update(now, info.prefix, route.until(now, info.valid_s)))
                        h.destinations.forgetChoices();
                }
                h.addresses.advertisedPrefix(now, h.rng(), info, src, h.neighbors.retrans_ms);
            }
        }

        fn redirected(h: *Self, now: u64, src: Address, r: nd.Redirect) void {
            if (h.addresses.find(r.target) != null or h.addresses.find(r.destination) != null) return;
            // Section 8.1: only from the router now used for that destination.
            const e = h.destinations.find(r.destination) orelse return;
            const hop = e.next_hop orelse return;
            if (!hop.eql(src)) return;
            e.next_hop = r.target;
            e.redirected = true;
            if (r.target_lladdr) |lladdr| h.learned(now, r.target, lladdr);
            if (!r.target.eql(r.destination)) if (h.neighbors.find(r.target)) |n| {
                n.is_router = true;
            };
        }

        // ---- time ----

        /// Do what is due at `now`. Call until it returns null, and take frames in between if
        /// `nextFrame` has any: with no frame free, timers wait.
        pub fn poll(h: *Self, now: u64) ?Event {
            while (true) {
                if (h.failedFrame()) |event| return event;
                while (h.routers.expire(now)) |addr| h.destinations.forgetNextHop(addr);
                if (h.prefixes.expire(now)) h.destinations.forgetChoices();
                if (now >= h.redraw_at) h.drawReachable(now);
                if (h.freeFrames() == 0) return null;
                if (!h.step(now)) return null;
            }
        }

        /// One thing that may need one frame. False: nothing was due.
        fn step(h: *Self, now: u64) bool {
            var first: [icmpv6.max_invoking]u8 = undefined;
            if (h.addresses.disabled) return false;
            if (h.reassembler.expire(now, &first)) |expired| {
                if (expired.first) |bytes| h.sendError(now, .reassembly_timeout, bytes, expired.link_multicast);
                return true;
            }
            var message: [Groups.max_message]u8 = undefined;
            if (h.groups.poll(now, h.rng(), &message)) |report| {
                h.reply(h.sendReport(now, report));
                return true;
            }
            if (h.addresses.poll(now, h.rng(), h.neighbors.retrans_ms)) |action| {
                switch (action) {
                    // Without room for the group only its MLD report is missing, which matters
                    // behind a snooping switch; `receive` takes the group's packets anyway.
                    .join => |addr| h.groups.join(now, addr.solicitedNode()) catch {},
                    .leave => |addr| h.groups.leave(now, addr.solicitedNode()),
                    .probe => |p| {
                        const m = nd.writeSolicitation(h.scratch[packet.header_len..][0..nd.max_written], p.target, null, p.nonce);
                        h.reply(h.sendIcmp(now, .unspecified, p.target.solicitedNode(), 255, m.len, .{}));
                    },
                    .assigned => |origin| if (origin == .link_local) {
                        h.groups.announceAll(now);
                        h.solicitations_left = max_solicitations;
                        h.solicit_at = now;
                    },
                }
                return true;
            }
            if (h.solicitations_left != 0 and now >= h.solicit_at) {
                h.solicitations_left -= 1;
                h.solicit_at = now +| solicitation_interval_ms;
                const from = h.addresses.linkLocal();
                const m = nd.writeRouterSolicitation(h.scratch[packet.header_len..][0..nd.max_written], if (from == null) null else h.mac());
                h.reply(h.sendIcmp(now, from orelse .unspecified, .all_routers, 255, m.len, .{}));
                return true;
            }
            if (h.neighbors.poll(now)) |action| {
                switch (action) {
                    .failed => |addr| h.destinations.forgetNextHop(addr),
                    .solicit => |s| h.solicit(now, s.target, s.mac),
                }
                return true;
            }
            return false;
        }

        fn solicit(h: *Self, now: u64, target: Address, to: ?Mac) void {
            // Section 7.2.2: from the address of the packet that asks, when there is one.
            const from = for (&h.frames) |*f| {
                if (f.state != .waiting or !f.next_hop.eql(target)) continue;
                const src: Address = .{ .bytes = f.bytes[ethernet_header_len + 8 ..][0..16].* };
                if (h.addresses.isAssigned(now, src)) break src;
            } else h.sourceFor(now, target, false) orelse return;
            const m = nd.writeSolicitation(h.scratch[packet.header_len..][0..nd.max_written], target, h.mac(), null);
            const len = m.len;
            if (to == null) {
                h.reply(h.sendIcmp(now, from, target.solicitedNode(), 255, len, .{}));
                return;
            }
            // A probe goes to the address being probed, not through `use`, which would count
            // it as traffic.
            const frame = h.takeFrame() orelse return;
            std.mem.writeInt(u16, m[2..4], checksum.compute(from, target, packet.proto.icmpv6, m), .big);
            (packet.Header{
                .payload_len = @intCast(len),
                .next_header = packet.proto.icmpv6,
                .hop_limit = 255,
                .src = from,
                .dst = target,
            }).write(h.scratch[0..packet.header_len]);
            @memcpy(frame.bytes[ethernet_header_len..][0 .. packet.header_len + len], h.scratch[0 .. packet.header_len + len]);
            h.queue(frame, packet.header_len + len, target, to);
        }

        /// MLD goes out with hop limit 1 and a Router Alert (RFC 9777 section 5), from the
        /// link-local address or none.
        fn sendReport(h: *Self, now: u64, r: mld.Report) SendError!void {
            const src: Address = h.addresses.linkLocal() orelse .unspecified;
            const options = [8]u8{ packet.proto.icmpv6, 0, 5, 2, 0, 0, 1, 0 };
            std.mem.writeInt(u16, r.message[2..4], checksum.compute(src, r.dst, packet.proto.icmpv6, r.message), .big);
            h.scratch[packet.header_len..][0..options.len].* = options;
            @memcpy(h.scratch[packet.header_len + options.len ..][0..r.message.len], r.message);
            return h.transmit(now, .{
                .next_header = packet.proto.hop_by_hop,
                .hop_limit = 1,
                .src = src,
                .dst = r.dst,
            }, options.len + r.message.len, .{});
        }

        /// Whether `f` waits for a neighbor that did not answer (section 7.2.2), or that had to
        /// make room for others: either way the cache has no entry for it any more.
        fn waitsInVain(h: *const Self, f: *const Frame) bool {
            return f.state == .waiting and !h.neighbors.has(f.next_hop);
        }

        /// Hand back one frame that waits in vain.
        fn failedFrame(h: *Self) ?Event {
            for (&h.frames) |*f| {
                if (!h.waitsInVain(f)) continue;
                f.state = .free;
                const invoking = f.bytes[ethernet_header_len..f.len];
                const src: Address = .{ .bytes = invoking[8..24].* };
                const dst: Address = .{ .bytes = invoking[24..40].* };
                return h.failure(src, .{
                    .type = .destination_unreachable,
                    .code = @intFromEnum(icmpv6.Unreachable.address),
                    .value = 0,
                    .invoking = invoking,
                }, src, dst) orelse continue;
            }
            return null;
        }

        /// When `poll` next has something to do; null when never. May lie in the past.
        pub fn nextDeadline(h: *const Self) ?u64 {
            for (&h.frames) |*f| if (h.waitsInVain(f)) return 0;
            var min: u64 = h.redraw_at;
            if (h.addresses.disabled) return min;
            const parts = [_]?u64{
                h.reassembler.nextDeadline(),
                h.groups.nextDeadline(),
                h.addresses.nextDeadline(h.neighbors.retrans_ms),
                h.neighbors.nextDeadline(),
                h.routers.nextDeadline(),
                h.prefixes.nextDeadline(),
                if (h.solicitations_left != 0) h.solicit_at else null,
            };
            for (parts) |part| if (part) |at| {
                min = @min(min, at);
            };
            return min;
        }
    };
}
