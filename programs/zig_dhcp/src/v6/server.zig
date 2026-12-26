//! The DHCPv6 server (RFC 8415 section 18.3): addresses and delegated prefixes, directly and
//! through relay agents. A lease is in the journal before the client hears of it.
//!
//! Against hostile clients: a binding is never taken from the client that has it; it can be
//! released and declined only from the link-local address it was given to; advertisements cost
//! memory only; new leases are short when a pool is nearly used up; at most a quarter of a pool
//! can be marked as in use by others; every client can have a few addresses and prefixes per
//! message, no more. A client can still take many by inventing identifiers.

const std = @import("std");
const ipv6 = @import("zig_ipv6");
const message = @import("message.zig");
const text = @import("../text.zig");
const table = @import("../table.zig");
const journal = @import("../journal.zig");
const Address = ipv6.Address;
const Prefix = ipv6.Prefix;
const Entry = table.Entry;
const Key = table.Key;
const Kind = message.Kind;
const Note = @import("../server.zig").Note;
const code = message.code;

pub const Range = struct { first: Address, last: Address };

/// Prefixes of length `len` out of `from`.
pub const Delegation = struct { from: Prefix, len: u8 };

/// What one client gets, known by its DUID.
pub const Host = struct {
    duid: []const u8,
    address: ?Address = null,
    prefix: ?Prefix = null,
};

pub const Extra = struct { code: u16, data: []const u8 };

pub const Subnet = struct {
    /// The addresses of the clients' link.
    net: Prefix,
    /// The interface the subnet is on, by the caller's number; null when it is behind relays.
    link: ?u32 = null,
    /// The relay agents that may bring its clients' messages, by the address they send from.
    relays: []const Address = &.{},
    ranges: []const Range = &.{},
    delegations: []const Delegation = &.{},
    hosts: []const Host = &.{},
    /// Bindings kept at most, for addresses and for prefixes each.
    max_leases: u32 = 4096,
    known_only: bool = false,
    /// False when another server serves the link too.
    authoritative: bool = true,
    /// Lease at once to clients that ask for it. Only for a link with one server.
    rapid_commit: bool = false,
    /// Clients take the server with the highest.
    preference: u8 = 0,

    /// Seconds: the valid lifetime; the preferred one is as long, or shorter.
    lease: u32 = 7200,
    preferred: ?u32 = null,
    crowded_lease: u32 = 600,

    dns: []const Address = &.{},
    search: []const []const u8 = &.{},
    /// How long settings without a lease are good for.
    refresh: u32 = 86400,
    extra: []const Extra = &.{},
};

pub const Request = struct {
    link: u32,
    src: Address,
    /// It was sent to a multicast address, as clients must.
    multicast: bool,
    payload: []const u8,
};

pub const Reply = struct {
    payload: []const u8,
    /// To the request's source, on its link: 546 for a client, 547 for a relay agent.
    port: u16,
};

pub const ConfigError = error{ BadDuid, BadRange, RangesOverlap, BadHost, BadLeaseTimes, BadName, BadAddress, BadOption, NoClients, SubnetsOverlap };

/// IAs that are answered in one message, of each kind.
const max_associations = 4;
const offer_seconds = 30;
const steal_after = 2;
/// The client counts from when the answer arrives.
const slack = 5;
const decline_seconds = 3600;

