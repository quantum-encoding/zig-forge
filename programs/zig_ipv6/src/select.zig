//! Default address selection (RFC 6724): which source address goes with a destination, and which
//! destination to try first. IPv4 addresses take part as IPv4-mapped ones.

const std = @import("std");
const address = @import("address.zig");
const Address = address.Address;
const Prefix = address.Prefix;

pub const Policy = struct { prefix: Prefix, precedence: u8, label: u8 };

fn row(groups: [8]u16, len: u8, precedence: u8, label: u8) Policy {
    return .{ .prefix = .{ .addr = .fromGroups(groups), .len = len }, .precedence = precedence, .label = label };
}

/// The default policy table (section 2.1). Order does not matter: the longest match counts.
pub const default_policy = [_]Policy{
    row(.{ 0, 0, 0, 0, 0, 0, 0, 1 }, 128, 50, 0),
    row(.{ 0, 0, 0, 0, 0, 0, 0, 0 }, 0, 40, 1),
    row(.{ 0, 0, 0, 0, 0, 0xffff, 0, 0 }, 96, 35, 4),
    row(.{ 0x2002, 0, 0, 0, 0, 0, 0, 0 }, 16, 30, 2),
    row(.{ 0x2001, 0, 0, 0, 0, 0, 0, 0 }, 32, 5, 5),
    row(.{ 0xfc00, 0, 0, 0, 0, 0, 0, 0 }, 7, 3, 13),
    row(.{ 0, 0, 0, 0, 0, 0, 0, 0 }, 96, 1, 3),
    row(.{ 0xfec0, 0, 0, 0, 0, 0, 0, 0 }, 10, 1, 11),
    row(.{ 0x3ffe, 0, 0, 0, 0, 0, 0, 0 }, 16, 1, 12),
};

/// The policy for `a`. A table without ::/0 gives precedence 0 and label 255 to what it leaves
/// out.
pub fn lookup(table: []const Policy, a: Address) Policy {
    var best: ?Policy = null;
    for (table) |p| {
        if (p.prefix.contains(a) and (best == null or p.prefix.len > best.?.prefix.len)) best = p;
    }
    return best orelse .{ .prefix = .{ .addr = .unspecified, .len = 0 }, .precedence = 0, .label = 255 };
}

pub const Source = struct {
    addr: Address,
    /// The part that is not the interface identifier; rule 8 compares no further.
    prefix_len: u8 = 64,
    deprecated: bool = false,
    temporary: bool = false,
    home: bool = false,
    care_of: bool = false,
    /// Assigned to the interface the packet leaves by (rule 5).
    outgoing: bool = true,
    /// Its prefix was advertised by the next hop (rule 5.5).
    from_next_hop: bool = false,
};

pub const Options = struct {
    policy: []const Policy = &default_policy,
    /// Reverse rule 7.
    prefer_public: bool = false,
};

/// The best source for `dst` among `candidates`, as an index. Multicast and unspecified
/// candidates are never chosen (section 4). Ties go to the earlier candidate.
pub fn source(dst: Address, candidates: []const Source, options: Options) ?usize {
    var best: ?usize = null;
    for (candidates, 0..) |c, i| {
        if (c.addr.isMulticast() or c.addr.isUnspecified()) continue;
        if (best == null or betterSource(dst, c, candidates[best.?], options) == .a) best = i;
    }
    return best;
}

const Choice = enum { a, b, tie };

fn pick(a: bool, b: bool) Choice {
    return if (a == b) .tie else if (a) .a else .b;
}

fn homePreference(a: Source, b: Source) Choice {
    const both = pick(a.home and a.care_of, b.home and b.care_of);
    if (both != .tie) return both;
    if (a.home and !a.care_of and b.care_of and !b.home) return .a;
    if (b.home and !b.care_of and a.care_of and !a.home) return .b;
    return .tie;
}

