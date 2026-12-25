//! The compiled rule set: a flat table with no pointers, so it can be copied, checked and
//! swapped as one value. `lang.zig` writes it; `match` reads it.

const std = @import("std");
const t = @import("types.zig");
const lim = @import("limit.zig");
const packet = @import("packet.zig");

pub const max_rules = 256;
pub const max_prefixes = 1024;
pub const max_ports = 512;
pub const max_limits = 64;
pub const max_skips = 8;
pub const max_text = 4096;

/// A run of entries in one of the table's pools, or "anything" when `len` is 0.
pub const Span = struct {
    first: u16 = 0,
    len: u16 = 0,
    negated: bool = false,

    fn within(s: Span, n: usize) bool {
        return @as(usize, s.first) + s.len <= n and !(s.negated and s.len == 0);
    }
};

pub const Rule = struct {
    verdict: t.Verdict,
    direction: t.Direction,
    family: ?t.Family = null,
    protocol: ?u8 = null,
    icmp_type: ?u8 = null,
    iface: t.Iface = .{},
    src: Span = .{},
    dst: Span = .{},
    sport: Span = .{},
    dport: Span = .{},
    /// Index into `limits`.
    limit: ?u8 = null,
    label: Span = .{},
    /// Line in the source text.
    line: u32 = 0,
};

/// The first thing about a rule that a packet does not satisfy.
pub const Miss = enum(u8) {
    direction,
    interface,
    family,
    protocol,
    icmp_type,
    source,
    source_port,
    destination,
    destination_port,
    limit,

    pub fn text(m: Miss) []const u8 {
        return switch (m) {
            .direction => "other direction",
            .interface => "other interface",
            .family => "other IP version",
            .protocol => "other protocol",
            .icmp_type => "other ICMP type",
            .source => "source address does not match",
            .source_port => "source port does not match",
            .destination => "destination address does not match",
            .destination_port => "destination port does not match",
            .limit => "matches, but the rate limit is used up",
        };
    }
};

/// What a rule can ask about: a packet that starts a connection, or the first packet of an
/// existing one, remembered.
pub const Subject = struct {
    direction: t.Direction,
    iface: t.Iface,
    src: t.Addr,
    dst: t.Addr,
    protocol: u8,
    sport: u16,
    dport: u16,
    /// Set for ICMP and ICMPv6.
    icmp_type: ?u8,
};

