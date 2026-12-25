//! The filter: one packet in, one verdict out. No I/O, no clock, no allocation; the caller
//! passes the time and owns the memory. Calls must not overlap: hold a lock around them.
//!
//! Order of judgement: the packet's own soundness, fragments, connection tracking, and only
//! then the rules. So rules are only ever asked about packets that start something.

const std = @import("std");
const t = @import("types.zig");
const packet = @import("packet.zig");
const tcp = @import("tcp.zig");
const table = @import("table.zig");
const lang = @import("lang.zig");
const lim = @import("limit.zig");
const conntrack = @import("conntrack.zig");
const fragments = @import("fragments.zig");

pub const Meta = struct {
    direction: t.Direction,
    iface: t.Iface,
    /// Nanoseconds from any fixed start, never going back.
    now: u64,
    /// See `packet.Options`.
    verify_checksum: bool = true,
};

pub const Decision = struct {
    verdict: t.Verdict,
    reason: t.Reason,
    /// The matching rule's index when `reason` is `.rule`.
    rule: ?u16 = null,
    /// Null when the packet was refused before connection tracking.
    state: ?t.State = null,

    fn drop(reason: t.Reason) Decision {
        return .{ .verdict = .drop, .reason = reason };
    }

    fn invalid(reason: t.Reason) Decision {
        return .{ .verdict = .drop, .reason = reason, .state = .invalid };
    }

    pub fn accepted(d: Decision) bool {
        return d.verdict == .accept;
    }
};

/// How `explain` shows its work.
pub const Trace = struct {
    packet: ?packet.Packet = null,
    /// What the rules were asked, if they were.
    subject: ?table.Subject = null,
    /// The rules were asked again because they changed since the connection began.
    recheck: bool = false,
    /// Why each rule before the deciding one did not match.
    misses: [table.max_rules]table.Miss = undefined,
    examined: u16 = 0,
    /// The connection the packet belongs to, as it was before the packet.
    connection: ?conntrack.Entry = null,
};

/// What becomes of tracked connections when the rules change.
pub const Existing = enum {
    /// Ask the new rules about each, when its next packet comes. The default.
    recheck,
    /// Leave them all alone.
    keep,
    /// Forget them all.
    flush,
};

pub const Counter = struct { packets: u64 = 0, bytes: u64 = 0 };

pub const Options = struct {
    /// Random, secret, and drawn anew at each start.
    hash_key: [16]u8,
    timeouts: conntrack.Timeouts = .{},
    fragment_timeout: u64 = 60 * std.time.ns_per_s,
    /// Entries inbound connections may hold; null means three quarters of the table.
    inbound_max: ?u32 = null,
};

/// The memory a filter works in. `Memory` makes one of a fixed size.
pub const Storage = struct {
    tables: *[2]table.Table,
    entries: []conntrack.Entry,
    buckets: []u32,
    fragments: []fragments.Datagram,
    sources: []lim.Source,
};

pub fn Memory(comptime sizes: struct { connections: u32 = 4096, fragments: u32 = 64, sources: u32 = 1024 }) type {
    return struct {
        tables: [2]table.Table,
        entries: [sizes.connections]conntrack.Entry,
        buckets: [sizes.connections]u32,
        fragments: [sizes.fragments]fragments.Datagram,
        sources: [sizes.sources]lim.Source,

        pub fn storage(self: *@This()) Storage {
            return .{
                .tables = &self.tables,
                .entries = &self.entries,
                .buckets = &self.buckets,
                .fragments = &self.fragments,
                .sources = &self.sources,
            };
        }
    };
}

pub const n_reasons = std.enums.values(t.Reason).len;