pub const Server = struct {
    subnets: []const Subnet,
    duid: []const u8,
    /// Pool 2n has the addresses of subnet n, pool 2n+1 its prefixes.
    table: table.Table,
    journal: journal.Journal,
    ahead: u64,
    seed: [16]u8,
    note: Note = .none,

    pub const Options = struct {
        subnets: []const Subnet,
        /// Must stay the same over restarts: clients renew with the server that has it.
        duid: []const u8,
        /// Secret.
        seed: [16]u8,
        /// As for the DHCPv4 server.
        now: u64,
        storage: journal.Storage,
    };

    /// As for the DHCPv4 server; the journal must be another one.
    pub fn init(a: std.mem.Allocator, o: Options, records: anytype) !Server {
        if (!message.validDuid(o.duid)) return error.BadDuid;
        const quotas = try a.alloc(u32, 2 * o.subnets.len);
        defer a.free(quotas);
        for (o.subnets, 0..) |*s, i| {
            try check(s);
            for (o.subnets[0..i]) |*other| {
                var x: usize = 0;
                while (claim(s, x)) |mine| : (x += 1) {
                    var y: usize = 0;
                    while (claim(other, y)) |theirs| : (y += 1) if (overlap(mine, theirs)) return error.SubnetsOverlap;
                }
            }
            quotas[2 * i] = quota(s, .address);
            quotas[2 * i + 1] = quota(s, .prefix);
        }
        var t: table.Table = try .init(a, quotas, o.seed);
        errdefer t.deinit(a);
        var s: Server = .{ .subnets = o.subnets, .duid = o.duid, .table = t, .journal = undefined, .ahead = 0, .seed = o.seed };
        var latest: u64 = 0;
        while (try records.next()) |bytes| {
            const r = journal.Record.decode(bytes) orelse continue;
            latest = @max(latest, r.at);
            s.load(&r);
        }
        s.ahead = latest -| o.now;
        s.journal = try .open(o.storage, &s.table, o.now +| s.ahead);
        return s;
    }
    pub fn deinit(s: *Server, a: std.mem.Allocator) void {
        s.table.deinit(a);
        s.* = undefined;
    }

    /// Bring back one record. What the configuration no longer has is dropped.
    fn load(s: *Server, r: *const journal.Record) void {
        const a: Address = .{ .bytes = r.address };
        for (s.subnets, 0..) |*sub, i| for ([_]Kind{ .address, .prefix }) |k| {
            if ((k == .address) != (r.len == 128)) continue;
            const kept = for (sub.hosts) |*h| {
                if (itemOf(h, k)) |x| if (x.addr.eql(a) and x.len == r.len) break true;
            } else dynamic(sub, k, a, r.len);
            if (!kept) continue;
            const e = s.table.byAddress(r.address) orelse s.table.create(poolOf(i, k), r.address, r.len) orelse return;
            s.table.set(e, r.state, r.until);
            s.table.assign(e, r.key);
            e.mac = r.mac;
            e.setName(r.name());
            return;
        };
    }

    /// Answer one message. `out` holds the answer's payload.
    pub fn receive(s: *Server, clock: u64, r: Request, out: *[message.max_len]u8) ?Reply {
        s.note = .none;
        return s.answer(clock +| s.ahead, &r, out) catch |e| {
            // An answer that does not fit is one to a message made to be so.
            s.note = switch (e) {
                error.Malformed, error.NoSpace => .malformed,
            };
            return null;
        };
    }

    fn silent(s: *Server, why: Note) ?Reply {
        s.note = why;
        return null;
    }

    fn answer(s: *Server, now: u64, r: *const Request, out: *[message.max_len]u8) (message.Error || message.WriteError)!?Reply {
        var w: message.Writer = .{ .buf = out };
        // Through the relay agents' envelopes, writing those of the answer on the way.
        var marks: [message.max_relays]usize = undefined;
        var depth: usize = 0;
        var inner = r.payload;
        var link: ?Address = null;
        var peer = r.src;
        while (try message.Relay.parse(inner)) |relay| {
            if (relay.type != .relay_forward or depth == message.max_relays) return error.Malformed;
            try w.int(u8, @intFromEnum(message.Type.relay_reply));
            try w.int(u8, relay.hops);
            try w.bytes(&relay.link.bytes);
            try w.bytes(&relay.peer.bytes);
            if (relay.interface_id) |i| try w.put(code.interface_id, i);
            marks[depth] = try w.begin(code.relay_message);
            depth += 1;
            // The one nearest to the client that says where it is (section 13.1).
            if (!relay.link.isUnspecified()) link = relay.link;
            peer = relay.peer;
            inner = relay.message;
        }
        const relayed = depth != 0;
        const m: message.Message = try .parse(inner);
        const at = s.subnetOf(r, relayed, link) orelse return s.silent(.not_ours);
        s.table.sweep(now);
        var c: Context = .{ .s = s, .m = &m, .sub = &s.subnets[at], .index = at, .now = now, .w = &w, .peer = tag(peer), .id = undefined };
        const id = try m.options.duid(code.client_id);
        if (id == null and m.type != .information_request) return error.Malformed;
        c.id = id orelse "";
        if (!try c.handle(relayed or r.multicast, id != null)) return null;
        while (depth != 0) {
            depth -= 1;
            w.end(marks[depth]);
        }
        return .{ .payload = w.written(), .port = if (relayed) message.server_port else message.client_port };
    }

    fn subnetOf(s: *const Server, r: *const Request, relayed: bool, link: ?Address) ?usize {
        for (s.subnets, 0..) |*sub, i| {
            if (!relayed) {
                if (sub.link == null or sub.link.? != r.link) continue;
                // A routed message is for the subnet of its source (section 13.1).
                if (r.src.isLinkLocal() or sub.net.contains(r.src)) return i;
            } else if (sub.net.contains(link orelse return null)) {
                for (sub.relays) |x| if (x.eql(r.src)) return i;
            }
        }
        return null;
    }
};