pub const Table = struct {
    rules: [max_rules]Rule = undefined,
    prefixes: [max_prefixes]t.Prefix = undefined,
    ports: [max_ports]t.PortRange = undefined,
    limits: [max_limits]lim.Limit = undefined,
    skips: [max_skips]t.Iface = undefined,
    text: [max_text]u8 = undefined,
    n_rules: u16 = 0,
    n_prefixes: u16 = 0,
    n_ports: u16 = 0,
    n_limits: u8 = 0,
    n_skips: u8 = 0,
    n_text: u16 = 0,
    /// Set by `lang.compile` when all of the text is in.
    complete: bool = false,
    default_in: t.Verdict = .drop,
    default_out: t.Verdict = .accept,

    /// Back to the empty rule set: nothing in, everything out. The pools are left alone.
    pub fn reset(self: *Table) void {
        self.n_rules = 0;
        self.n_prefixes = 0;
        self.n_ports = 0;
        self.n_limits = 0;
        self.n_skips = 0;
        self.n_text = 0;
        self.complete = false;
        self.default_in = .drop;
        self.default_out = .accept;
    }

    pub fn ruleSlice(self: *const Table) []const Rule {
        return self.rules[0..self.n_rules];
    }

    pub fn skipSlice(self: *const Table) []const t.Iface {
        return self.skips[0..self.n_skips];
    }

    pub fn default(self: *const Table, d: t.Direction) t.Verdict {
        return if (d == .in) self.default_in else self.default_out;
    }

    pub fn label(self: *const Table, r: *const Rule) []const u8 {
        return self.text[r.label.first..][0..r.label.len];
    }

    pub fn prefixesOf(self: *const Table, s: Span) []const t.Prefix {
        return self.prefixes[s.first..][0..s.len];
    }

    pub fn portsOf(self: *const Table, s: Span) []const t.PortRange {
        return self.ports[s.first..][0..s.len];
    }

    pub fn skipsIface(self: *const Table, iface: t.Iface) bool {
        for (self.skipSlice()) |s| if (s.eql(iface)) return true;
        return false;
    }

    /// Finished, every index and length inside its pool, every value in range. A table that
    /// passes cannot make `match` read out of bounds, whoever wrote it.
    pub fn valid(self: *const Table) bool {
        if (!self.complete) return false;
        if (self.n_rules > max_rules or self.n_prefixes > max_prefixes or self.n_ports > max_ports or
            self.n_limits > max_limits or self.n_skips > max_skips or self.n_text > max_text) return false;
        for (self.prefixes[0..self.n_prefixes]) |p| if (p.len > p.addr.bits()) return false;
        for (self.ports[0..self.n_ports]) |p| if (p.first > p.last) return false;
        for (self.limits[0..self.n_limits]) |l| if (!l.valid()) return false;
        for (self.ruleSlice()) |r| {
            if (!r.src.within(self.n_prefixes) or !r.dst.within(self.n_prefixes)) return false;
            if (!r.sport.within(self.n_ports) or !r.dport.within(self.n_ports)) return false;
            if (!r.label.within(self.n_text)) return false;
            if (r.limit) |i| if (i >= self.n_limits or r.verdict != .accept) return false;
        }
        return true;
    }

    /// Null when the rule matches, its rate limit aside.
    pub fn match(self: *const Table, r: *const Rule, s: *const Subject) ?Miss {
        if (r.direction != s.direction) return .direction;
        if (!r.iface.isAny() and !r.iface.eql(s.iface)) return .interface;
        if (r.family) |f| if (f != s.src.family) return .family;
        if (r.protocol) |p| if (p != s.protocol) return .protocol;
        if (r.icmp_type) |i| if (i != s.icmp_type) return .icmp_type;
        if (!self.hasAddr(r.src, s.src)) return .source;
        if (!self.hasPort(r.sport, s.sport)) return .source_port;
        if (!self.hasAddr(r.dst, s.dst)) return .destination;
        if (!self.hasPort(r.dport, s.dport)) return .destination_port;
        return null;
    }

    fn hasAddr(self: *const Table, span: Span, a: t.Addr) bool {
        if (span.len == 0) return true;
        for (self.prefixesOf(span)) |p| if (p.contains(a)) return !span.negated;
        return span.negated;
    }

    fn hasPort(self: *const Table, span: Span, port: u16) bool {
        if (span.len == 0) return true;
        for (self.portsOf(span)) |p| if (p.contains(port)) return !span.negated;
        return span.negated;
    }

    /// Whether every packet `b` matches is already matched by `a`. May say no when it is so;
    /// never says yes when it is not. `work` is how many prefixes and ports it may compare; at
    /// 0 it says no.
    pub fn covers(self: *const Table, a: *const Rule, b: *const Rule, work: *u32) bool {
        if (a.limit != null or a.direction != b.direction) return false;
        if (!a.iface.isAny() and !a.iface.eql(b.iface)) return false;
        if (a.family != null and a.family != b.family) return false;
        if (a.protocol != null and a.protocol != b.protocol) return false;
        if (a.icmp_type != null and a.icmp_type != b.icmp_type) return false;
        return self.portsCover(a.sport, b.sport, work) and self.portsCover(a.dport, b.dport, work) and
            self.addrsCover(a.src, b.src, work) and self.addrsCover(a.dst, b.dst, work);
    }

    fn spend(work: *u32) bool {
        work.* -|= 1;
        return work.* != 0;
    }

    fn addrsCover(self: *const Table, a: Span, b: Span, work: *u32) bool {
        if (a.len == 0 or std.meta.eql(a, b)) return true;
        if (b.len == 0 or a.negated or b.negated) return false;
        for (self.prefixesOf(b)) |inner| {
            for (self.prefixesOf(a)) |outer| {
                if (!spend(work)) return false;
                if (outer.len <= inner.len and outer.contains(inner.addr)) break;
            } else return false;
        }
        return true;
    }

    fn portsCover(self: *const Table, a: Span, b: Span, work: *u32) bool {
        if (a.len == 0 or std.meta.eql(a, b)) return true;
        if (b.len == 0 or a.negated or b.negated) return false;
        for (self.portsOf(b)) |inner| {
            for (self.portsOf(a)) |outer| {
                if (!spend(work)) return false;
                if (outer.first <= inner.first and outer.last >= inner.last) break;
            } else return false;
        }
        return true;
    }
};