pub const Firewall = struct {
    tables: *[2]table.Table,
    active: u1 = 0,
    /// Counts rule set loads; 0 means none yet, and everything is dropped.
    generation: u32 = 0,
    /// Connections approved before this generation are asked about again.
    floor: u32 = 0,
    connections: conntrack.Table,
    fragments: fragments.Table,
    sources: lim.Sources,
    buckets: [table.max_limits]lim.Bucket = undefined,
    counters: [table.max_rules]Counter = @splat(.{}),
    default_counters: [2]Counter = .{ .{}, .{} },
    /// How often each reason was given, by `t.Reason` value.
    reasons: [n_reasons]u64 = @splat(0),

    pub fn init(storage: Storage, options: Options) Firewall {
        const n: u32 = @intCast(storage.entries.len);
        const fw: Firewall = .{
            .tables = storage.tables,
            .connections = .init(storage.entries, storage.buckets, options.hash_key, options.timeouts, options.inbound_max orelse n - n / 4),
            .fragments = .{ .slots = storage.fragments, .timeout = options.fragment_timeout },
            .sources = .{ .slots = storage.sources },
        };
        for (fw.tables) |*tab| tab.reset();
        fw.fragments.clear();
        fw.sources.clear();
        return fw;
    }

    pub fn rules(self: *const Firewall) *const table.Table {
        return &self.tables[self.active];
    }

    /// The table `commit` will switch to. The filter never reads it before then, so it may be
    /// written without the caller's lock, by one loader at a time.
    pub fn standby(self: *Firewall) *table.Table {
        return &self.tables[1 - self.active];
    }

    /// Switch to the standby table, whole or not at all. Counters and rate limits start over.
    pub fn commit(self: *Firewall, existing: Existing, now: u64) error{Invalid}!void {
        const next = self.standby();
        if (!next.valid()) return error.Invalid;
        self.active = 1 - self.active;
        self.generation +|= 1;
        self.counters = @splat(.{});
        self.default_counters = .{ .{}, .{} };
        for (self.buckets[0..next.n_limits], next.limits[0..next.n_limits]) |*b, l| b.* = .full(l, now);
        self.sources.clear();
        switch (existing) {
            .keep => {},
            .recheck => {
                self.floor = self.generation;
                self.fragments.clear();
            },
            .flush => {
                self.floor = self.generation;
                self.connections.clear();
                self.fragments.clear();
            },
        }
    }

    /// Compile and switch in one step. On error the rules in force stay in force.
    pub fn load(self: *Firewall, source: []const u8, report: *lang.Report, existing: Existing, now: u64) lang.Error!void {
        try lang.compile(source, self.standby(), report);
        try self.commit(existing, now);
    }

    /// Judge a packet, starting at its IP header, and remember what must be remembered.
    pub fn filter(self: *Firewall, data: []const u8, meta: Meta) Decision {
        const d = self.judge(data, meta, true, null);
        self.reasons[@intFromEnum(d.reason)] += 1;
        const counter = switch (d.reason) {
            .rule => &self.counters[d.rule.?],
            .default_policy => &self.default_counters[@intFromEnum(meta.direction)],
            else => return d,
        };
        counter.packets += 1;
        counter.bytes += data.len;
        return d;
    }

    /// The decision `filter` would make now, and how it is reached. Changes nothing: it is the
    /// same code with the writes left out.
    pub fn explain(self: *Firewall, data: []const u8, meta: Meta, trace: *Trace) Decision {
        trace.* = .{};
        return self.judge(data, meta, false, trace);
    }

    /// Free expired connections. Optional: insertion does it too, a few at a time.
    pub fn tick(self: *Firewall, now: u64, budget: u32) void {
        self.connections.sweep(now, budget);
    }

    // ---- judgement ----

    const Tracked = struct { decision: Decision, entry: u32 = conntrack.nil, from: u1 = 0 };

    fn judge(self: *Firewall, data: []const u8, meta: Meta, write: bool, trace: ?*Trace) Decision {
        if (self.generation == 0) return .drop(.not_configured);
        if (self.rules().skipsIface(meta.iface)) return .{ .verdict = .accept, .reason = .skipped_interface };
        const p = switch (packet.parse(data, .{ .verify_checksum = meta.verify_checksum })) {
            .ok => |p| p,
            .bad => |reason| return .drop(reason),
        };
        if (trace) |tr| tr.packet = p;
        const f = p.fragment orelse {
            return self.track(&p, data.len, meta, write, trace).decision;
        };
        const known = self.fragments.find(meta.direction, &p, meta.now);
        if (known) |slot| return self.moreOf(slot, &p, write);
        if (f.offset != 0) return .drop(.fragment_without_first);

        // Neither is ever long enough to need fragmenting, and both act before the
        // reassembled checksum could be known.
        if (p.l4 == .tcp and (p.l4.tcp.flags.syn or p.l4.tcp.flags.rst)) return .drop(.fragment_bad);
        const slot = self.fragments.slotFor(meta.direction, meta.now) orelse return .drop(.fragment_table_full);
        const r = self.track(&p, data.len, meta, write, trace);
        if (write and r.decision.accepted()) {
            self.fragments.start(slot, meta.direction, &p, meta.now);
            if (p.l4 == .tcp) {
                const seg = p.l4.tcp;
                slot.tcp = .{
                    .entry = r.entry,
                    .serial = self.connections.entries[r.entry].serial,
                    .from = r.from,
                    .first_end = seg.seq +% seg.len +% @intFromBool(seg.flags.fin),
                    .first_len = f.len,
                };
            }
        }
        return r.decision;
    }

    fn moreOf(self: *Firewall, slot: *fragments.Datagram, p: *const packet.Packet, write: bool) Decision {
        switch (self.fragments.next(slot, p, write)) {
            .overlap, .duplicate => return .drop(.fragment_overlap),
            .pass => {},
            .complete => {
                const f = p.fragment.?;
                const tail = slot.tcp;
                const total = if (f.more) slot.total.? else f.offset + f.len;
                if (write) slot.used = false;
                if (tail) |tl| {
                    const e = &self.connections.entries[tl.entry];
                    // The connection may have ended, and its slot moved on, in the meantime.
                    if (e.used and e.serial == tl.serial) {
                        const after = tcp.extend(e.tcp, tl.from, tl.first_end, total - tl.first_len) orelse
                            return .invalid(.tcp_window);
                        if (write) e.tcp = after;
                    }
                }
            },
        }
        return .{ .verdict = .accept, .reason = .fragment_of_accepted };
    }

    fn track(self: *Firewall, p: *const packet.Packet, size: usize, meta: Meta, write: bool, trace: ?*Trace) Tracked {
        if (p.src.eql(p.dst) and p.sport == p.dport) return .{ .decision = .invalid(.same_endpoints) };
        var subject: table.Subject = .{
            .direction = meta.direction,
            .iface = meta.iface,
            .src = p.src,
            .dst = p.dst,
            .protocol = p.protocol,
            .sport = p.sport,
            .dport = p.dport,
            .icmp_type = null,
        };
        var key: conntrack.Key = undefined;
        var from_b = false;
        switch (p.l4) {
            .tcp, .udp, .other => {
                key, from_b = conntrack.Key.of(p.protocol, p.src, p.sport, p.dst, p.dport);
            },
            .none, .fragment => return .{ .decision = .invalid(.bad_l4_header) },
            .icmp, .icmpv6 => |m| {
                subject.icmp_type = m.type;
                switch (icmpKind(p.family, m.type)) {
                    .request => key = .ofQuery(p.protocol, p.src, p.dst, m.id, m.type),
                    .reply => |asked| {
                        key = .ofQuery(p.protocol, p.dst, p.src, m.id, asked);
                        from_b = true;
                    },
                    .failure => return .{ .decision = self.related(p, meta, write, trace) },
                    .untracked => {
                        // RFC 4861 sections 6.1 and 7.1: hop limit 255 proves the sender is on
                        // this link.
                        const discovery = p.family == .v6 and m.type >= 133 and m.type <= 137;
                        // RFC 6980: and it is never fragmented.
                        if (discovery and (p.hop_limit != 255 or m.code != 0 or p.fragment_header)) return .{ .decision = .invalid(.icmp_unexpected) };
                        return .{ .decision = self.ask(&subject, .untracked, meta.now, write, trace) };
                    },
                    .unwanted => return .{ .decision = .invalid(.icmp_unexpected) },
                }
                // Queries have one code (RFC 792, RFC 4443).
                if (m.code != 0) return .{ .decision = .invalid(.icmp_unexpected) };
            },
        }

        if (self.connections.find(key, meta.now)) |i| {
            const e = &self.connections.entries[i];
            const from: u1 = @intFromBool(from_b != e.starter_is_b);
            if (trace) |tr| tr.connection = e.*;
            if (meta.direction != if (from == 0) e.subject.direction else e.subject.direction.other())
                return .{ .decision = .invalid(.wrong_direction) };
            var next = e.tcp;
            const restart = p.l4 == .tcp and switch (tcp.step(e.tcp, from, p.l4.tcp)) {
                .pass => |c| pass: {
                    next = c;
                    break :pass false;
                },
                .drop => |reason| return .{ .decision = .invalid(reason) },
                .restart => true,
            };
            if (!restart) {
                if (self.refusedNow(i, meta.now, write, trace)) |d| return .{ .decision = d };
                const state: t.State = if (e.replied or from == 1) .established else .new;
                if (write) {
                    e.tcp = next;
                    e.replied = e.replied or from == 1;
                    e.packets[from] += 1;
                    e.bytes[from] += size;
                    self.connections.touch(i, meta.now);
                }
                return .{ .decision = .{ .verdict = .accept, .reason = .connection, .state = state }, .entry = i, .from = from };
            }
            if (write) self.connections.remove(i);
        }

        // Nothing tracked: this packet must be one that starts something.
        var first: tcp.Connection = .{};
        switch (p.l4) {
            .tcp => |seg| first = tcp.begin(seg) orelse return .{ .decision = .invalid(.no_connection) },
            .icmp, .icmpv6 => if (from_b) return .{ .decision = .invalid(.icmp_unexpected) },
            else => {},
        }
        const d = self.ask(&subject, .new, meta.now, write, trace);
        if (!d.accepted()) return .{ .decision = d };
        if (!write) {
            if (!self.connections.hasRoom(key, meta.direction, meta.now)) return .{ .decision = .drop(.connection_table_full) };
            return .{ .decision = d };
        }
        const i = self.connections.insert(key, subject, from_b, meta.now) orelse
            return .{ .decision = .drop(.connection_table_full) };
        const e = &self.connections.entries[i];
        e.tcp = first;
        e.generation = self.generation;
        e.rule = d.rule;
        e.packets[0] = 1;
        e.bytes[0] = size;
        self.connections.touch(i, meta.now);
        return .{ .decision = d, .entry = i };
    }

    const IcmpKind = union(enum) { request, reply: u8, failure, untracked, unwanted };

    fn icmpKind(family: t.Family, kind: u8) IcmpKind {
        return switch (family) {
            .v4 => switch (kind) {
                8, 13 => .request,
                0 => .{ .reply = 8 },
                14 => .{ .reply = 13 },
                3, 11, 12 => .failure,
                5, 9, 10 => .untracked,
                // Source quench is ignored since RFC 6633; 15 to 18 are gone since RFC 6918.
                else => .unwanted,
            },
            .v6 => switch (kind) {
                128 => .request,
                129 => .{ .reply = 128 },
                1, 2, 3, 4 => .failure,
                130...137, 143 => .untracked,
                else => .unwanted,
            },
        };
    }

    /// An ICMP error passes when it quotes a packet of a tracked connection that travelled the
    /// other way, and is addressed to that packet's sender.
    fn related(self: *Firewall, p: *const packet.Packet, meta: Meta, write: bool, trace: ?*Trace) Decision {
        const none: Decision = .invalid(.icmp_error_unmatched);
        const q = packet.parseQuoted(p.family, p.payload[8..]) orelse return none;
        if (!q.src.eql(p.dst)) return none;
        var key: conntrack.Key = undefined;
        var from_b = false;
        switch (q.protocol) {
            t.proto.icmp, t.proto.icmpv6 => switch (icmpKind(q.src.family, q.icmp_type)) {
                .request => key = .ofQuery(q.protocol, q.src, q.dst, q.sport, q.icmp_type),
                .reply => |asked| {
                    key = .ofQuery(q.protocol, q.dst, q.src, q.sport, asked);
                    from_b = true;
                },
                else => return none, // never an error about an error (RFC 1122 3.2.2)
            },
            else => {
                key, from_b = conntrack.Key.of(q.protocol, q.src, q.sport, q.dst, q.dport);
            },
        }
        const i = self.connections.find(key, meta.now) orelse return none;
        const e = &self.connections.entries[i];
        if (trace) |tr| tr.connection = e.*;
        const quoted_direction = if (from_b == e.starter_is_b) e.subject.direction else e.subject.direction.other();
        if (quoted_direction != meta.direction.other()) return .invalid(.wrong_direction);
        if (self.refusedNow(i, meta.now, write, trace)) |d| return d;
        return .{ .verdict = .accept, .reason = .related_error, .state = .related };
    }

    /// The new rules' refusal of a connection the old ones let in, or null.
    fn refusedNow(self: *Firewall, i: u32, now: u64, write: bool, trace: ?*Trace) ?Decision {
        const e = &self.connections.entries[i];
        if (e.generation >= self.floor) return null;
        if (trace) |tr| tr.recheck = true;
        const d = self.askRules(&e.subject, .new, now, .ignore_limits, trace);
        if (d.accepted()) {
            if (write) {
                e.generation = self.generation;
                e.rule = d.rule;
            }
            return null;
        }
        if (write) self.connections.remove(i);
        return d;
    }

    fn ask(self: *Firewall, s: *const table.Subject, state: t.State, now: u64, write: bool, trace: ?*Trace) Decision {
        return self.askRules(s, state, now, if (write) .take else .peek, trace);
    }

    const LimitMode = enum { take, peek, ignore_limits };

    /// First match wins. A rule whose rate limit is used up does not match.
    fn askRules(self: *Firewall, s: *const table.Subject, state: t.State, now: u64, mode: LimitMode, trace: ?*Trace) Decision {
        const tab = self.rules();
        if (trace) |tr| tr.subject = s.*;
        for (tab.ruleSlice(), 0..) |*r, i| {
            const miss = tab.match(r, s) orelse miss: {
                const l = r.limit orelse break :miss null;
                if (mode == .ignore_limits or self.withinLimit(l, s, now, mode == .take)) break :miss null;
                break :miss table.Miss.limit;
            };
            if (miss) |m| {
                if (trace) |tr| {
                    tr.misses[i] = m;
                    tr.examined = @intCast(i + 1);
                }
                continue;
            }
            return .{ .verdict = r.verdict, .reason = .rule, .rule = @intCast(i), .state = state };
        }
        return .{ .verdict = tab.default(s.direction), .reason = .default_policy, .state = state };
    }

    fn withinLimit(self: *Firewall, index: u8, s: *const table.Subject, now: u64, take: bool) bool {
        const l = self.rules().limits[index];
        if (l.per_source) {
            const source = lim.sourceOf(s.src);
            var h = std.crypto.auth.siphash.SipHash64(1, 3).init(&self.connections.key);
            h.update(&.{ index, @intFromEnum(source.family) });
            h.update(&source.bytes);
            return self.sources.take(h.finalInt(), index, l, source, now, take);
        }
        const after = self.buckets[index].take(l, now) orelse return false;
        if (take) self.buckets[index] = after;
        return true;
    }
};