/// Section 5, rule by rule.
fn betterSource(dst: Address, a: Source, b: Source, options: Options) Choice {
    const scope_a = @intFromEnum(a.addr.scope());
    const scope_b = @intFromEnum(b.addr.scope());
    const scope_d = @intFromEnum(dst.scope());
    const label_d = lookup(options.policy, dst).label;
    const rules = [_]Choice{
        // 1: the destination itself.
        pick(a.addr.eql(dst), b.addr.eql(dst)),
        // 2: the smallest scope that is large enough, else the largest.
        if (scope_a == scope_b)
            .tie
        else if (scope_a < scope_b)
            (if (scope_a < scope_d) .b else .a)
        else
            (if (scope_b < scope_d) .a else .b),
        // 3: not deprecated.
        pick(!a.deprecated, !b.deprecated),
        // 4: home addresses.
        homePreference(a, b),
        // 5 and 5.5: the interface, then the router, the packet leaves by.
        pick(a.outgoing, b.outgoing),
        pick(a.from_next_hop, b.from_next_hop),
        // 6: the destination's label.
        pick(lookup(options.policy, a.addr).label == label_d, lookup(options.policy, b.addr).label == label_d),
        // 7: temporary addresses.
        if (options.prefer_public) pick(!a.temporary, !b.temporary) else pick(a.temporary, b.temporary),
    };
    for (rules) |r| if (r != .tie) return r;
    // 8: the longest matching prefix.
    const len_a = commonPrefix(a, dst);
    const len_b = commonPrefix(b, dst);
    return if (len_a == len_b) .tie else if (len_a > len_b) .a else .b;
}

fn commonPrefix(s: Source, dst: Address) u8 {
    return @min(s.addr.commonPrefixLen(dst), s.prefix_len);
}

pub const Destination = struct {
    addr: Address,
    /// The source `source` chose for it; null when there is none, or it cannot be reached.
    source: ?Source,
    /// Reached through a tunnel (rule 7).
    encapsulated: bool = false,
};

/// Sort destinations, best first (section 6). Stable, as rule 10 asks.
pub fn sortDestinations(list: []Destination, policy: []const Policy) void {
    std.sort.insertion(Destination, list, policy, struct {
        fn lessThan(table: []const Policy, a: Destination, b: Destination) bool {
            return betterDestination(a, b, table) == .a;
        }
    }.lessThan);
}

fn betterDestination(a: Destination, b: Destination, table: []const Policy) Choice {
    // 1: usable ones.
    const src_a = a.source orelse return if (b.source == null) .tie else .b;
    const src_b = b.source orelse return .a;
    const scope_a = @intFromEnum(a.addr.scope());
    const scope_b = @intFromEnum(b.addr.scope());
    const policy_a = lookup(table, a.addr);
    const policy_b = lookup(table, b.addr);
    const rules = [_]Choice{
        // 2: scope matching the source's.
        pick(a.addr.scope() == src_a.addr.scope(), b.addr.scope() == src_b.addr.scope()),
        // 3: a source that is not deprecated.
        pick(!src_a.deprecated, !src_b.deprecated),
        // 4: a home address as source.
        homePreference(src_a, src_b),
        // 5: label matching the source's.
        pick(lookup(table, src_a.addr).label == policy_a.label, lookup(table, src_b.addr).label == policy_b.label),
        // 6: precedence.
        pick(policy_a.precedence > policy_b.precedence, policy_b.precedence > policy_a.precedence),
        // 7: native transport.
        pick(!a.encapsulated, !b.encapsulated),
        // 8: smaller scope.
        pick(scope_a < scope_b, scope_b < scope_a),
    };
    for (rules) |r| if (r != .tie) return r;
    // 9: the longest matching prefix, within one address family.
    if (a.addr.isV4Mapped() != b.addr.isV4Mapped()) return .tie;
    const len_a = commonPrefix(src_a, a.addr);
    const len_b = commonPrefix(src_b, b.addr);
    return if (len_a == len_b) .tie else if (len_a > len_b) .a else .b;
}