/// Where a client was heard, for `Entry.mac`: enough to tell whether it is the same place.
fn tag(a: Address) [6]u8 {
    return table.keyOf(&.{&a.bytes})[0..6].*;
}
fn poolOf(subnet: usize, k: Kind) u16 {
    return @intCast(2 * subnet + @intFromBool(k == .prefix));
}

const Context = struct {
    s: *Server,
    m: *const message.Message,
    sub: *const Subnet,
    index: usize,
    now: u64,
    w: *message.Writer,
    peer: [6]u8,
    id: []const u8,

    const Failure = message.Error || message.WriteError;

    /// Writes the answer; false when there is none.
    fn handle(c: *Context, multicast: bool, identified: bool) Failure!bool {
        const o = c.m.options;
        const server = try o.duid(code.server_id);
        switch (c.m.type) {
            .solicit, .confirm, .rebind => {
                if (server != null) return error.Malformed;
                if (!multicast) return c.quiet(.not_ours);
            },
            .request, .renew, .release, .decline => {
                const x = server orelse return error.Malformed;
                if (!std.mem.eql(u8, x, c.s.duid)) {
                    if (c.m.type == .request) try c.forgetOffers();
                    return c.quiet(.not_ours);
                }
            },
            .information_request => if (server) |x| if (!std.mem.eql(u8, x, c.s.duid)) return c.quiet(.not_ours),
            else => return error.Malformed,
        }
        if (c.sub.known_only and c.host() == null) return c.quiet(.unknown_client);

        const rapid = c.m.type == .solicit and c.sub.rapid_commit and try o.get(code.rapid_commit) != null;
        try c.w.header(if (c.m.type == .solicit and !rapid) .advertise else .reply, c.m.xid);
        try c.w.put(code.server_id, c.s.duid);
        if (identified) try c.w.put(code.client_id, c.id);
        if (!multicast) {
            // This server never offered to be spoken to directly (section 18.4).
            try c.w.putStatus(.use_multicast);
            return true;
        }
        if (rapid) try c.w.put(code.rapid_commit, "");
        switch (c.m.type) {
            .solicit, .request, .renew, .rebind => {
                if (c.m.type == .solicit and c.sub.preference != 0) try c.w.putInt(code.preference, u8, c.sub.preference);
                if (!try c.lease(rapid)) return false;
                try c.settings(false);
            },
            .confirm => {
                const status = try c.confirm() orelse return c.quiet(.unknown_client);
                try c.w.putStatus(status);
            },
            .release, .decline => {
                try c.w.putStatus(.success);
                if (!try c.giveBack()) return false;
            },
            .information_request => {
                var it = o.iterator();
                while (it.next()) |x| if (x.code == code.ia_na or x.code == code.ia_ta or x.code == code.ia_pd) return error.Malformed;
                try c.settings(true);
            },
            else => unreachable,
        }
        return true;
    }

    fn quiet(c: *Context, why: Note) bool {
        c.s.note = why;
        return false;
    }

    fn host(c: *const Context) ?*const Host {
        for (c.sub.hosts) |*h| if (std.mem.eql(u8, h.duid, c.id)) return h;
        return null;
    }

    fn keyOf(c: *const Context, a: *const message.Association) Key {
        return table.keyOf(&.{ &c.sub.net.addr.bytes, @tagName(a.kind), &a.id, c.id });
    }

    /// The IAs of the message, a few of each kind, each identifier once.
    const Associations = struct {
        it: message.Options.Iterator,
        seen: [2][max_associations][4]u8 = undefined,
        count: [2]u8 = @splat(0),

        fn next(a: *Associations) message.Error!?message.Association {
            next: while (a.it.next()) |x| {
                const ia = try message.Association.parse(x) orelse continue;
                const k = @intFromEnum(ia.kind);
                if (a.count[k] == max_associations) continue;
                for (a.seen[k][0..a.count[k]]) |*s| if (std.mem.eql(u8, s, &ia.id)) continue :next;
                a.seen[k][a.count[k]] = ia.id;
                a.count[k] += 1;
                return ia;
            }
            return null;
        }
    };
    fn associations(c: *const Context) Associations {
        return .{ .it = c.m.options.iterator() };
    }

    /// It took another server's offer.
    fn forgetOffers(c: *Context) message.Error!void {
        var it = c.associations();
        while (try it.next()) |a| if (c.s.table.byKey(c.keyOf(&a))) |e| {
            if (e.state == .offered) c.s.table.set(e, .unused, 0);
        };
    }

    // ---- leases ----

    /// Answers every IA. False when the client should hear nothing.
    fn lease(c: *Context, rapid: bool) Failure!bool {
        const commit = rapid or c.m.type != .solicit;
        var written: [2 * max_associations]usize = undefined;
        var count: usize = 0;
        var shortest: u32 = message.infinity;
        var told = false;
        var it = c.associations();
        while (try it.next()) |a| {
            const before = c.w.at;
            const mark = try c.w.beginAssociation(a.kind, a.id);
            switch (try c.one(&a, commit, &shortest)) {
                .leased => {
                    written[count] = mark;
                    count += 1;
                },
                .told => {},
                .nothing => {
                    c.w.at = before;
                    continue;
                },
                .failed => return c.quiet(.storage_failed),
            }
            told = true;
            c.w.end(mark);
        }
        // Nothing to say about any of them: another server may know better.
        if (c.m.type == .rebind and !told) return c.quiet(.unknown_client);
        // The same for all, so that one message renews all (section 18.3.2).
        for (written[0..count]) |mark| c.w.setTimes(mark, @intCast(@as(u64, shortest) * 5 / 10), @intCast(@as(u64, shortest) * 8 / 10));
        return true;
    }
    const Outcome = enum { leased, told, nothing, failed };

    fn one(c: *Context, a: *const message.Association, commit: bool, shortest: *u32) Failure!Outcome {
        const t = &c.s.table;
        const key = c.keyOf(a);
        const have: ?*Entry = if (t.byKey(key)) |e| (if (e.state == .leased and c.allowed(a.kind, e)) e else null) else null;
        const extending = c.m.type == .renew or c.m.type == .rebind;

        var named: [max_associations]message.Item = undefined;
        var count: usize = 0;
        var items = a.items();
        while (try items.next()) |i| if (count < named.len and !i.address.isUnspecified()) {
            named[count] = i;
            count += 1;
        };
        if (c.m.type == .request and a.kind == .address) for (named[0..count]) |i| if (!c.sub.net.contains(i.address)) {
            try c.w.putStatus(.not_on_link);
            return .told;
        };
        // Other servers may do the same on a rebind, so only where there is one (section 18.3.5).
        const create = c.m.type != .rebind or (c.sub.rapid_commit and c.sub.authoritative);
        const e = have orelse (if (create) c.choose(a.kind, key, if (count != 0) named[0] else null) else null) orelse {
            if (c.m.type != .rebind) {
                try c.w.putStatus(if (a.kind == .address) .no_addresses else .no_prefixes);
                return .told;
            }
            if (!c.sub.authoritative) return .nothing;
            var ended = false;
            for (named[0..count]) |i| if (!c.fits(a.kind, i.address)) {
                try c.w.putItem(a.kind, .{ .address = i.address, .len = i.len, .preferred = 0, .valid = 0 });
                ended = true;
            };
            if (!ended) try c.w.putStatus(.no_binding);
            return .told;
        };
        const seconds = if (commit) c.grant(e, key, c.leaseTime(a.kind, e.state != .leased)) orelse return .failed else c.offer(e, key, a.kind);
        // Lifetimes of 0 end what the client has beside its lease (section 18.3.4).
        if (extending) for (named[0..count]) |i| if (!std.mem.eql(u8, &e.address, &i.address.bytes) or e.len != i.len)
            try c.w.putItem(a.kind, .{ .address = i.address, .len = i.len, .preferred = 0, .valid = 0 });
        const preferred = @min(c.sub.preferred orelse seconds, seconds);
        shortest.* = @min(shortest.*, if (preferred == 0) seconds else preferred);
        try c.w.putItem(a.kind, .{ .address = .{ .bytes = e.address }, .len = e.len, .preferred = preferred, .valid = seconds });
        return .leased;
    }

    fn offer(c: *Context, e: *Entry, key: Key, k: Kind) u32 {
        const new = e.state != .leased;
        const seconds = c.leaseTime(k, new);
        if (new) {
            c.s.table.assign(e, key);
            c.s.table.set(e, .offered, c.now + offer_seconds);
        }
        return seconds;
    }

    /// Record the lease; its length in seconds, or null when it could not be stored.
    fn grant(c: *Context, e: *Entry, key: Key, seconds: u32) ?u32 {
        const t = &c.s.table;
        // For the list of leases; nothing depends on it.
        const name = if (c.id.len <= table.max_name) c.id else "";
        const same = e.state == .leased and e.owned(key);
        if (same) {
            // A lease that has hardly run is confirmed as it is: asking often must not cost writes.
            const left = e.until -| slack -| c.now;
            if (left <= seconds and left >= seconds - seconds / 8) return @intCast(left);
        }
        const before = e.*;
        t.assign(e, key);
        t.set(e, .leased, c.now + seconds + slack);
        // DUIDs are multicast, so another host can renew with this one's. The lease stays with the
        // place that got it.
        if (!same) e.mac = c.peer;
        e.setName(name);
        c.s.journal.write(t, e, c.now) catch {
            t.set(e, before.state, before.until);
            if (!before.owned(key)) t.assign(e, table.no_key);
            e.mac = before.mac;
            e.setName(before.name());
            return null;
        };
        return seconds;
    }

    fn leaseTime(c: *const Context, k: Kind, new: bool) u32 {
        const p = &c.s.table.pools[poolOf(c.index, k)];
        const crowded = @as(u64, p.taken) * 5 > @as(u64, p.quota) * 4;
        return if (new and crowded and c.reservedItem(k) == null) @min(c.sub.lease, c.sub.crowded_lease) else c.sub.lease;
    }

    fn reservedItem(c: *const Context, k: Kind) ?Prefix {
        const h = c.host() orelse return null;
        return itemOf(h, k);
    }

    /// Whether this client may keep `e` under the configuration there is.
    fn allowed(c: *const Context, k: Kind, e: *const Entry) bool {
        const a: Address = .{ .bytes = e.address };
        if (c.reservedItem(k)) |r| if (r.addr.eql(a) and r.len == e.len) return true;
        return dynamic(c.sub, k, a, e.len);
    }

    fn fits(c: *const Context, k: Kind, a: Address) bool {
        if (k == .address) return c.sub.net.contains(a);
        for (c.sub.delegations) |d| if (d.from.contains(a)) return true;
        return reserved(c.sub, k, a) != null;
    }

    fn choose(c: *Context, k: Kind, key: Key, hint: ?message.Item) ?*Entry {
        const t = &c.s.table;
        const pool = poolOf(c.index, k);
        // A reservation is for one IA; when it is taken, the client's others get what is free.
        if (c.reservedItem(k)) |r| {
            const e = t.byAddress(r.addr.bytes) orelse t.create(pool, r.addr.bytes, r.len);
            if (e) |x| if (x.owned(key) or x.state == .unused or x.state == .offered) return x;
        }
        if (t.byKey(key)) |e| if (e.state != .declined and c.allowed(k, e)) return e;
        if (hint) |h| if (dynamic(c.sub, k, h.address, h.len)) {
            if (t.byAddress(h.address.bytes)) |e| {
                if (e.state == .unused) return e;
            } else if (t.create(pool, h.address.bytes, h.len)) |e| return e;
        };
        if (t.pools[pool].count < t.pools[pool].quota) if (c.never(k, key)) |p| if (t.create(pool, p.addr.bytes, p.len)) |e| return e;
        var it = t.unused(pool);
        while (it.next()) |e| if (dynamic(c.sub, k, .{ .bytes = e.address }, e.len)) return e;
        if (t.oldestOffer(pool)) |e| {
            if (e.until <= c.now + offer_seconds - steal_after and dynamic(c.sub, k, .{ .bytes = e.address }, e.len)) return e;
        }
        c.s.note = .pool_full;
        return null;
    }

    /// One that was never given out: at a place that cannot be guessed (section 13.1), or the
    /// next free one after it.
    fn never(c: *Context, k: Kind, key: Key) ?Prefix {
        var h: std.crypto.auth.siphash.SipHash128(1, 3) = .init(&c.s.seed);
        h.update(&key);
        const chance = h.finalInt();
        var n: usize = 0;
        while (spaceOf(c.sub, k, n)) |space| : (n += 1) {
            var i: u128 = 0;
            while (i < space.count and i < 1024) : (i += 1) {
                const p = space.at((chance % space.count + i) % space.count);
                if (dynamic(c.sub, k, p.addr, p.len) and c.s.table.byAddress(p.addr.bytes) == null) return p;
            }
        }
        return null;
    }

    // ---- the rest ----

    /// Null when this server cannot tell.
    fn confirm(c: *Context) message.Error!?message.Status {
        var some = false;
        var it = c.associations();
        while (try it.next()) |a| if (a.kind == .address) {
            var items = a.items();
            while (try items.next()) |i| {
                some = true;
                if (!c.sub.net.contains(i.address)) return if (c.sub.authoritative) .not_on_link else null;
            }
        };
        return if (some) .success else null;
    }

    /// Release and decline. False when it could not be stored.
    fn giveBack(c: *Context) Failure!bool {
        const t = &c.s.table;
        var it = c.associations();
        while (try it.next()) |a| {
            const e = t.byKey(c.keyOf(&a));
            if (e == null or e.?.state != .leased) {
                const mark = try c.w.beginAssociation(a.kind, a.id);
                try c.w.putStatus(.no_binding);
                c.w.end(mark);
                continue;
            }
            const x = e.?;
            var named = false;
            var items = a.items();
            while (try items.next()) |i| named = named or (std.mem.eql(u8, &x.address, &i.address.bytes) and x.len == i.len);
            // From elsewhere than the lease went: said to be done, but kept until it ends.
            if (!named or !std.mem.eql(u8, &x.mac, &c.peer)) continue;
            if (c.m.type == .release) t.set(x, .unused, 0) else {
                if (a.kind == .prefix) continue;
                const p = &t.pools[poolOf(c.index, .address)];
                const believe = (p.declined + 1) * 4 <= p.quota or p.declined == 0;
                t.assign(x, table.no_key);
                x.setName("");
                t.set(x, if (believe) .declined else .unused, if (believe) c.now + decline_seconds else 0);
                c.s.note = .conflict;
            }
            c.s.journal.write(t, x, c.now) catch return c.quiet(.storage_failed);
        }
        return true;
    }

    /// What the client asked for and this server has. What does not fit is left out.
    fn settings(c: *Context, alone: bool) message.Error!void {
        const asked = try c.m.options.get(code.option_request) orelse return;
        if (asked.len % 2 != 0) return error.Malformed;
        const has = struct {
            fn has(list: []const u8, want: u16) bool {
                var i: usize = 0;
                while (i < list.len) : (i += 2) if (std.mem.readInt(u16, list[i..][0..2], .big) == want) return true;
                return false;
            }
        }.has;
        const w = c.w;
        if (c.sub.dns.len != 0 and has(asked, code.dns)) w.put(code.dns, std.mem.sliceAsBytes(c.sub.dns)) catch {};
        if (c.sub.search.len != 0 and has(asked, code.search)) search: {
            const before = w.at;
            const mark = w.begin(code.search) catch break :search;
            for (c.sub.search) |n| w.at += text.writeName(n, w.buf[w.at..]) orelse {
                w.at = before;
                break :search;
            };
            w.end(mark);
        }
        if (alone and has(asked, code.refresh_time)) w.putInt(code.refresh_time, u32, c.sub.refresh) catch {};
        for (c.sub.extra) |x| if (has(asked, x.code)) w.put(x.code, x.data) catch {};
    }
};

