//! The connection table: fixed memory, a keyed hash, and an eviction order that a flood
//! cannot turn against established connections.
//!
//! * Entries come from a free list over the caller's array; nothing is ever allocated.
//! * The hash is SipHash under a key the caller draws at random, so an attacker cannot aim
//!   many connections at one bucket.
//! * Connections that have proven nothing (half-open TCP, UDP and ICMP, finished TCP) sit on
//!   an eviction list, oldest first, one list per direction. Established TCP is on neither
//!   list and only leaves by finishing or timing out.
//! * Inbound connections may hold at most `inbound_max` entries, so the host can always open
//!   connections of its own.

const std = @import("std");
const t = @import("types.zig");
const tcp = @import("tcp.zig");
const table = @import("table.zig");

pub const nil: u32 = std.math.maxInt(u32);

/// Identifies a connection whichever way a packet travels.
pub const Key = struct {
    family: t.Family,
    protocol: u8,
    a: t.Addr,
    b: t.Addr,
    a_port: u16,
    b_port: u16,

    pub fn eql(x: Key, y: Key) bool {
        return x.protocol == y.protocol and x.a_port == y.a_port and x.b_port == y.b_port and
            x.a.eql(y.a) and x.b.eql(y.b);
    }

    /// Key for a packet, and whether the packet's source is side `b`. TCP, UDP and unknown
    /// protocols put the lower endpoint first.
    pub fn of(protocol: u8, src: t.Addr, sport: u16, dst: t.Addr, dport: u16) struct { Key, bool } {
        const swap = if (src.int() != dst.int()) src.int() > dst.int() else sport > dport;
        const k: Key = if (swap)
            .{ .family = src.family, .protocol = protocol, .a = dst, .b = src, .a_port = dport, .b_port = sport }
        else
            .{ .family = src.family, .protocol = protocol, .a = src, .b = dst, .a_port = sport, .b_port = dport };
        return .{ k, swap };
    }

    /// Key for an ICMP query: `a` is the side that asks, so two hosts pinging each other with
    /// the same identifier are two connections.
    pub fn ofQuery(protocol: u8, asker: t.Addr, answerer: t.Addr, id: u16, request_type: u8) Key {
        return .{ .family = asker.family, .protocol = protocol, .a = asker, .b = answerer, .a_port = id, .b_port = request_type };
    }
};

pub const Timeouts = struct {
    /// A SYN, or a SYN and its answer, and no more.
    tcp_opening: u64 = 30 * std.time.ns_per_s,
    /// RFC 5382 REQ-5: at least 2 hours 4 minutes.
    tcp_established: u64 = 7440 * std.time.ns_per_s,
    /// RFC 5382 REQ-5: at least 4 minutes.
    tcp_closing: u64 = 240 * std.time.ns_per_s,
    tcp_time_wait: u64 = 120 * std.time.ns_per_s,
    tcp_closed: u64 = 10 * std.time.ns_per_s,
    /// Nothing has come back yet.
    udp_new: u64 = 30 * std.time.ns_per_s,
    /// RFC 4787 REQ-5: at least 2 minutes.
    udp_replied: u64 = 120 * std.time.ns_per_s,
    icmp: u64 = 30 * std.time.ns_per_s,
    other: u64 = 600 * std.time.ns_per_s,
};

pub const Entry = struct {
    used: bool = false,
    key: Key = undefined,
    /// The first packet, as the rules saw it.
    subject: table.Subject = undefined,
    /// Whether the side that started it is `key.b`.
    starter_is_b: bool = false,
    replied: bool = false,
    tcp: tcp.Connection = .{},
    expires: u64 = 0,
    /// The rule set generation that last approved this connection, and its rule there.
    generation: u32 = 0,
    rule: ?u16 = null,
    packets: [2]u64 = .{ 0, 0 },
    bytes: [2]u64 = .{ 0, 0 },
    /// Distinguishes this use of the slot from earlier and later ones.
    serial: u32 = 0,
    /// Hash chain, or free list.
    next: u32 = nil,
    evictable: bool = false,
    older: u32 = nil,
    newer: u32 = nil,

    pub fn stage(e: *const Entry) tcp.Stage {
        return e.tcp.stage();
    }
};

const List = struct { oldest: u32 = nil, newest: u32 = nil };

