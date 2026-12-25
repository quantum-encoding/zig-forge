//! Token buckets in integer nanoseconds. A bucket holds time rather than tokens: a packet
//! costs `period / count`, and the bucket refills one nanosecond per nanosecond.

const std = @import("std");
const t = @import("types.zig");

pub const max_count = 1_000_000;
/// With the longest period (a day) and this burst a full bucket still fits in 64 bits.
pub const max_burst = 100_000;
pub const max_period: u64 = 24 * 60 * 60 * std.time.ns_per_s;

pub const Limit = struct {
    count: u32,
    period: u64,
    burst: u32,
    per_source: bool,

    pub fn valid(l: Limit) bool {
        return l.count > 0 and l.count <= max_count and l.burst > 0 and l.burst <= max_burst and
            l.period >= std.time.ns_per_s and l.period <= max_period;
    }

    fn cost(l: Limit) u64 {
        return l.period / l.count;
    }

    fn capacity(l: Limit) u64 {
        return l.cost() * l.burst;
    }
};

pub const Bucket = struct {
    level: u64 = 0,
    updated: u64 = 0,

    pub fn full(l: Limit, now: u64) Bucket {
        return .{ .level = l.capacity(), .updated = now };
    }

    fn refilled(b: Bucket, l: Limit, now: u64) Bucket {
        // A clock that steps back adds nothing.
        return .{ .level = @min(b.level +| (now -| b.updated), l.capacity()), .updated = @max(now, b.updated) };
    }

    /// The bucket after one packet, or null when it does not hold enough for one.
    pub fn take(b: Bucket, l: Limit, now: u64) ?Bucket {
        var r = b.refilled(l, now);
        if (r.level < l.cost()) return null;
        r.level -= l.cost();
        return r;
    }
};

/// One source's bucket for one rule.
pub const Source = struct {
    used: bool = false,
    limit: u16 = 0,
    addr: t.Addr = .{ .family = .v4, .bytes = @splat(0) },
    bucket: Bucket = .{},
};

/// The part of a source address that counts as one source: an IPv4 address, or an IPv6 /64,
/// since one host commands a whole /64.
pub fn sourceOf(a: t.Addr) t.Addr {
    return if (a.family == .v4) a else t.Prefix.init(a, 64).addr;
}

/// Per-source buckets in caller memory: a hash picks a group of `ways` neighbours. When the
/// group is full the source quiet for longest makes way.
pub const Sources = struct {
    slots: []Source,

    pub const ways = 8;

    pub fn clear(s: Sources) void {
        @memset(s.slots, .{});
    }

    /// Whether a packet from `addr` is within `l`; with `commit`, take its token.
    pub fn take(s: Sources, hash: u64, limit: u16, l: Limit, addr: t.Addr, now: u64, commit: bool) bool {
        const groups = s.slots.len / ways;
        if (groups == 0) return false; // no memory for this feature: nothing is within a limit
        const group = s.slots[@as(usize, @intCast(hash % groups)) * ways ..][0..ways];
        var victim: *Source = &group[0];
        var victim_level: u64 = 0;
        for (group) |*slot| {
            if (!slot.used) {
                if (victim_level != std.math.maxInt(u64)) victim = slot;
                victim_level = std.math.maxInt(u64);
                continue;
            }
            if (slot.limit == limit and slot.addr.eql(addr)) {
                const after = slot.bucket.take(l, now) orelse {
                    // A refused source is still a busy one: it must not age out into a new bucket.
                    if (commit) slot.bucket = slot.bucket.refilled(l, now);
                    return false;
                };
                if (commit) slot.bucket = after;
                return true;
            }
            // Different rules have different capacities, so compare time since last use.
            const idle = now -| slot.bucket.updated;
            if (idle >= victim_level and victim_level != std.math.maxInt(u64)) {
                victim = slot;
                victim_level = idle;
            }
        }
        const after = Bucket.full(l, now).take(l, now) orelse return false;
        if (commit) victim.* = .{ .used = true, .limit = limit, .addr = addr, .bucket = after };
        return true;
    }
};