// ---- what a subnet has ----

/// Equally long prefixes, one after the other.
const Space = struct {
    first: u128,
    len: u8,
    count: u128,

    fn at(s: Space, i: u128) Prefix {
        var a: Address = undefined;
        std.mem.writeInt(u128, &a.bytes, s.first + (i << @intCast(128 - @as(u32, s.len))), .big);
        return .{ .addr = a, .len = s.len };
    }
};
fn intOf(a: Address) u128 {
    return std.mem.readInt(u128, &a.bytes, .big);
}
fn spaceOf(s: *const Subnet, k: Kind, n: usize) ?Space {
    if (k == .address) {
        if (n == s.ranges.len) return null;
        const r = &s.ranges[n];
        return .{ .first = intOf(r.first), .len = 128, .count = intOf(r.last) - intOf(r.first) + 1 };
    }
    if (n == s.delegations.len) return null;
    const d = &s.delegations[n];
    return .{ .first = intOf(d.from.addr), .len = d.len, .count = @as(u128, 1) << @intCast(d.len - d.from.len) };
}

fn itemOf(h: *const Host, k: Kind) ?Prefix {
    return if (k == .prefix) h.prefix else if (h.address) |a| .{ .addr = a, .len = 128 } else null;
}

fn reserved(s: *const Subnet, k: Kind, a: Address) ?*const Host {
    for (s.hosts) |*h| if (itemOf(h, k)) |r| if (r.contains(a)) return h;
    return null;
}

