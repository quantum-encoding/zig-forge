//! The DHCPv4 client: a state machine that is given frames and the time, and gives back frames to
//! send and events to act on (RFC 2131 section 4.4; address checks of RFC 5227 section 2.1).
//!
//! It works on whole Ethernet frames because it has to talk before the host has an address.

const std = @import("std");
const ip4 = @import("ip4.zig");
const text = @import("text.zig");
const message = @import("message.zig");
const frame = @import("frame.zig");
const Address = ip4.Address;
const Mac = ip4.Mac;
const code = message.code;

pub const never = std.math.maxInt(u64);
const second = 1000;

/// Up to `n` values. What does not fit is left out.
pub fn List(comptime T: type, comptime n: usize) type {
    return struct {
        items: [n]T = undefined,
        len: u8 = 0,

        pub fn slice(l: *const @This()) []const T {
            return l.items[0..l.len];
        }
        pub fn add(l: *@This(), v: T) void {
            if (l.len == n) return;
            l.items[l.len] = v;
            l.len += 1;
        }
    };
}

/// What to configure. Every value has been checked: see `readLease`.
pub const Lease = struct {
    address: Address,
    /// Prefix length of the subnet.
    len: u6,
    server: Address,
    /// Where the server, or the relay on the way to it, was heard.
    server_mac: Mac = @splat(0),
    /// On the caller's clock; `never` for a lease without end.
    renew_at: u64,
    rebind_at: u64,
    expires_at: u64,
    /// Seconds, as granted.
    seconds: u32,
    /// Empty when the server sent classless routes, which replace them (RFC 3442).
    routers: List(Address, 4) = .{},
    /// A gateway of 0.0.0.0 means the destination is on the link.
    routes: List(message.Route, 16) = .{},
    dns: List(Address, 4) = .{},
    ntp: List(Address, 4) = .{},
    domain: ?text.Name = null,
    search: List(text.Name, 6) = .{},
    host_name: ?text.Name = null,
    mtu: ?u16 = null,
};

pub const Identifier = union(enum) {
    /// Hardware type and address, what most clients send.
    mac,
    /// RFC 4361: the same identity in DHCPv4 and DHCPv6, across interfaces.
    duid: struct { iaid: [4]u8, duid: []const u8 },
    /// At least 2 octets.
    bytes: []const u8,
    none,
};

pub const max_identifier = 135;

pub const Options = struct {
    mac: Mac,
    identifier: Identifier = .mac,
    /// One label or a name; sent to the server.
    host_name: ?[]const u8 = null,
    vendor_class: ?[]const u8 = null,
    /// RFC 7844: send nothing that identifies the machine beyond its MAC address, which the
    /// caller should have made random. Overrides the three above.
    anonymous: bool = false,
    /// Ask for broadcast answers. Only for links that do not deliver a frame to this MAC while
    /// the host has no address.
    broadcast: bool = false,
    /// Listen this long for more offers after the first one that is acceptable.
    collect_ms: u32 = 0,
    /// Among collected offers, take this server's.
    preferred: ?Address = null,
    /// When not empty, only these servers are listened to. A server's address can be forged.
    servers: []const Address = &.{},
    /// ARP probes before an address is used; 0 for none.
    probes: u8 = 3,
    probe_interval_ms: u32 = 200,
    /// Seconds. Shorter leases are not accepted: they would make the client a source of traffic.
    min_lease: u32 = 60,
    /// Take routes other than the default route from the server. With a VPN, `false` keeps the
    /// DHCP server from steering traffic around it.
    static_routes: bool = true,
};

pub const Lost = enum {
    expired,
    /// The server said no.
    refused,
    /// By `release`.
    released,
    /// By `start` without a previous address.
    abandoned,
    /// DHCPv6 only: another host has the address.
    conflict,
};

pub const Event = union(enum) {
    /// Configure this. Also after a renewal that changed something other than the times.
    bound: *const Lease,
    /// Only the times are new.
    renewed: *const Lease,
    /// Stop using the address at once.
    lost: struct { lease: *const Lease, why: Lost },
    /// Another host uses the address the server gave out.
    conflict: struct { address: Address, mac: Mac },
};

pub const Output = union(enum) { send: []const u8, event: Event };

pub const State = enum { idle, waiting, selecting, requesting, rebooting, checking, bound, renewing, rebinding };

const Send = enum { discover, request, decline, release, probe, announce };

