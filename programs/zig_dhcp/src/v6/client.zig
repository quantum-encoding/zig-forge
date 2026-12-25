//! The DHCPv6 client (RFC 8415 section 18.2): addresses, a delegated prefix, or settings only.
//!
//! It takes and gives UDP payloads. The IP stack below it has a link-local address, sends every
//! message to ff02::1:2 port 547 on the interface, looks for duplicates of the addresses the
//! client gives it, and reports one with `conflict`.

const std = @import("std");
const ipv6 = @import("zig_ipv6");
const message = @import("message.zig");
const text = @import("../text.zig");
const v4 = @import("../client.zig");
const Address = ipv6.Address;
const Mac = ipv6.Mac;
const Kind = message.Kind;
const Status = message.Status;
const code = message.code;
const List = v4.List;

pub const never = v4.never;
const second = 1000;

pub const Held = struct {
    kind: Kind,
    address: Address,
    /// 128 for an address, which says nothing about what is on the link.
    len: u8,
    /// On the caller's clock; `never` for no end.
    preferred_until: u64,
    valid_until: u64,

    fn same(a: *const Held, b: *const Held) bool {
        return a.kind == b.kind and a.len == b.len and a.address.eql(b.address);
    }
};

pub const Duid = struct {
    buf: [message.max_duid]u8 = undefined,
    len: u8 = 0,

    pub fn slice(d: *const Duid) []const u8 {
        return d.buf[0..d.len];
    }
    fn of(b: []const u8) Duid {
        var d: Duid = .{ .len = @intCast(b.len) };
        @memcpy(d.buf[0..b.len], b);
        return d;
    }
};

pub const Settings = struct {
    dns: List(Address, 4) = .{},
    search: List(text.Name, 6) = .{},
};

pub const Lease = struct {
    items: List(Held, 8) = .{},
    settings: Settings = .{},
    server: Duid = .{},
    renew_at: u64 = never,
    rebind_at: u64 = never,

    fn has(l: *const Lease, kind: Kind) bool {
        for (l.items.slice()) |*i| if (i.kind == kind) return true;
        return false;
    }
    /// When the next address or prefix ends.
    fn nextEnd(l: *const Lease) u64 {
        var t: u64 = never;
        for (l.items.slice()) |*i| t = @min(t, i.valid_until);
        return t;
    }
    fn drop(l: *Lease, at: usize) void {
        l.items.len -= 1;
        l.items.items[at] = l.items.items[l.items.len];
    }
};

pub const Options = struct {
    mac: Mac,
    /// Without one: a DUID made of the MAC address.
    duid: ?[]const u8 = null,
    /// Tells the interfaces of one machine apart. Without one: from the MAC address.
    iaid: ?[4]u8 = null,
    /// Ask for an address.
    address: bool = true,
    /// Ask for a prefix to delegate, of about this length; 0 leaves the length to the server.
    prefix: ?u8 = null,
    /// Accept an answer in two messages instead of four.
    rapid_commit: bool = false,
    /// RFC 7844: send nothing that identifies the machine beyond its MAC address, which the
    /// caller should have made random. Overrides `duid` and `iaid`.
    anonymous: bool = false,
    /// When not empty, only servers with these DUIDs are listened to. A DUID can be forged.
    servers: []const []const u8 = &.{},
    /// Seconds. Shorter leases are not accepted.
    min_lease: u32 = 60,
    /// The first message waits a random part of this, so that machines that start together do
    /// not all speak at once.
    max_delay_ms: u32 = 1000,
};

pub const Lost = v4.Lost;

pub const Event = union(enum) {
    /// The addresses, prefixes and settings are these from now on; what is not among them is no
    /// longer valid.
    bound: *const Lease,
    /// Only the times are new.
    renewed: *const Lease,
    /// Stop using all of it at once.
    lost: struct { lease: *const Lease, why: Lost },
    /// Settings without a lease, after `inform`.
    settings: *const Settings,
};

pub const Output = union(enum) { send: []const u8, event: Event };

pub const State = enum { idle, waiting, soliciting, requesting, confirming, bound, renewing, rebinding, releasing, declining, informing, informed };