/// May be given to anyone.
fn dynamic(s: *const Subnet, k: Kind, a: Address, len: u8) bool {
    const inside = if (k == .address) blk: {
        if (len != 128 or ipv6.address.isReservedInterfaceId(a.interfaceId())) return false;
        for (s.ranges) |r| {
            if (intOf(a) >= intOf(r.first) and intOf(a) <= intOf(r.last)) break :blk true;
        } else break :blk false;
    } else for (s.delegations) |d| {
        if (len == d.len and d.from.contains(a) and a.masked(len).eql(a)) break true;
    } else false;
    if (!inside) return false;
    // A reservation may be a part of it, or the other way round.
    for (s.hosts) |*h| if (itemOf(h, k)) |r| if (overlap(r, .{ .addr = a, .len = len })) return false;
    return true;
}

/// Everything that is the subnet's, one after the other.
fn claim(s: *const Subnet, n: usize) ?Prefix {
    if (n == 0) return s.net;
    if (n - 1 < s.delegations.len) return s.delegations[n - 1].from;
    var i = n - 1 - s.delegations.len;
    for (s.hosts) |*h| if (h.prefix) |p| {
        if (i == 0) return p;
        i -= 1;
    };
    return null;
}

fn overlap(a: Prefix, b: Prefix) bool {
    return a.contains(b.addr) or b.contains(a.addr);
}