pub const Client = struct {
    options: Options,
    random: std.Random,
    state: State = .idle,
    /// Of `state`.
    deadline: u64 = never,
    announce_at: u64 = never,
    announced: u8 = 0,
    xid: u32 = 0,
    /// When the first message of this exchange went out: leases count from there.
    asked_at: u64 = 0,
    started_at: u64 = 0,
    tries: u8 = 0,
    /// Refusals and conflicts in a row.
    setbacks: u8 = 0,
    offer: ?Lease = null,
    /// The address to ask for again.
    previous: ?Address = null,
    /// Valid from `checking` on, and after a loss until the next offer is taken.
    lease: Lease = undefined,
    held: bool = false,
    clash: struct { address: Address, mac: Mac } = undefined,

    to_send: std.enums.EnumSet(Send) = .empty,
    events: struct { lost: ?Lost = null, conflict: bool = false, bound: bool = false, renewed: bool = false } = .{},

    /// `random` must be cryptographic: transaction ids are what a forged answer has to guess.
    /// Slices in `options` must outlive the client.
    pub fn init(options: Options, random: std.Random) error{InvalidOptions}!Client {
        switch (options.identifier) {
            .duid => |d| if (d.duid.len < 3 or d.duid.len > 130) return error.InvalidOptions,
            .bytes => |b| if (b.len < 2 or b.len > max_identifier) return error.InvalidOptions,
            .mac, .none => {},
        }
        if (options.host_name) |h| if (!text.valid(h)) return error.InvalidOptions;
        if (options.vendor_class) |v| if (v.len == 0 or v.len > 128) return error.InvalidOptions;
        if (options.min_lease == 0) return error.InvalidOptions;
        return .{ .options = options, .random = random };
    }

    /// Begin, or begin again when the link came back. With `previous`, first ask whether that
    /// address is still good (INIT-REBOOT); an anonymous client does this only when the caller is
    /// sure that the network is the same (RFC 7844 section 3.3). An address in use then stays in
    /// use until an event says otherwise, and is the one asked for. Without `previous`, an address
    /// in use is given up.
    pub fn start(c: *Client, now: u64, previous: ?Address) void {
        c.to_send = .empty;
        c.setbacks = 0;
        if (c.held and previous == null) c.lose(.abandoned);
        c.previous = if (c.held) c.lease.address else if (previous) |p| (if (p.isHost()) p else null) else null;
        c.begin(now);
    }

    /// Give the address back.
    pub fn release(c: *Client) void {
        // While the address is being checked, the server has given it out already.
        if (c.held or c.state == .checking) {
            if (c.held) c.lose(.released) else c.to_send = .empty;
            c.to_send.insert(.release);
            c.xid = c.random.int(u32);
        }
        c.enter(.idle, never);
    }

    /// When `poll` wants to be called next.
    pub fn nextDeadline(c: *const Client) u64 {
        const e = c.events;
        if (c.to_send.count() != 0 or e.lost != null or e.conflict or e.bound or e.renewed) return 0;
        return @min(c.deadline, c.announce_at);
    }

    /// Call after `start`, `receive`, `release` and at `nextDeadline`, until it returns null.
    /// Frames are written to `buf`; events are valid until the next call.
    pub fn poll(c: *Client, now: u64, buf: *[frame.max_frame]u8) ?Output {
        while (true) {
            if (c.events.lost) |why| {
                c.events.lost = null;
                return .{ .event = .{ .lost = .{ .lease = &c.lease, .why = why } } };
            }
            if (c.events.conflict) {
                c.events.conflict = false;
                return .{ .event = .{ .conflict = .{ .address = c.clash.address, .mac = c.clash.mac } } };
            }
            if (c.events.bound) {
                c.events.bound = false;
                c.events.renewed = false;
                return .{ .event = .{ .bound = &c.lease } };
            }
            if (c.events.renewed) {
                c.events.renewed = false;
                return .{ .event = .{ .renewed = &c.lease } };
            }
            inline for (comptime std.enums.values(Send)) |s| if (c.to_send.contains(s)) {
                c.to_send.remove(s);
                return .{ .send = c.write(now, s, buf) };
            };
            if (now >= c.announce_at) {
                c.announced += 1;
                c.announce_at = if (c.announced < 2) now + 2 * second else never;
                c.to_send.insert(.announce);
            } else if (now >= c.deadline) {
                c.expire(now);
            } else return null;
        }
    }

    fn enter(c: *Client, state: State, deadline: u64) void {
        c.state = state;
        c.deadline = deadline;
        c.tries = 0;
    }

    /// A new exchange.
    fn open(c: *Client, now: u64, state: State) void {
        c.xid = c.random.int(u32);
        c.asked_at = now;
        c.enter(state, never);
        c.transmit(now);
    }

    fn begin(c: *Client, now: u64) void {
        c.started_at = now;
        c.offer = null;
        c.open(now, if (c.previous != null) .rebooting else .selecting);
    }

    fn transmit(c: *Client, now: u64) void {
        c.to_send.insert(if (c.state == .selecting) .discover else .request);
        c.tries +|= 1;
        c.deadline = switch (c.state) {
            // Half of what is left, but at least a minute, and never past the next step.
            .renewing => @min(now + @max((c.lease.rebind_at -| now) / 2, 60 * second), c.lease.rebind_at),
            .rebinding => @min(now + @max((c.lease.expires_at -| now) / 2, 60 * second), c.lease.expires_at),
            // 4, 8, 16, 32, 64 seconds, plus or minus one.
            else => now + (@as(u64, 4) << @intCast(@min(c.tries - 1, 4))) * second - second + c.random.uintLessThan(u64, 2 * second),
        };
    }

    fn lose(c: *Client, why: Lost) void {
        c.held = false;
        c.events = .{ .lost = why };
        c.to_send = .empty;
        c.announce_at = never;
    }

    /// Start over later; the more often it went wrong, the later.
    fn setBack(c: *Client, now: u64, least: u64) void {
        c.setbacks +|= 1;
        const wait = @as(u64, 1) << @intCast(@min(c.setbacks - 1, 6));
        c.enter(.waiting, now + @max(least, wait * second));
    }

    fn expire(c: *Client, now: u64) void {
        switch (c.state) {
            .idle => c.deadline = never,
            .waiting => c.begin(now),
            .selecting => if (c.offer != null) c.take(now) else c.transmit(now),
            .requesting, .rebooting => {
                if (c.tries < @as(u8, if (c.state == .requesting) 4 else 2)) return c.transmit(now);
                // No answer: a lease that still runs may be used to its end (RFC 2131 section 3.2).
                if (c.held) return c.enter(.bound, c.lease.renew_at);
                c.previous = null;
                c.begin(now);
            },
            .checking => if (c.tries < c.options.probes) {
                c.tries += 1;
                c.to_send.insert(.probe);
                c.deadline = now + c.options.probe_interval_ms;
            } else c.bind(now),
            .bound, .renewing, .rebinding => {
                if (now >= c.lease.expires_at) {
                    c.lose(.expired);
                    c.previous = null;
                    c.begin(now);
                } else if (now >= c.lease.rebind_at and c.state != .rebinding) {
                    c.open(now, .rebinding);
                } else if (c.state == .bound) {
                    c.open(now, .renewing);
                } else c.transmit(now);
            },
        }
    }

    /// Ask for the offered address, in the same exchange.
    fn take(c: *Client, now: u64) void {
        c.asked_at = now;
        c.enter(.requesting, never);
        c.transmit(now);
    }

    fn bind(c: *Client, now: u64) void {
        c.setbacks = 0;
        c.held = true;
        c.previous = c.lease.address;
        c.events.bound = true;
        c.enter(.bound, c.lease.renew_at);
        c.announced = 0;
        c.announce_at = now;
    }

    /// Hand in every frame the interface receives, or only ARP and UDP to port 68.
    pub fn receive(c: *Client, now: u64, bytes: []const u8, checksum: frame.Checksum) void {
        switch (frame.parse(bytes, checksum) orelse return) {
            .arp => |a| c.receiveArp(now, a),
            .udp => |u| {
                if (u.src_port != message.server_port or u.dst_port != message.client_port) return;
                if (!std.mem.eql(u8, &u.dst_mac, &c.options.mac) and !std.mem.eql(u8, &u.dst_mac, &ip4.broadcast_mac)) return;
                const m = message.Message.parse(u.payload) catch return;
                c.receiveMessage(now, &m, u.src_mac);
            },
        }
    }

    fn receiveArp(c: *Client, now: u64, a: frame.Arp) void {
        if (c.state != .checking or std.mem.eql(u8, &a.sender_mac, &c.options.mac)) return;
        const uses = a.sender.eql(c.lease.address);
        const probes = a.op == .request and a.sender.isZero() and a.target.eql(c.lease.address);
        if (!uses and !probes) return;
        c.clash = .{ .address = c.lease.address, .mac = a.sender_mac };
        c.events.conflict = true;
        c.to_send = .empty;
        c.to_send.insert(.decline);
        c.previous = null;
        // At least ten seconds (RFC 2131 section 3.1), a minute when it keeps happening.
        c.setBack(now, if (c.setbacks < 10) 10 * second else 60 * second);
    }

    fn receiveMessage(c: *Client, now: u64, m: *const message.Message, from: Mac) void {
        const h = &m.header;
        if (h.op != message.op_reply or h.xid != c.xid) return;
        const mac = h.mac() orelse return;
        if (!std.mem.eql(u8, &mac, &c.options.mac)) return;
        // A server that echoes the identifier must echo ours (RFC 6842).
        var mine: [max_identifier]u8 = undefined;
        var echoed: [max_identifier]u8 = undefined;
        if (m.options.get(code.client_id, &echoed) catch return) |e| {
            if (!std.mem.eql(u8, e, c.identifier(&mine) orelse return)) return;
        }
        const server = (m.options.address(code.server_id) catch return) orelse return;
        if (!server.isHost()) return;
        if (c.options.servers.len != 0) {
            for (c.options.servers) |s| {
                if (s.eql(server)) break;
            } else return;
        }

        switch (m.type) {
            .offer => {
                if (c.state != .selecting) return;
                var l = readLease(m, server, now, &c.options) catch return;
                l.server_mac = from;
                if (c.offer != null) {
                    const p = c.options.preferred orelse return;
                    if (c.offer.?.server.eql(p) or !server.eql(p)) return;
                    c.offer = l;
                    return;
                }
                c.offer = l;
                if (c.options.collect_ms == 0) c.take(now) else c.deadline = @min(c.deadline, now + c.options.collect_ms);
            },
            .ack => {
                const want: Address = switch (c.state) {
                    .requesting => if (server.eql(c.offer.?.server)) c.offer.?.address else return,
                    .rebooting => c.previous.?,
                    .renewing => if (server.eql(c.lease.server)) c.lease.address else return,
                    .rebinding => c.lease.address,
                    else => return,
                };
                if (!h.yiaddr.eql(want)) return;
                var l = readLease(m, server, c.asked_at, &c.options) catch return;
                l.server_mac = from;
                if (c.held) {
                    if (sameSettings(&c.lease, &l)) c.events.renewed = true else c.events.bound = true;
                    c.lease = l;
                    c.enter(.bound, l.renew_at);
                    return;
                }
                c.lease = l;
                c.enter(.checking, now);
            },
            .nak => {
                switch (c.state) {
                    .requesting => if (!server.eql(c.offer.?.server)) return,
                    .renewing => if (!server.eql(c.lease.server)) return,
                    .rebooting, .rebinding => {},
                    else => return,
                }
                if (c.held) c.lose(.refused);
                c.previous = null;
                c.setBack(now, 0);
            },
            else => {},
        }
    }

    /// The client identifier as sent, null when none is.
    pub fn identifier(c: *const Client, buf: *[max_identifier]u8) ?[]const u8 {
        const kind: Identifier = if (c.options.anonymous) .mac else c.options.identifier;
        switch (kind) {
            .none => return null,
            .mac => {
                buf[0] = 1;
                buf[1..7].* = c.options.mac;
                return buf[0..7];
            },
            .bytes => |b| {
                @memcpy(buf[0..b.len], b);
                return buf[0..b.len];
            },
            .duid => |d| {
                buf[0] = 255;
                buf[1..5].* = d.iaid;
                @memcpy(buf[5..][0..d.duid.len], d.duid);
                return buf[0 .. 5 + d.duid.len];
            },
        }
    }

    fn write(c: *Client, now: u64, what: Send, buf: *[frame.max_frame]u8) []const u8 {
        const mac = c.options.mac;
        switch (what) {
            .probe => return frame.writeArp(buf[0..42], .{ .op = .request, .sender_mac = mac, .sender = .zero, .target = c.lease.address }),
            .announce => return frame.writeArp(buf[0..42], .{ .op = .request, .sender_mac = mac, .sender = c.lease.address, .target = c.lease.address }),
            else => {},
        }
        const using = what == .release or (what == .request and (c.state == .renewing or c.state == .rebinding));
        const unicast = what == .release or (what == .request and c.state == .renewing);
        var chaddr: [16]u8 = @splat(0);
        chaddr[0..6].* = mac;
        var w: message.Writer = .init(buf[frame.headers..], .{
            .op = message.op_request,
            .xid = c.xid,
            .secs = if (what == .discover or what == .request) @intCast(@min((now -| c.started_at) / second, 0xffff)) else 0,
            .broadcast = c.options.broadcast and !using and what != .decline,
            .ciaddr = if (using) c.lease.address else .zero,
            .chaddr = chaddr,
        });

        var set: Set = .{};
        const kind: message.Type = switch (what) {
            .discover => .discover,
            .request => .request,
            .decline => .decline,
            .release => .release,
            else => unreachable,
        };
        const kind_octet = [1]u8{@intFromEnum(kind)};
        set.add(code.message_type, &kind_octet);
        var id_buf: [max_identifier]u8 = undefined;
        if (c.identifier(&id_buf)) |id| set.add(code.client_id, id);

        const asked: ?Address = switch (what) {
            .discover => if (c.options.anonymous) null else c.previous,
            .request => switch (c.state) {
                .requesting => c.offer.?.address,
                .rebooting => c.previous,
                else => null,
            },
            .decline => c.lease.address,
            else => null,
        };
        if (asked) |*a| set.add(code.requested_ip, &a.bytes);
        const server: ?Address = switch (what) {
            .request => if (c.state == .requesting) c.offer.?.server else null,
            .decline, .release => c.lease.server,
            else => null,
        };
        if (server) |*s| set.add(code.server_id, &s.bytes);

        // Classless routes come before the router (RFC 3442).
        var all = [_]u8{ code.mask, code.classless_routes, code.routers, code.dns, code.domain, code.domain_search, code.mtu, code.ntp, code.t1, code.t2, code.host_name };
        const wanted: []u8 = if (c.options.anonymous) all[0..5] else &all;
        const size = std.mem.toBytes(std.mem.nativeToBig(u16, message.max_len + 28));
        if (what == .discover or what == .request) {
            if (c.options.anonymous) {
                c.random.shuffle(u8, wanted);
                const r = std.mem.indexOfScalar(u8, wanted, code.routers).?;
                const s = std.mem.indexOfScalar(u8, wanted, code.classless_routes).?;
                if (r < s) std.mem.swap(u8, &wanted[r], &wanted[s]);
            } else {
                set.add(code.max_size, &size);
                if (c.options.host_name) |n| set.add(code.host_name, n);
                if (c.options.vendor_class) |v| set.add(code.vendor_class, v);
            }
            set.add(code.parameters, wanted);
        }
        if (c.options.anonymous) c.random.shuffle(Set.Item, set.items[0..set.len]);
        // At most 700 octets, and the buffer has 1472.
        for (set.items[0..set.len]) |o| w.put(o.code, o.data) catch {};
        const payload = w.finish();
        return frame.wrapUdp(buf, .{
            .src_mac = mac,
            .dst_mac = if (unicast) c.lease.server_mac else ip4.broadcast_mac,
            .src = if (using) c.lease.address else .zero,
            .dst = if (unicast) c.lease.server else .broadcast,
            .src_port = message.client_port,
            .dst_port = message.server_port,
            .payload = payload,
        });
    }
};