/// RFC 8415 section 7.6, in milliseconds; 0 for no limit.
const Pace = struct { first: u64, most: u64, tries: u8 = 0, for_ms: u64 = 0 };

pub const Client = struct {
    options: Options,
    random: std.Random,
    state: State = .idle,
    /// What follows `waiting`.
    next: State = .soliciting,
    deadline: u64 = never,
    xid: u24 = 0,
    /// When the first message of this exchange went out.
    began: u64 = 0,
    interval: u64 = 0,
    tries: u8 = 0,
    /// Failures in a row.
    setbacks: u8 = 0,
    sol_max: u64 = 3600 * second,
    inf_max: u64 = 3600 * second,
    /// Messages that may be sent now, and when the count was right (section 14.1).
    tokens: u8 = burst,
    filled_at: u64 = 0,

    chosen: ?struct { server: Duid, preference: u8, kinds: u8 } = null,
    lease: Lease = .{},
    held: bool = false,
    declined: ?Held = null,
    settings: Settings = .{},

    to_send: bool = false,
    events: struct { lost: ?Lost = null, bound: bool = false, renewed: bool = false, settings: bool = false } = .{},

    const burst = 20;

    /// `random` must be cryptographic. Slices in `options` must outlive the client.
    pub fn init(options: Options, random: std.Random) error{InvalidOptions}!Client {
        if (options.duid) |d| if (!message.validDuid(d)) return error.InvalidOptions;
        if (options.prefix) |p| if (p > 128) return error.InvalidOptions;
        if (options.min_lease == 0) return error.InvalidOptions;
        return .{ .options = options, .random = random };
    }

    /// Begin, or begin again when the link came back: what is held then stays in use, and is
    /// asked about first. An anonymous client on a link that may be another one calls `forget`
    /// before this.
    pub fn start(c: *Client, now: u64) void {
        if (!c.options.address and c.options.prefix == null) return c.inform(now);
        c.setbacks = 0;
        c.sol_max = 3600 * second;
        c.delay(now, if (c.held) .confirming else .soliciting);
    }

    /// Ask for settings only, where addresses come from router advertisements.
    pub fn inform(c: *Client, now: u64) void {
        c.inf_max = 3600 * second;
        c.delay(now, .informing);
    }

    /// Give up what is held without telling the server.
    pub fn forget(c: *Client) void {
        if (c.held) c.lose(.abandoned);
        c.enter(.idle, never);
    }

    /// Give everything back. Call `poll` until the state is `idle`, or as long as there is time.
    pub fn release(c: *Client, now: u64) void {
        if (!c.held) return c.enter(.idle, never);
        c.lose(.released);
        c.open(now, .releasing);
    }

    /// Another host uses this address. The lost address is gone from the next `bound`.
    pub fn conflict(c: *Client, now: u64, address: Address) void {
        if (!c.held) return;
        const at = for (c.lease.items.slice(), 0..) |*i, n| {
            if (i.kind == .address and i.address.eql(address)) break n;
        } else return;
        c.declined = c.lease.items.items[at];
        if (c.lease.items.len == 1) c.lose(.conflict) else {
            c.lease.drop(at);
            c.events.bound = true;
            // The next renewal asks for another one: soon.
            c.lease.renew_at = @min(c.lease.renew_at, now);
        }
        c.open(now, .declining);
    }

    /// When `poll` wants to be called next.
    pub fn nextDeadline(c: *const Client) u64 {
        const e = c.events;
        if (c.to_send or e.lost != null or e.bound or e.renewed or e.settings) return 0;
        return if (c.held) @min(c.deadline, c.lease.nextEnd()) else c.deadline;
    }

    /// Call after every other function and at `nextDeadline`, until it returns null. Messages are
    /// written to `buf`; events are valid until the next call.
    pub fn poll(c: *Client, now: u64, buf: *[message.max_len]u8) ?Output {
        while (true) {
            if (c.events.lost) |why| {
                c.events.lost = null;
                return .{ .event = .{ .lost = .{ .lease = &c.lease, .why = why } } };
            }
            if (c.held and now >= c.lease.nextEnd()) {
                c.expireItems(now);
                continue;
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
            if (c.events.settings) {
                c.events.settings = false;
                return .{ .event = .{ .settings = &c.settings } };
            }
            if (c.to_send) {
                c.to_send = false;
                // At most 500 octets, and the buffer has 1232.
                return .{ .send = c.write(now, buf) catch return null };
            }
            if (now < c.deadline) return null;
            c.timeout(now);
        }
    }

    // ---- timing ----

    fn enter(c: *Client, state: State, deadline: u64) void {
        c.state = state;
        c.deadline = deadline;
        c.to_send = false;
    }
    fn delay(c: *Client, now: u64, next: State) void {
        c.next = next;
        c.enter(.waiting, now + if (c.options.max_delay_ms == 0) 0 else c.random.uintLessThan(u64, c.options.max_delay_ms));
    }
    /// A new exchange.
    fn open(c: *Client, now: u64, state: State) void {
        c.enter(state, never);
        c.xid = c.random.int(u24);
        c.began = now;
        c.tries = 0;
        c.interval = 0;
        if (state == .soliciting) c.chosen = null;
        c.transmit(now);
    }
    fn pace(c: *const Client) Pace {
        return switch (c.state) {
            .soliciting => .{ .first = second, .most = c.sol_max },
            .requesting => .{ .first = second, .most = 30 * second, .tries = 10 },
            .confirming => .{ .first = second, .most = 4 * second, .for_ms = 10 * second },
            .renewing, .rebinding => .{ .first = 10 * second, .most = 600 * second },
            .releasing, .declining => .{ .first = second, .most = 0, .tries = 4 },
            else => .{ .first = second, .most = c.inf_max },
        };
    }
    fn transmit(c: *Client, now: u64) void {
        const passed = (now -| c.filled_at) / second;
        if (passed != 0) {
            c.tokens = @intCast(@min(burst, c.tokens + @min(passed, burst)));
            c.filled_at = now;
        }
        if (c.tokens == 0) {
            c.deadline = now + second;
            return;
        }
        c.tokens -= 1;
        // Section 15, with RAND between -0.1 and 0.1.
        const p = c.pace();
        if (c.interval == 0) {
            // The first wait for advertisements must be longer than a second (section 18.2.1).
            c.interval = if (c.state == .soliciting) p.first + 1 + c.random.uintLessThan(u64, p.first / 10) else c.vary(p.first, p.first);
        } else {
            c.interval = c.vary(2 * c.interval, c.interval);
            if (p.most != 0 and c.interval > p.most) c.interval = c.vary(p.most, p.most);
        }
        c.tries +|= 1;
        c.to_send = true;
        c.deadline = now + c.interval;
        if (p.for_ms != 0) c.deadline = @min(c.deadline, c.began + p.for_ms);
        if (c.state == .renewing) c.deadline = @min(c.deadline, c.lease.rebind_at);
    }
    fn vary(c: *Client, base: u64, by: u64) u64 {
        return base - by / 10 + c.random.uintAtMost(u64, by / 5);
    }

    /// Start over later; the more often it went wrong, the later.
    fn setBack(c: *Client, now: u64) void {
        c.setbacks +|= 1;
        c.next = .soliciting;
        c.enter(.waiting, now + (@as(u64, second) << @intCast(@min(c.setbacks - 1, 6))));
    }

    fn lose(c: *Client, why: Lost) void {
        c.held = false;
        c.events = .{ .lost = why };
    }

    /// Back to what is held, or to the start.
    fn settle(c: *Client, now: u64) void {
        if (!c.held) return c.setBack(now);
        c.enter(.bound, if (c.lease.renew_at > now) c.lease.renew_at else now + 60 * second);
    }

    fn expireItems(c: *Client, now: u64) void {
        var i: usize = 0;
        var gone = c.lease;
        while (i < c.lease.items.len) {
            if (c.lease.items.items[i].valid_until <= now) c.lease.drop(i) else i += 1;
        }
        if (c.lease.items.len != 0) {
            c.events.bound = true;
            return;
        }
        // The event tells what was lost.
        std.mem.swap(Lease, &gone, &c.lease);
        c.lose(.expired);
        c.open(now, .soliciting);
    }

    fn timeout(c: *Client, now: u64) void {
        const p = c.pace();
        const spent = (p.tries != 0 and c.tries >= p.tries) or (p.for_ms != 0 and now >= c.began + p.for_ms);
        switch (c.state) {
            .idle => c.deadline = never,
            .waiting => c.open(now, c.next),
            .soliciting => if (c.chosen != null) c.open(now, .requesting) else c.transmit(now),
            .requesting, .declining => if (spent) c.settle(now) else c.transmit(now),
            // No answer: what is held stays good for its time (section 18.2.3).
            .confirming => if (spent) c.settle(now) else c.transmit(now),
            .bound => if (now >= c.lease.rebind_at) c.open(now, .rebinding) else c.open(now, .renewing),
            .renewing => if (now >= c.lease.rebind_at) c.open(now, .rebinding) else c.transmit(now),
            .rebinding => c.transmit(now),
            .releasing => if (spent) c.enter(.idle, never) else c.transmit(now),
            .informing => c.transmit(now),
            .informed => c.delay(now, .informing),
        }
    }

    // ---- receiving ----

    /// Hand in the payload of every UDP datagram that came to port 546 of the interface.
    pub fn receive(c: *Client, now: u64, bytes: []const u8) void {
        const m = message.Message.parse(bytes) catch return;
        if (m.xid != c.xid) return;
        c.take(now, &m) catch return;
    }

    fn take(c: *Client, now: u64, m: *const message.Message) message.Error!void {
        switch (c.state) {
            .soliciting => if (m.type != .advertise and m.type != .reply) return,
            .idle, .waiting, .bound, .informed => return,
            else => if (m.type != .reply) return,
        }
        const o = m.options;
        const server = try o.duid(code.server_id) orelse return;
        // The identifier must be there exactly when it was sent (section 16.10).
        const id = try o.duid(code.client_id);
        var duid_buf: [10]u8 = undefined;
        if (c.state == .informing and c.options.anonymous) {
            if (id != null) return;
        } else if (id == null or !std.mem.eql(u8, id.?, c.duid(&duid_buf))) return;
        if (c.options.servers.len != 0) {
            for (c.options.servers) |s| {
                if (std.mem.eql(u8, s, server)) break;
            } else return;
        }

        if (try o.int(u32, code.sol_max_rt)) |v| if (v >= 60 and v <= 86400) {
            c.sol_max = @as(u64, v) * second;
        };
        if (try o.int(u32, code.inf_max_rt)) |v| if (v >= 60 and v <= 86400) {
            c.inf_max = @as(u64, v) * second;
        };
        const status = try o.status();
        switch (c.state) {
            .soliciting => {
                if (m.type == .reply) {
                    if (!c.options.rapid_commit or try o.get(code.rapid_commit) == null) return;
                    if (status != .success) return;
                    return c.adopt(now, o, server);
                }
                if (status != .success) return;
                try c.consider(now, o, server);
            },
            .requesting => {
                if (!std.mem.eql(u8, server, c.chosen.?.server.slice())) return;
                switch (status) {
                    .success => try c.adopt(now, o, server),
                    // It is asked again, at the usual pace.
                    .unspecified, .use_multicast => {},
                    else => c.settle(now),
                }
            },
            .renewing, .rebinding => {
                if (c.state == .renewing and !std.mem.eql(u8, server, c.lease.server.slice())) return;
                if (status == .success) try c.adopt(now, o, server);
            },
            .confirming => {
                if (c.lease.has(.prefix)) {
                    if (status == .success) try c.adopt(now, o, server);
                } else if (status == .success) {
                    c.setbacks = 0;
                    c.settle(now);
                } else if (status == .not_on_link) {
                    c.lose(.refused);
                    c.open(now, .soliciting);
                }
            },
            .releasing => {
                if (std.mem.eql(u8, server, c.lease.server.slice())) c.enter(.idle, never);
            },
            .declining => {
                if (std.mem.eql(u8, server, c.lease.server.slice())) c.settle(now);
            },
            .informing => {
                if (status != .success) return;
                c.settings = readSettings(o);
                c.events.settings = true;
                const refresh = (try o.int(u32, code.refresh_time)) orelse 86400;
                c.enter(.informed, now + @as(u64, std.math.clamp(refresh, 600, 86400)) * second);
            },
            .idle, .waiting, .bound, .informed => {},
        }
    }

    /// An advertisement: keep the best one (section 18.2.9).
    fn consider(c: *Client, now: u64, o: message.Options, server: []const u8) message.Error!void {
        var l: Lease = .{};
        _ = try c.merge(now, o, &l);
        const kinds = @as(u8, @intFromBool(l.has(.address))) + @intFromBool(l.has(.prefix));
        if (kinds == 0) return;
        const preference = (try o.int(u8, code.preference)) orelse 0;
        const better = if (c.chosen) |*b| preference > b.preference or (preference == b.preference and kinds > b.kinds) else true;
        if (better) c.chosen = .{ .server = .of(server), .preference = preference, .kinds = kinds };
        if (preference == 255 or c.tries > 1) c.open(now, .requesting);
    }

    /// A reply with leases.
    fn adopt(c: *Client, now: u64, o: message.Options, server: []const u8) message.Error!void {
        var l: Lease = if (c.held) c.lease else .{};
        const result = try c.merge(now, o, &l);
        if (result.no_binding and c.state != .requesting) {
            // The server that answered can give it anew (section 18.2.10.1).
            c.chosen = .{ .server = .of(server), .preference = 0, .kinds = 0 };
            return c.open(now, .requesting);
        }
        if (!result.touched) {
            // While renewing: as if nothing had come. Else this server has nothing for us.
            if (c.state == .requesting or c.state == .soliciting) c.settle(now);
            return;
        }
        if (l.items.len == 0) {
            c.lose(.refused);
            return c.setBack(now);
        }
        l.server = .of(server);
        l.settings = readSettings(o);
        if (c.held and sameButTimes(&c.lease, &l)) c.events.renewed = true else c.events.bound = true;
        c.lease = l;
        c.held = true;
        // A new address may turn out to be taken, again and again.
        if (c.state != .requesting and c.state != .soliciting) c.setbacks = 0;
        c.enter(.bound, l.renew_at);
    }

    const Merged = struct { touched: bool = false, no_binding: bool = false };

    /// Put what a message grants into `l`, and take out what it ends. `renew_at` and `rebind_at`
    /// are set when something was granted.
    fn merge(c: *Client, now: u64, o: message.Options, l: *Lease) message.Error!Merged {
        var result: Merged = .{};
        var t1: u64 = message.infinity;
        var t2: u64 = message.infinity;
        // Of what this message grants, in seconds.
        var shortest: u64 = message.infinity;
        var least_valid: u64 = message.infinity;
        var it = o.iterator();
        while (it.next()) |x| {
            const a = try message.Association.parse(x) orelse continue;
            if (!c.wants(a.kind) or !std.mem.eql(u8, &a.id, &c.iaid(a.kind))) continue;
            if (a.t1 > a.t2 and a.t2 != 0) continue;
            switch (try a.options.status()) {
                .success => {},
                .no_binding => {
                    result.no_binding = true;
                    continue;
                },
                else => continue,
            }
            var granted = false;
            var items = a.items();
            while (try items.next()) |i| {
                if (i.status != .success or i.preferred > i.valid) continue;
                if (!usable(a.kind, &i)) continue;
                const new: Held = .{
                    .kind = a.kind,
                    .address = if (a.kind == .prefix) i.address.masked(i.len) else i.address,
                    .len = i.len,
                    .preferred_until = after(now, i.preferred),
                    .valid_until = after(now, i.valid),
                };
                const known: ?usize = for (l.items.slice(), 0..) |*h, n| {
                    if (h.same(&new)) break n;
                } else null;
                if (i.valid == 0) {
                    if (known) |n| l.drop(n);
                    result.touched = result.touched or known != null;
                    continue;
                }
                if (known) |n| l.items.items[n] = new else {
                    if (i.valid < c.options.min_lease or l.items.len == l.items.items.len) continue;
                    l.items.add(new);
                }
                granted = true;
                shortest = @min(shortest, if (i.preferred == 0) i.valid else i.preferred);
                least_valid = @min(least_valid, i.valid);
            }
            if (granted) {
                result.touched = true;
                if (a.t1 != 0) t1 = @min(t1, a.t1) else t1 = @min(t1, part(shortest, 5));
                if (a.t2 != 0) t2 = @min(t2, a.t2) else t2 = @min(t2, part(shortest, 8));
            }
        }
        if (shortest != message.infinity or t1 != message.infinity) {
            // Not all the time, and not after the end.
            t1 = std.math.clamp(t1, c.options.min_lease / 2, @max(least_valid, c.options.min_lease / 2));
            t2 = std.math.clamp(t2, t1, @max(least_valid, t1));
        }
        if (result.touched) {
            l.renew_at = after(now, t1);
            l.rebind_at = after(now, t2);
        }
        return result;
    }
    fn part(v: u64, tenths: u64) u64 {
        return if (v == message.infinity) v else v * tenths / 10;
    }
    fn after(now: u64, seconds: u64) u64 {
        return if (seconds >= message.infinity) never else now + seconds * second;
    }

    fn wants(c: *const Client, kind: Kind) bool {
        return if (kind == .address) c.options.address else c.options.prefix != null;
    }

    // ---- sending ----

    /// This client's DUID.
    pub fn duid(c: *const Client, buf: *[10]u8) []const u8 {
        if (!c.options.anonymous) if (c.options.duid) |d| return d;
        buf.* = message.duidOf(c.options.mac);
        return buf;
    }
    pub fn iaid(c: *const Client, kind: Kind) [4]u8 {
        const m = c.options.mac;
        // RFC 7844 sections 4.5 and 4.5.2.
        if (c.options.anonymous) return if (kind == .prefix) @splat(0) else .{ 0, m[0], m[1], m[2] };
        return c.options.iaid orelse m[2..6].*;
    }

    fn write(c: *Client, now: u64, buf: *[message.max_len]u8) message.WriteError![]const u8 {
        const kind: message.Type = switch (c.state) {
            .soliciting => .solicit,
            .requesting => .request,
            // With a prefix, a rebind does what a confirm does for addresses (section 18.2.5).
            .confirming => if (c.lease.has(.prefix)) .rebind else .confirm,
            .renewing => .renew,
            .rebinding => .rebind,
            .releasing => .release,
            .declining => .decline,
            else => .information_request,
        };
        // Written in some order, then put in another when nothing should be learnt from it.
        var parts: [8][2]usize = undefined;
        var count: usize = 0;
        var scratch: [message.max_len]u8 = undefined;
        var w: message.Writer = .{ .buf = &scratch };
        const mark = struct {
            fn mark(p: *[8][2]usize, n: *usize, from: usize, to: usize) void {
                if (from == to) return;
                p[n.*] = .{ from, to };
                n.* += 1;
            }
        }.mark;

        var duid_buf: [10]u8 = undefined;
        var at = w.at;
        if (kind != .information_request or !c.options.anonymous) try w.put(code.client_id, c.duid(&duid_buf));
        mark(&parts, &count, at, w.at);
        at = w.at;
        switch (kind) {
            .request => try w.put(code.server_id, c.chosen.?.server.slice()),
            .renew, .release, .decline => try w.put(code.server_id, c.lease.server.slice()),
            else => {},
        }
        mark(&parts, &count, at, w.at);
        at = w.at;
        try w.putInt(code.elapsed_time, u16, @intCast(@min((now -| c.began) / 10, 0xffff)));
        mark(&parts, &count, at, w.at);
        at = w.at;
        if (kind == .solicit and c.options.rapid_commit) try w.put(code.rapid_commit, "");
        mark(&parts, &count, at, w.at);
        for ([_]Kind{ .address, .prefix }) |k| {
            at = w.at;
            try c.writeAssociation(&w, k, kind);
            mark(&parts, &count, at, w.at);
        }
        at = w.at;
        switch (kind) {
            .solicit, .request, .renew, .rebind => try c.writeWanted(&w, &.{ code.dns, code.search, code.sol_max_rt }),
            .information_request => try c.writeWanted(&w, &.{ code.dns, code.search, code.refresh_time, code.inf_max_rt }),
            else => {},
        }
        mark(&parts, &count, at, w.at);

        if (c.options.anonymous) c.random.shuffle([2]usize, parts[0..count]);
        var out: message.Writer = .{ .buf = buf };
        try out.header(kind, c.xid);
        for (parts[0..count]) |p| try out.bytes(scratch[p[0]..p[1]]);
        return out.written();
    }

    fn writeAssociation(c: *Client, w: *message.Writer, k: Kind, kind: message.Type) message.WriteError!void {
        if (!c.wants(k) or kind == .information_request) return;
        const only: ?Held = if (kind == .decline) c.declined else null;
        switch (kind) {
            .decline => if (k != .address) return,
            .confirm, .release => if (!c.lease.has(k)) return,
            else => {},
        }
        const m = try w.beginAssociation(k, c.iaid(k));
        if (only) |i| {
            try w.putItem(k, .{ .address = i.address, .len = i.len, .preferred = 0, .valid = 0 });
        } else if (c.held or kind == .release) {
            for (c.lease.items.slice()) |*i| if (i.kind == k)
                try w.putItem(k, .{ .address = i.address, .len = i.len, .preferred = 0, .valid = 0 });
        }
        if (k == .prefix and (kind == .solicit or kind == .request) and !c.options.anonymous and !(c.held and c.lease.has(.prefix))) {
            // The length alone is a wish (RFC 8168).
            if (c.options.prefix.? != 0) try w.putItem(k, .{ .address = .unspecified, .len = c.options.prefix.?, .preferred = 0, .valid = 0 });
        }
        w.end(m);
    }

    fn writeWanted(c: *Client, w: *message.Writer, comptime codes: []const u16) message.WriteError!void {
        var list = codes[0..codes.len].*;
        if (c.options.anonymous) c.random.shuffle(u16, &list);
        const m = try w.begin(code.option_request);
        for (list) |v| try w.int(u16, v);
        w.end(m);
    }
};

/// Whether a host can have this address, or a router this prefix.
fn usable(kind: Kind, i: *const message.Item) bool {
    const a = i.address;
    if (a.isMulticast() or a.isLinkLocal() or a.isLoopback() or a.isUnspecified() or a.isV4Mapped()) return false;
    return kind == .address or (i.len >= 16 and i.len <= 127);
}

fn sameButTimes(a: *const Lease, b: *const Lease) bool {
    if (a.items.len != b.items.len) return false;
    for (a.items.slice()) |*x| {
        for (b.items.slice()) |*y| {
            if (x.same(y)) break;
        } else return false;
    }
    if (a.settings.dns.len != b.settings.dns.len or a.settings.search.len != b.settings.search.len) return false;
    for (a.settings.dns.slice(), b.settings.dns.slice()) |x, y| if (!x.eql(y)) return false;
    for (a.settings.search.slice(), b.settings.search.slice()) |*x, *y| if (!std.mem.eql(u8, x.slice(), y.slice())) return false;
    return true;
}

/// Name servers and search list. What is malformed or unusable is left out.
pub fn readSettings(o: message.Options) Settings {
    var s: Settings = .{};
    if (o.get(code.dns) catch null) |v| if (v.len % 16 == 0) {
        var at: usize = 0;
        while (at < v.len) : (at += 16) {
            const a: Address = .{ .bytes = v[at..][0..16].* };
            // A link-local one is right for a home router.
            if (!a.isMulticast() and !a.isLoopback() and !a.isUnspecified() and !a.isV4Mapped()) s.dns.add(a);
        }
    };
    if (o.get(code.search) catch null) |v| {
        var names: [6]text.Name = undefined;
        for (text.readNames(v, false, &names) catch names[0..0]) |n| s.search.add(n);
    }
    return s;
}