fn quota(s: *const Subnet, k: Kind) u32 {
    var n: u128 = 0;
    var i: usize = 0;
    while (spaceOf(s, k, i)) |x| : (i += 1) n +|= x.count;
    var hosts: u32 = 0;
    for (s.hosts) |*h| hosts += @intFromBool(itemOf(h, k) != null);
    return @as(u32, @intCast(@min(n, s.max_leases))) + hosts;
}

fn check(s: *const Subnet) ConfigError!void {
    if (s.net.len < 16 or s.net.len > 127 or !unicast(s.net.addr) or !s.net.addr.masked(s.net.len).eql(s.net.addr)) return error.BadAddress;
    if (s.link == null and s.relays.len == 0) return error.NoClients;
    for (s.relays) |r| if (r.isMulticast() or r.isUnspecified()) return error.BadAddress;
    for (s.ranges, 0..) |r, i| {
        if (!s.net.contains(r.first) or !s.net.contains(r.last) or intOf(r.first) > intOf(r.last)) return error.BadRange;
        if (r.first.eql(s.net.addr) and r.last.eql(r.first)) return error.BadRange;
        // The whole of ::/0 is not a range that can be counted.
        if (intOf(r.last) - intOf(r.first) == std.math.maxInt(u128)) return error.BadRange;
        for (s.ranges[0..i]) |x| if (intOf(r.first) <= intOf(x.last) and intOf(x.first) <= intOf(r.last)) return error.RangesOverlap;
    }
    for (s.delegations, 0..) |d, i| {
        if (d.from.len < 16 or d.len < d.from.len or d.len > 127 or !unicast(d.from.addr) or !d.from.addr.masked(d.from.len).eql(d.from.addr)) return error.BadRange;
        if (overlap(d.from, s.net)) return error.RangesOverlap;
        for (s.delegations[0..i]) |x| if (overlap(x.from, d.from)) return error.RangesOverlap;
    }
    for (s.hosts, 0..) |*h, i| {
        if (!message.validDuid(h.duid)) return error.BadHost;
        if (h.address) |a| if (!s.net.contains(a) or ipv6.address.isReservedInterfaceId(a.interfaceId())) return error.BadHost;
        if (h.prefix) |p| if (p.len < 16 or p.len > 127 or !unicast(p.addr) or !p.addr.masked(p.len).eql(p.addr) or overlap(p, s.net)) return error.BadHost;
        for (s.hosts[0..i]) |*x| {
            if (std.mem.eql(u8, x.duid, h.duid)) return error.BadHost;
            for ([_]Kind{ .address, .prefix }) |k| if (itemOf(h, k)) |a| if (itemOf(x, k)) |b| if (overlap(a, b)) return error.BadHost;
        }
    }
    if (s.lease < 120 or s.lease >= message.infinity - 60 or s.crowded_lease < 60 or s.refresh < 600) return error.BadLeaseTimes;
    if (s.preferred) |p| if (p > s.lease or p < 60) return error.BadLeaseTimes;
    if (s.max_leases == 0 or s.max_leases > 1 << 20) return error.BadLeaseTimes;
    for (s.dns) |a| if (a.isMulticast() or a.isUnspecified() or a.isLoopback()) return error.BadAddress;
    for (s.search) |n| if (!text.valid(n)) return error.BadName;
    for (s.extra, 0..) |x, i| {
        switch (x.code) {
            0...22, code.dns, code.search, code.ia_pd, code.ia_prefix, code.refresh_time => return error.BadOption,
            else => {},
        }
        if (x.data.len > 512) return error.BadOption;
        for (s.extra[0..i]) |y| if (x.code == y.code) return error.BadOption;
    }
}
fn unicast(a: Address) bool {
    return !(a.isMulticast() or a.isLinkLocal() or a.isLoopback() or a.isUnspecified() or a.isV4Mapped());
}