const Set = struct {
    const Item = struct { code: u8, data: []const u8 };
    items: [10]Item = undefined,
    len: usize = 0,

    fn add(s: *Set, c: u8, data: []const u8) void {
        s.items[s.len] = .{ .code = c, .data = data };
        s.len += 1;
    }
};

/// The settings in an offer or acknowledgement, each checked:
/// - the address is one a host can have, inside its subnet;
/// - the lease lasts at least `min_lease`, and T1 < T2 < lease, else the defaults count;
/// - gateways and servers are addresses of hosts, names are plain (`text.zig`), the MTU is at
///   least 576, routes do not lead to loopback or multicast addresses.
/// An optional value that fails is left out. The rest decides whether the message is usable.
pub fn readLease(m: *const message.Message, server: Address, from: u64, o: *const Options) message.Error!Lease {
    const op = &m.options;
    const address = m.header.yiaddr;
    if (!address.isHost() or address.eql(server)) return error.Malformed;
    const seconds = try op.int32(code.lease_time) orelse return error.Malformed;
    if (seconds < o.min_lease) return error.Malformed;

    var l: Lease = .{ .address = address, .len = undefined, .server = server, .seconds = seconds, .renew_at = never, .rebind_at = never, .expires_at = never };
    l.len = if (try op.address(code.mask)) |mask| ip4.maskLen(mask) orelse return error.Malformed else classful(address);
    if (l.len < 8 or !ip4.Net.of(address, l.len).hasHost(address)) return error.Malformed;
    if (seconds != std.math.maxInt(u32)) {
        const lease = @as(u64, seconds) * second;
        var t1 = lease / 2;
        var t2 = lease / 8 * 7;
        if (op.int32(code.t1) catch null) |a| if (op.int32(code.t2) catch null) |b| {
            // Renewing sooner than half the shortest lease would only make traffic.
            if (a >= @max(o.min_lease / 2, 1) and a < b and b < seconds) {
                t1 = @as(u64, a) * second;
                t2 = @as(u64, b) * second;
            }
        };
        l.renew_at = from +| t1;
        l.rebind_at = from +| t2;
        l.expires_at = from +| lease;
    }

    var buf: [message.max_len]u8 = undefined;
    readAddresses(op, code.dns, &l.dns);
    readAddresses(op, code.ntp, &l.ntp);
    var found: [32]message.Route = undefined;
    const routes = blk: {
        const data = op.get(code.classless_routes, &buf) catch null orelse break :blk null;
        break :blk message.readRoutes(data, &found) catch null;
    };
    if (routes) |list| {
        for (list) |r| {
            if (!r.via.isZero() and !r.via.isHost()) continue;
            if (r.to.len != 0 and (!r.to.base.isHost() or r.to.len < 4)) continue;
            if (r.to.len != 0 and !o.static_routes) continue;
            l.routes.add(r);
        }
    } else readAddresses(op, code.routers, &l.routers);

    if (op.get(code.domain, &buf) catch null) |t| l.domain = .from(t);
    if (op.get(code.host_name, &buf) catch null) |t| l.host_name = .from(t);
    if (op.get(code.domain_search, &buf) catch null) |t| {
        const names = text.readNames(t, true, &l.search.items) catch l.search.items[0..0];
        l.search.len = @intCast(names.len);
    }
    if (op.int16(code.mtu) catch null) |v| if (v >= 576) {
        l.mtu = v;
    };
    return l;
}

