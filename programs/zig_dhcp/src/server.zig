//! The DHCPv4 server: given a message, it gives back the answer (RFC 2131 section 4.3). A lease
//! is in the journal before it is acknowledged.
//!
//! What it does about hostile clients: a binding is never taken from the client that has it; an
//! offer costs memory only, and can be reused two seconds later when the pool is full; the
//! hardware address in a message must be the one that sent it, and only the one that got a lease
//! can give it back or change it for another; when a pool is nearly full, first leases are short;
//! at most a quarter of a pool can be marked as in use by others; answers go only to the network
//! that they are for. A client can still take many addresses by changing its hardware address with
//! each: only the switch can stop that.

const std = @import("std");
const ip4 = @import("ip4.zig");
const text = @import("text.zig");
const message = @import("message.zig");
const table = @import("table.zig");
const journal = @import("journal.zig");
const Address = ip4.Address;
const Mac = ip4.Mac;
const Entry = table.Entry;
const Key = table.Key;
const code = message.code;

pub const Range = struct { first: Address, last: Address };

/// A fixed address for one client, known by either.
pub const Host = struct {
    mac: ?Mac = null,
    /// The client identifier option's value, all of it.
    identifier: ?[]const u8 = null,
    address: Address,
    name: ?[]const u8 = null,
};

pub const Extra = struct { code: u8, data: []const u8 };

pub const Subnet = struct {
    net: ip4.Net,
    /// This server's address, as clients of the subnet reach it.
    server: Address,
    /// The interface the subnet is on, by the caller's number; null when it is behind relays.
    link: ?u32 = null,
    /// The relay agents that serve it. Others are not answered.
    relays: []const Address = &.{},
    ranges: []const Range = &.{},
    hosts: []const Host = &.{},
    /// Serve only `hosts`.
    known_only: bool = false,
    /// Tell clients with a wrong address so. False when another server serves the subnet too.
    authoritative: bool = true,

    /// Seconds: the default, and the bounds of what a client can ask for.
    lease: u32 = 3600,
    min_lease: u32 = 120,
    max_lease: u32 = 86400,
    /// The first lease of a new client while less than a fifth of the addresses is free.
    crowded_lease: u32 = 600,

    routers: []const Address = &.{},
    dns: []const Address = &.{},
    ntp: []const Address = &.{},
    routes: []const message.Route = &.{},
    domain: ?[]const u8 = null,
    search: []const []const u8 = &.{},
    mtu: ?u16 = null,
    /// Any other option, sent when asked for.
    extra: []const Extra = &.{},
};

pub const Request = struct {
    link: u32,
    /// Source of the Ethernet frame, when known.
    mac: ?Mac = null,
    src: Address,
    payload: []const u8,
};

pub const Reply = struct {
    payload: []const u8,
    subnet: *const Subnet,
    to: To,

    pub const To = union(enum) {
        /// To 255.255.255.255 port 68, on the request's link.
        broadcast,
        /// To a host that does not answer ARP yet: this address and MAC, port 68.
        direct: struct { address: Address, mac: Mac },
        /// Through the IP stack, port 68.
        client: Address,
        /// Through the IP stack, port 67.
        relay: Address,
    };
};

/// Why a request got no answer, or that something else should be told.
pub const Note = enum { none, malformed, not_ours, unknown_client, pool_full, storage_failed, conflict, wrong_mac };

pub const ConfigError = error{
    BadServerAddress,
    BadRange,
    RangesOverlap,
    BadHost,
    BadLeaseTimes,
    BadName,
    BadOption,
    NoClients,
    SubnetsOverlap,
};

const offer_seconds = 30;
const steal_after = 2;
/// The client counts from its request, in finer units.
const slack = 1;
const decline_seconds = 600;