pub const Table = struct {
    entries: []Entry,
    buckets: []u32,
    key: [16]u8,
    timeouts: Timeouts,
    inbound_max: u32,
    free: u32 = nil,
    count: [2]u32 = .{ 0, 0 },
    lists: [2]List = .{ .{}, .{} },
    evicted: u64 = 0,
    serial: u32 = 0,
    sweep_at: u32 = 0,

    pub fn init(entries: []Entry, buckets: []u32, key: [16]u8, timeouts: Timeouts, inbound_max: u32) Table {
        std.debug.assert(entries.len < nil and buckets.len > 0);
        var self: Table = .{ .entries = entries, .buckets = buckets, .key = key, .timeouts = timeouts, .inbound_max = inbound_max };
        self.clear();
        return self;
    }

    pub fn clear(self: *Table) void {
        @memset(self.buckets, nil);
        self.free = nil;
        var i = self.entries.len;
        while (i > 0) {
            i -= 1;
            self.entries[i] = .{ .next = self.free };
            self.free = @intCast(i);
        }
        self.count = .{ 0, 0 };
        self.lists = .{ .{}, .{} };
    }

    pub fn len(self: *const Table) u32 {
        return self.count[0] + self.count[1];
    }

    fn bucketOf(self: *const Table, k: Key) *u32 {
        var h = std.crypto.auth.siphash.SipHash64(1, 3).init(&self.key);
        h.update(&.{ @intFromEnum(k.family), k.protocol });
        h.update(&k.a.bytes);
        h.update(&k.b.bytes);
        var ports: [4]u8 = undefined;
        std.mem.writeInt(u16, ports[0..2], k.a_port, .little);
        std.mem.writeInt(u16, ports[2..4], k.b_port, .little);
        h.update(&ports);
        return &self.buckets[@intCast(h.finalInt() % self.buckets.len)];
    }

    /// The live entry for `k`. Expired entries are as good as gone.
    pub fn find(self: *const Table, k: Key, now: u64) ?u32 {
        var i = self.bucketOf(k).*;
        while (i != nil) : (i = self.entries[i].next) {
            const e = &self.entries[i];
            if (e.key.eql(k)) return if (e.expires > now) i else null;
        }
        return null;
    }

    /// Slots `insert` looks at for expired entries before it counts what is free.
    const insert_sweep = 4;

    /// Whether `insert` would find room, evicting if it must.
    pub fn hasRoom(self: *const Table, k: Key, d: t.Direction, now: u64) bool {
        if (self.free != nil and !self.inboundFull(d) or self.victim(d) != null) return true;
        // Then only what `insert` clears away first can help: expired entries, and an earlier
        // connection with the same key.
        const need_inbound = self.inboundFull(d);
        for (0..@min(insert_sweep, self.entries.len)) |i| {
            const e = &self.entries[(self.sweep_at + i) % self.entries.len];
            if (e.used and e.expires <= now and (!need_inbound or e.subject.direction == .in)) return true;
        }
        var i = self.bucketOf(k).*;
        while (i != nil) : (i = self.entries[i].next) {
            const e = &self.entries[i];
            if (e.key.eql(k)) return !need_inbound or e.subject.direction == .in;
        }
        return false;
    }

    fn inboundFull(self: *const Table, d: t.Direction) bool {
        return d == .in and self.count[@intFromEnum(t.Direction.in)] >= self.inbound_max;
    }

    fn victim(self: *const Table, d: t.Direction) ?u32 {
        const in = self.lists[@intFromEnum(t.Direction.in)].oldest;
        if (in != nil) return in;
        // Outside traffic never pushes out connections this host started.
        if (d == .in) return null;
        const out = self.lists[@intFromEnum(t.Direction.out)].oldest;
        return if (out != nil) out else null;
    }

    /// Add a connection nobody has answered yet. Null when only established connections are
    /// left to evict. The caller has made sure there is no live entry with this key.
    pub fn insert(self: *Table, k: Key, subject: table.Subject, starter_is_b: bool, now: u64) ?u32 {
        self.sweep(now, insert_sweep);
        const bucket = self.bucketOf(k);
        var i = bucket.*;
        while (i != nil) : (i = self.entries[i].next) if (self.entries[i].key.eql(k)) {
            self.remove(i); // expired, but not swept yet
            break;
        };
        if (self.free == nil or self.inboundFull(subject.direction)) {
            self.remove(self.victim(subject.direction) orelse return null);
            self.evicted += 1;
        }
        i = self.free;
        const e = &self.entries[i];
        self.free = e.next;
        self.serial +%= 1;
        e.* = .{ .used = true, .key = k, .subject = subject, .starter_is_b = starter_is_b, .serial = self.serial, .next = bucket.* };
        bucket.* = i;
        self.count[@intFromEnum(subject.direction)] += 1;
        return i;
    }

    pub fn remove(self: *Table, i: u32) void {
        const e = &self.entries[i];
        std.debug.assert(e.used);
        self.unlist(i);
        var link = self.bucketOf(e.key);
        while (link.* != i) link = &self.entries[link.*].next;
        link.* = e.next;
        self.count[@intFromEnum(e.subject.direction)] -= 1;
        e.* = .{ .next = self.free };
        self.free = i;
    }

    /// Restart the timer for the state the entry is now in, and put it where that state
    /// belongs in the eviction order. Only a first packet or a change of state moves an
    /// entry to the back of the queue: repeating a SYN does not keep it alive.
    pub fn touch(self: *Table, i: u32, now: u64) void {
        const e = &self.entries[i];
        const tm = &self.timeouts;
        const is_tcp = e.key.protocol == t.proto.tcp;
        const stage = e.stage();
        const timeout = switch (e.key.protocol) {
            t.proto.tcp => switch (stage) {
                .opening => tm.tcp_opening,
                .established => tm.tcp_established,
                .closing => tm.tcp_closing,
                .time_wait => tm.tcp_time_wait,
                .closed => tm.tcp_closed,
            },
            t.proto.udp => if (e.replied) tm.udp_replied else tm.udp_new,
            t.proto.icmp, t.proto.icmpv6 => tm.icmp,
            else => tm.other,
        };
        e.expires = now +| timeout;
        const evictable = !is_tcp or switch (stage) {
            .established, .closing => false,
            else => true,
        };
        const keep_place = is_tcp and e.evictable and evictable;
        if (keep_place) return;
        self.unlist(i);
        if (evictable) self.enlist(i);
    }

    fn enlist(self: *Table, i: u32) void {
        const e = &self.entries[i];
        const list = &self.lists[@intFromEnum(e.subject.direction)];
        e.evictable = true;
        e.older = list.newest;
        e.newer = nil;
        if (list.newest != nil) self.entries[list.newest].newer = i else list.oldest = i;
        list.newest = i;
    }

    fn unlist(self: *Table, i: u32) void {
        const e = &self.entries[i];
        if (!e.evictable) return;
        const list = &self.lists[@intFromEnum(e.subject.direction)];
        if (e.older != nil) self.entries[e.older].newer = e.newer else list.oldest = e.newer;
        if (e.newer != nil) self.entries[e.newer].older = e.older else list.newest = e.older;
        e.evictable = false;
        e.older = nil;
        e.newer = nil;
    }

    /// Look at the next `budget` slots and free the expired ones.
    pub fn sweep(self: *Table, now: u64, budget: u32) void {
        for (0..@min(budget, self.entries.len)) |_| {
            if (self.sweep_at >= self.entries.len) self.sweep_at = 0;
            const e = &self.entries[self.sweep_at];
            if (e.used and e.expires <= now) self.remove(self.sweep_at);
            self.sweep_at += 1;
        }
    }

    /// Every link consistent. For tests: it walks the whole table.
    pub fn check(self: *const Table) error{Corrupt}!void {
        var used: [2]u32 = .{ 0, 0 };
        var listed: u32 = 0;
        for (self.entries) |*e| if (e.used) {
            used[@intFromEnum(e.subject.direction)] += 1;
            if (e.evictable) listed += 1;
        };
        if (!std.meta.eql(used, self.count) or self.count[0] > self.inbound_max) return error.Corrupt;
        var chained: u32 = 0;
        for (self.buckets) |*b| {
            var i = b.*;
            while (i != nil) : (i = self.entries[i].next) {
                if (!self.entries[i].used or self.bucketOf(self.entries[i].key) != b) return error.Corrupt;
                chained += 1;
                if (chained > self.entries.len) return error.Corrupt;
            }
        }
        if (chained != self.len()) return error.Corrupt;
        var free: u32 = 0;
        var i = self.free;
        while (i != nil) : (i = self.entries[i].next) {
            free += 1;
            if (self.entries[i].used or free > self.entries.len) return error.Corrupt;
        }
        if (free + chained != self.entries.len) return error.Corrupt;
        for (self.lists, 0..) |list, d| {
            var older = nil;
            i = list.oldest;
            while (i != nil) : (i = self.entries[i].newer) {
                const e = &self.entries[i];
                if (listed == 0 or !e.evictable or e.older != older or @intFromEnum(e.subject.direction) != d) return error.Corrupt;
                listed -= 1;
                older = i;
            }
            if (list.newest != older) return error.Corrupt;
        }
        if (listed != 0) return error.Corrupt;
    }
};