fn readAddresses(o: *const message.Options, c: u8, out: *List(Address, 4)) void {
    var buf: [message.max_len]u8 = undefined;
    const v = o.get(c, &buf) catch null orelse return;
    if (v.len % 4 != 0) return;
    var at: usize = 0;
    while (at < v.len) : (at += 4) {
        const a: Address = .{ .bytes = v[at..][0..4].* };
        if (a.isHost()) out.add(a);
    }
}

/// Without a subnet mask, the class of the address decides (RFC 950).
fn classful(a: Address) u6 {
    return if (a.bytes[0] < 128) 8 else if (a.bytes[0] < 192) 16 else 24;
}

fn sameSettings(a: *const Lease, b: *const Lease) bool {
    return a.address.eql(b.address) and a.len == b.len and a.mtu == b.mtu and
        std.mem.eql(u8, std.mem.sliceAsBytes(a.routers.slice()), std.mem.sliceAsBytes(b.routers.slice())) and
        std.mem.eql(u8, std.mem.sliceAsBytes(a.dns.slice()), std.mem.sliceAsBytes(b.dns.slice())) and
        std.mem.eql(u8, std.mem.sliceAsBytes(a.ntp.slice()), std.mem.sliceAsBytes(b.ntp.slice())) and
        sameRoutes(a.routes.slice(), b.routes.slice()) and
        sameName(&a.domain, &b.domain) and sameName(&a.host_name, &b.host_name) and
        a.search.len == b.search.len and for (a.search.slice(), b.search.slice()) |*x, *y|
    {
        if (!std.mem.eql(u8, x.slice(), y.slice())) break false;
    } else true;
}

fn sameRoutes(a: []const message.Route, b: []const message.Route) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x.to.len != y.to.len or !x.to.base.eql(y.to.base) or !x.via.eql(y.via)) return false;
    return true;
}

fn sameName(a: *const ?text.Name, b: *const ?text.Name) bool {
    const x: []const u8 = if (a.*) |*n| n.slice() else "";
    const y: []const u8 = if (b.*) |*n| n.slice() else "";
    return std.mem.eql(u8, x, y);
}