pub const Server = struct {
    subnets: []const Subnet,
    table: table.Table,
    journal: journal.Journal,
    /// Next address of the ranges that was never given out, per subnet.
    fresh: []Fresh,
    /// Added to the caller's clock, when that is behind the journal.
    ahead: u64,
    note: Note = .none,

    const Fresh = struct { range: usize = 0, offset: u32 = 0 };

    pub const Options = struct {
        subnets: []const Subnet,
        seed: [16]u8,
        /// Unix time in seconds. It must not go back while the server runs: add a monotonic
        /// clock to the wall clock's time at start.
        now: u64,
        storage: journal.Storage,
    };

    /// `records`: the journal's records in order, as an iterator with
    /// `next() !?*const [record_len]u8`. The subnets must outlive the server.
    pub fn init(a: std.mem.Allocator, o: Options, records: anytype) !Server {
        const quotas = try a.alloc(u32, o.subnets.len);
        defer a.free(quotas);
        for (o.subnets, quotas, 0..) |*s, *q, i| {
            try check(s);
            for (o.subnets[0..i]) |*other|
                if (other.net.contains(s.net.base) or s.net.contains(other.net.base)) return error.SubnetsOverlap;
            var n: u64 = s.hosts.len;
            for (s.ranges) |r| n += r.last.int() - r.first.int() + 1;
            q.* = std.math.cast(u32, n) orelse return error.TooLarge;
        }
        var t: table.Table = try .init(a, quotas, o.seed);
        errdefer t.deinit(a);
        const fresh = try a.alloc(Fresh, o.subnets.len);
        errdefer a.free(fresh);
        @memset(fresh, .{});
        var s: Server = .{ .subnets = o.subnets, .table = t, .journal = undefined, .fresh = fresh, .ahead = 0 };

        var latest: u64 = 0;
        while (try records.next()) |bytes| {
            const r = journal.Record.decode(bytes) orelse continue;
            latest = @max(latest, r.at);
            s.load(&r);
        }
        // A clock that was reset must not make leases last forever, nor end early.
        s.ahead = latest -| o.now;
        s.journal = try .open(o.storage, &s.table, o.now +| s.ahead);
        return s;
    }
    pub fn deinit(s: *Server, a: std.mem.Allocator) void {
        s.table.deinit(a);
        a.free(s.fresh);
        s.* = undefined;
    }

    /// Bring back one record. What the configuration no longer has is dropped.
    fn load(s: *Server, r: *const journal.Record) void {
        const address = fromMapped(r.address) orelse return;
        const pool: u16 = for (s.subnets, 0..) |*sub, i| {
            if (sub.net.contains(address)) break @intCast(i);
        } else return;
        if (!inRanges(&s.subnets[pool], address) and reservation(&s.subnets[pool], address) == null) return;
        const e = s.entryFor(pool, address) orelse return;
        s.table.set(e, r.state, r.until);
        s.table.assign(e, r.key);
        e.mac = r.mac;
        e.setName(r.name());
    }

    fn entryFor(s: *Server, pool: u16, address: Address) ?*Entry {
        return s.table.byAddress(mapped(address)) orelse s.table.create(pool, mapped(address), 128);
    }

    /// Answer one message. `out` holds the answer's payload.
    pub fn receive(s: *Server, clock: u64, r: Request, out: *[message.max_len]u8) ?Reply {
        const now = clock +| s.ahead;
        s.note = .none;
        const m = message.Message.parse(r.payload) catch return s.silent(.malformed);
        const h = &m.header;
        if (h.op != message.op_request) return s.silent(.malformed);
        const pool = s.subnetOf(&r, h) orelse return s.silent(.not_ours);
        const sub = &s.subnets[pool];
        // Ethernet only; on the server's own link, the sender must be who it says.
        const mac = h.mac() orelse return s.silent(.malformed);
        if (mac[0] & 1 != 0) return s.silent(.malformed);
        if (h.giaddr.isZero() and sub.link != null) if (r.mac) |from| if (!std.mem.eql(u8, &from, &mac)) return s.silent(.wrong_mac);

        var id_buf: [255]u8 = undefined;
        const id = m.options.get(code.client_id, &id_buf) catch return s.silent(.malformed);
        if (id) |i| if (i.len < 2) return s.silent(.malformed);
        var net: [5]u8 = undefined;
        net[0..4].* = sub.net.base.bytes;
        net[4] = sub.net.len;
        const key = if (id) |i| table.keyOf(&.{ &net, "id", i }) else table.keyOf(&.{ &net, "mac", &mac });

        s.table.sweep(now);
        var c: Context = .{ .s = s, .m = &m, .r = &r, .sub = sub, .pool = pool, .now = now, .mac = mac, .id = id, .key = key, .out = out };
        return switch (m.type) {
            .discover => c.discover(),
            .request => c.request(),
            .decline => c.decline(),
            .release => c.release(),
            .inform => c.inform(),
            else => s.silent(.malformed),
        };
    }

    fn silent(s: *Server, why: Note) ?Reply {
        s.note = why;
        return null;
    }

    fn subnetOf(s: *const Server, r: *const Request, h: *const message.Header) ?u16 {
        for (s.subnets, 0..) |*sub, i| {
            if (h.giaddr.isZero()) {
                const link = sub.link orelse continue;
                if (link != r.link) continue;
                // Several subnets on one link: a client that has an address belongs to its own.
                if (!h.ciaddr.isZero() and !sub.net.contains(h.ciaddr)) continue;
                return @intCast(i);
            }
            for (sub.relays) |relay| if (relay.eql(h.giaddr)) return @intCast(i);
        }
        if (h.giaddr.isZero() and !h.ciaddr.isZero()) {
            // A client behind a relay that has an address writes to the server directly.
            for (s.subnets, 0..) |*sub, i| if (sub.link == null and sub.net.contains(h.ciaddr) and r.src.eql(h.ciaddr)) return @intCast(i);
            // On the wrong network: that must be found out by the subnet it is on.
            for (s.subnets, 0..) |*sub, i| if (sub.link != null and sub.link.? == r.link) return @intCast(i);
        }
        return null;
    }
};

const Context = struct {
    s: *Server,
    m: *const message.Message,
    r: *const Request,
    sub: *const Subnet,
    pool: u16,
    now: u64,
    mac: Mac,
    id: ?[]const u8,
    key: Key,
    out: *[message.max_len]u8,

    fn discover(c: *Context) ?Reply {
        const requested = c.m.options.address(code.requested_ip) catch null;
        const e = c.choose(requested) orelse return null;
        const new = e.state != .leased;
        const seconds = c.leaseTime(new);
        if (new) {
            c.s.table.assign(e, c.key);
            c.s.table.set(e, .offered, c.now + offer_seconds);
            e.mac = c.mac;
        }
        return c.answer(.offer, fromMapped(e.address).?, seconds);
    }

    /// The address for this client, in the order of RFC 2131 section 4.3.1.
    fn choose(c: *Context, requested: ?Address) ?*Entry {
        const t = &c.s.table;
        if (c.host()) |h| if (c.s.entryFor(c.pool, h.address)) |e| {
            if (e.owned(c.key) or e.state == .unused or e.state == .offered) return e;
        };
        // Also for a client from before the configuration said so: its request would be refused.
        if (c.sub.known_only and c.host() == null) return c.none(.unknown_client);
        if (t.byKey(c.key)) |e| if (e.state != .declined and c.dynamic(fromMapped(e.address).?)) return e;
        if (requested) |want| if (c.dynamic(want)) {
            if (t.byAddress(mapped(want))) |e| {
                if (e.state == .unused) return e;
            } else if (t.create(c.pool, mapped(want), 128)) |e| return e;
        };
        if (c.never()) |a| if (t.create(c.pool, mapped(a), 128)) |e| return e;
        var it = t.unused(c.pool);
        while (it.next()) |e| if (c.dynamic(fromMapped(e.address).?)) return e;
        if (t.oldestOffer(c.pool)) |e| {
            if (e.until <= c.now + offer_seconds - steal_after and c.dynamic(fromMapped(e.address).?)) return e;
        }
        return c.none(.pool_full);
    }
    fn none(c: *Context, why: Note) ?*Entry {
        c.s.note = why;
        return null;
    }

    fn host(c: *const Context) ?*const Host {
        for (c.sub.hosts) |*h| {
            if (h.identifier) |i| {
                if (c.id != null and std.mem.eql(u8, i, c.id.?)) return h;
            } else if (std.mem.eql(u8, &h.mac.?, &c.mac)) return h;
        }
        return null;
    }

    /// In a range, and not set aside for somebody.
    fn dynamic(c: *const Context, a: Address) bool {
        return inRanges(c.sub, a) and reservation(c.sub, a) == null;
    }

    fn never(c: *Context) ?Address {
        const f = &c.s.fresh[c.pool];
        while (f.range < c.sub.ranges.len) {
            const r = c.sub.ranges[f.range];
            if (f.offset > r.last.int() - r.first.int()) {
                f.* = .{ .range = f.range + 1 };
                continue;
            }
            const a: Address = .fromInt(r.first.int() + f.offset);
            f.offset += 1;
            if (c.dynamic(a) and c.s.table.byAddress(mapped(a)) == null) return a;
        }
        return null;
    }

    fn leaseTime(c: *const Context, new: bool) u32 {
        const asked = c.m.options.int32(code.lease_time) catch null;
        const seconds = if (asked) |a| std.math.clamp(a, c.sub.min_lease, c.sub.max_lease) else c.sub.lease;
        const p = &c.s.table.pools[c.pool];
        const crowded = @as(u64, p.taken) * 5 > @as(u64, p.quota) * 4;
        return if (new and crowded and c.host() == null) @min(seconds, c.sub.crowded_lease) else seconds;
    }

    fn request(c: *Context) ?Reply {
        const o = &c.m.options;
        const server = o.address(code.server_id) catch return c.s.silent(.malformed);
        const requested = o.address(code.requested_ip) catch return c.s.silent(.malformed);
        const t = &c.s.table;
        const mine = t.byKey(c.key);

        if (server) |chosen| {
            if (!chosen.eql(c.sub.server)) {
                // It took another server's offer.
                if (mine) |e| if (e.state == .offered) t.set(e, .unused, 0);
                return c.s.silent(.not_ours);
            }
            const want = requested orelse return c.s.silent(.malformed);
            if (mine) |e| if (e.state != .declined and fromMapped(e.address).?.eql(want) and c.allowed(want)) return c.grant(e);
            if (mine) |e| if (e.state == .leased and !c.placed(e)) return c.nak();
            // The offer was forgotten: by a restart, or because it is older than half a minute.
            if (c.allowed(want) and (c.host() != null or !c.sub.known_only)) if (c.s.entryFor(c.pool, want)) |e| {
                if (e.state == .unused) return c.grant(e);
            };
            return c.nak();
        }

        const renewing = !c.m.header.ciaddr.isZero();
        const want = if (renewing) c.m.header.ciaddr else requested orelse return c.s.silent(.malformed);
        if (!c.sub.net.contains(want)) return if (c.sub.authoritative) c.nak() else c.s.silent(.not_ours);
        if (mine) |e| if (e.state != .declined and e.state != .offered) {
            if (fromMapped(e.address).?.eql(want) and c.allowed(want)) return c.grant(e);
            return c.nak();
        };
        // No record of this client: stay silent (RFC 2131 section 4.3.2), unless another has it.
        if (c.sub.authoritative) if (t.byAddress(mapped(want))) |e| if (e.state == .leased) return c.nak();
        return c.s.silent(.unknown_client);
    }

    /// Whether this client may have `a`.
    fn allowed(c: *const Context, a: Address) bool {
        if (c.host()) |h| {
            if (h.address.eql(a)) return true;
            // The reserved address may still be in another client's hands.
            const e = c.s.table.byAddress(mapped(h.address)) orelse return false;
            if (e.state != .leased and e.state != .declined) return false;
        } else if (c.sub.known_only) return false;
        return c.dynamic(a);
    }

    fn grant(c: *Context, e: *Entry) ?Reply {
        const t = &c.s.table;
        const address = fromMapped(e.address).?;
        const same = e.state == .leased and e.owned(c.key);
        const seconds = c.leaseTime(!same);
        var name_buf: [text.max_name + 2]u8 = undefined;
        const name = c.clientName(&name_buf);
        // A lease that has hardly run is confirmed as it is, whatever name comes with it: asking
        // often must not cost writes.
        if (same) {
            const left = e.until -| slack -| c.now;
            if (left <= seconds and left >= seconds - seconds / 8) return c.answer(.ack, address, @intCast(left));
        }
        const before = e.*;
        // A client has one lease in a subnet.
        if (t.byKey(c.key)) |old| if (old != e and old.state == .leased) {
            t.set(old, .unused, 0);
            c.s.journal.write(t, old, c.now) catch return c.s.silent(.storage_failed);
        };
        t.assign(e, c.key);
        t.set(e, .leased, c.now + seconds + slack);
        // While a lease runs, it stays with the hardware address that got it.
        if (!same) e.mac = c.mac;
        e.setName(name);
        c.s.journal.write(t, e, c.now) catch {
            // The client is not told, so it does not use the lease.
            t.set(e, before.state, before.until);
            if (!before.owned(c.key)) t.assign(e, table.no_key);
            e.mac = before.mac;
            e.setName(before.name());
            return c.s.silent(.storage_failed);
        };
        return c.answer(.ack, address, seconds);
    }

    fn clientName(c: *const Context, buf: *[text.max_name + 2]u8) []const u8 {
        const raw = c.m.options.get(code.host_name, buf) catch null orelse return "";
        const t = std.mem.trimEnd(u8, raw, "\x00");
        return if (text.valid(t) and t.len <= table.max_name) t else "";
    }

    fn decline(c: *Context) ?Reply {
        const a = (c.m.options.address(code.requested_ip) catch null) orelse return c.s.silent(.malformed);
        const e = c.held(a) orelse return null;
        const p = &c.s.table.pools[c.pool];
        c.s.table.assign(e, table.no_key);
        e.setName("");
        // Enough declines would empty the pool.
        const believe = (p.declined + 1) * 4 <= p.quota or p.declined == 0;
        c.s.table.set(e, if (believe) .declined else .unused, if (believe) c.now + decline_seconds else 0);
        c.s.journal.write(&c.s.table, e, c.now) catch return c.s.silent(.storage_failed);
        return c.s.silent(.conflict);
    }

    fn release(c: *Context) ?Reply {
        const e = c.held(c.m.header.ciaddr) orelse return null;
        c.s.table.set(e, .unused, 0);
        c.s.journal.write(&c.s.table, e, c.now) catch return c.s.silent(.storage_failed);
        return null;
    }

    /// Whether this is the hardware address that got the lease. Client identifiers are broadcast,
    /// so another host can send this one's.
    fn placed(c: *const Context, e: *const Entry) bool {
        return std.mem.eql(u8, &e.mac, &c.mac);
    }

    /// The lease of this client on `a`, when the message is for this server.
    fn held(c: *Context, a: Address) ?*Entry {
        const server = (c.m.options.address(code.server_id) catch null) orelse return c.none(.malformed);
        if (!server.eql(c.sub.server)) return c.none(.not_ours);
        const e = c.s.table.byKey(c.key) orelse return c.none(.unknown_client);
        if (e.state != .leased or !fromMapped(e.address).?.eql(a) or !c.placed(e)) return c.none(.unknown_client);
        return e;
    }

    fn inform(c: *Context) ?Reply {
        const a = c.m.header.ciaddr;
        // The answer goes to this address, so it must be the sender's, on the subnet.
        if (!c.sub.net.hasHost(a)) return c.s.silent(.not_ours);
        if (c.m.header.giaddr.isZero() and !c.r.src.eql(a)) return c.s.silent(.not_ours);
        return c.answer(.ack, null, null);
    }

    fn nak(c: *Context) ?Reply {
        return c.answer(.nak, null, null);
    }

    fn answer(c: *Context, kind: message.Type, address: ?Address, seconds: ?u32) ?Reply {
        const q = &c.m.header;
        const o = &c.m.options;
        const relayed = !q.giaddr.isZero();
        // The option counts the IP and UDP headers.
        const asked = (o.int16(code.max_size) catch null) orelse 0;
        const size = std.math.clamp(asked -| 28, message.min_max_len, message.max_len);
        var relay_buf: [255]u8 = undefined;
        const relay_info: ?[]const u8 = if (relayed) o.get(code.relay_info, &relay_buf) catch return c.s.silent(.malformed) else null;
        const reserve = if (relay_info) |i| i.len + 2 else 0;

        var w: message.Writer = .init(c.out[0 .. size - reserve], .{
            .op = message.op_reply,
            .xid = q.xid,
            .broadcast = q.broadcast or (kind == .nak and relayed),
            .ciaddr = if (kind == .ack) q.ciaddr else .zero,
            .yiaddr = address orelse .zero,
            .giaddr = q.giaddr,
            .chaddr = q.chaddr,
        });
        c.fill(&w, kind, seconds, relay_info, size) catch return c.s.silent(.malformed);
        const payload = w.finish();

        const to: Reply.To = if (relayed)
            .{ .relay = q.giaddr }
        else if (kind == .nak)
            .broadcast
        else if (c.sub.net.hasHost(q.ciaddr))
            .{ .client = q.ciaddr }
        else if (q.broadcast)
            .broadcast
        else
            .{ .direct = .{ .address = address.?, .mac = c.mac } };
        return .{ .payload = payload, .subnet = c.sub, .to = to };
    }

    fn fill(c: *Context, w: *message.Writer, kind: message.Type, seconds: ?u32, relay_info: ?[]const u8, size: usize) message.WriteError!void {
        // Errors cannot happen: 548 octets at least, less 257, less the header.
        try w.put(code.message_type, &.{@intFromEnum(kind)});
        try w.put(code.server_id, &c.sub.server.bytes);
        if (seconds) |n| {
            try w.putInt(code.lease_time, u32, n);
            try w.putInt(code.t1, u32, n / 2);
            try w.putInt(code.t2, u32, @intCast(@as(u64, n) * 7 / 8));
        }
        // RFC 6842: the identifier comes back as it was sent.
        if (c.id) |i| w.put(code.client_id, i) catch {};
        if (kind != .nak) c.settings(w);
        w.buf = c.out[0..size];
        if (relay_info) |i| try w.put(code.relay_info, i);
    }

    /// The options the client asked for, in its order; everything when it named none. What does
    /// not fit is left out.
    fn settings(c: *const Context, w: *message.Writer) void {
        const all = [_]u8{ code.mask, code.classless_routes, code.routers, code.dns, code.host_name, code.domain, code.domain_search, code.mtu, code.broadcast, code.ntp };
        var buf: [255]u8 = undefined;
        const asked = c.m.options.get(code.parameters, &buf) catch null;
        var done: std.StaticBitSet(256) = .empty;
        // The mask goes out whether asked for or not, before the routers (RFC 2132 section 3.3).
        c.setting(w, code.mask);
        done.set(code.mask);
        for (asked orelse &all) |o| {
            if (done.isSet(o)) continue;
            done.set(o);
            c.setting(w, o);
        }
    }

    fn setting(c: *const Context, w: *message.Writer, o: u8) void {
        const sub = c.sub;
        var buf: [1024]u8 = undefined;
        var n: usize = 0;
        const data: []const u8 = switch (o) {
            code.mask => &sub.net.mask().bytes,
            code.broadcast => &sub.net.last().bytes,
            code.routers => std.mem.sliceAsBytes(sub.routers),
            code.dns => std.mem.sliceAsBytes(sub.dns),
            code.ntp => std.mem.sliceAsBytes(sub.ntp),
            code.domain => sub.domain orelse "",
            code.host_name => if (c.host()) |h| h.name orelse "" else "",
            code.mtu => blk: {
                std.mem.writeInt(u16, buf[0..2], sub.mtu orelse break :blk "", .big);
                break :blk buf[0..2];
            },
            code.classless_routes => blk: {
                for (sub.routes) |r| {
                    var one: [9]u8 = undefined;
                    const b = message.writeRoute(r, &one);
                    @memcpy(buf[n..][0..b.len], b);
                    n += b.len;
                }
                break :blk buf[0..n];
            },
            code.domain_search => blk: {
                for (sub.search) |name| n += text.writeName(name, buf[n..]) orelse break :blk "";
                break :blk buf[0..n];
            },
            else => for (sub.extra) |x| {
                if (x.code == o) break x.data;
            } else "",
        };
        if (data.len != 0) w.put(o, data) catch {};
    }
};

fn inRanges(sub: *const Subnet, a: Address) bool {
    for (sub.ranges) |r| if (a.int() >= r.first.int() and a.int() <= r.last.int()) return true;
    return false;
}

fn reservation(sub: *const Subnet, a: Address) ?*const Host {
    for (sub.hosts) |*h| if (h.address.eql(a)) return h;
    return null;
}

/// ::ffff:a.b.c.d
pub fn mapped(a: Address) table.Address {
    return ([_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff }) ++ a.bytes;
}
pub fn fromMapped(a: table.Address) ?Address {
    const v4: Address = .{ .bytes = a[12..16].* };
    return if (std.mem.eql(u8, &a, &mapped(v4))) v4 else null;
}

fn check(s: *const Subnet) ConfigError!void {
    if (!s.server.isHost()) return error.BadServerAddress;
    // A server on the link has an address there; behind relays it is elsewhere.
    if (s.link != null and !s.net.hasHost(s.server)) return error.BadServerAddress;
    if (s.link == null and s.relays.len == 0) return error.NoClients;
    for (s.relays) |r| if (!r.isHost()) return error.BadServerAddress;
    for (s.ranges, 0..) |r, i| {
        if (r.first.int() > r.last.int() or !s.net.hasHost(r.first) or !s.net.hasHost(r.last) or !r.first.isHost() or !r.last.isHost()) return error.BadRange;
        for (s.ranges[0..i]) |other| if (r.first.int() <= other.last.int() and other.first.int() <= r.last.int()) return error.RangesOverlap;
    }
    // Addresses that others have would be given out.
    if (inRanges(s, s.server)) return error.BadRange;
    for (s.routers) |r| if (!r.isHost() or inRanges(s, r)) return error.BadRange;
    if (s.ranges.len == 0 and s.hosts.len == 0) return error.NoClients;
    for (s.hosts, 0..) |h, i| {
        if ((h.mac == null) == (h.identifier == null)) return error.BadHost;
        if (h.identifier) |id| if (id.len < 2 or id.len > 255) return error.BadHost;
        if (!s.net.hasHost(h.address) or h.address.eql(s.server)) return error.BadHost;
        if (h.name) |n| if (!text.valid(n)) return error.BadName;
        for (s.hosts[0..i]) |other| if (other.address.eql(h.address)) return error.BadHost;
    }
    if (s.min_lease == 0 or s.min_lease > s.lease or s.lease > s.max_lease or s.crowded_lease < s.min_lease) return error.BadLeaseTimes;
    if (s.domain) |d| if (!text.valid(d)) return error.BadName;
    if (s.search.len > 4) return error.BadName;
    for (s.search) |d| if (!text.valid(d)) return error.BadName;
    if (s.dns.len > 8 or s.ntp.len > 8 or s.routers.len > 8 or s.routes.len > 32) return error.BadOption;
    if (s.mtu) |m| if (m < 576) return error.BadOption;
    for (s.extra) |x| switch (x.code) {
        // What the server writes itself.
        code.pad, code.end, code.requested_ip...code.server_id, code.t1, code.t2, code.client_id, code.relay_info => return error.BadOption,
        code.mask, code.broadcast, code.routers, code.dns, code.ntp, code.domain, code.host_name, code.mtu, code.classless_routes, code.domain_search => return error.BadOption,
        else => if (x.data.len == 0 or x.data.len > 512) return error.BadOption,
    };
}
