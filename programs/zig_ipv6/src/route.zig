//! Where packets go: the Default Router List, the Prefix List and the Destination Cache with its
//! path MTUs (RFC 4861 sections 5 and 6.3, RFC 8201), in fixed tables.

const std = @import("std");
const address = @import("address.zig");
const packet = @import("packet.zig");
const Address = address.Address;
const Prefix = address.Prefix;

pub const forever = std.math.maxInt(u64);

/// When a lifetime in seconds ends; all ones is for ever (RFC 4861 section 4.6.2).
pub fn until(now: u64, seconds: u32) u64 {
    return if (seconds == std.math.maxInt(u32)) forever else now +| @as(u64, seconds) * 1000;
}

pub fn Routers(comptime capacity: usize) type {
    comptime std.debug.assert(capacity >= 2); // section 6.3.4: a host keeps at least two
    return struct {
        const Self = @This();
        const Entry = struct { addr: Address, expires: u64 };

        entries: [capacity]?Entry = @splat(null),
        /// Where the round-robin of `select` goes on.
        turn: usize = 0,

        /// A Router Advertisement from `addr`. True when the list changed. With the list full a
        /// new router is ignored, so a flood of advertisements cannot push out the ones in use.
        pub fn update(r: *Self, now: u64, addr: Address, expires: u64) bool {
            var free: ?*?Entry = null;
            for (&r.entries) |*slot| {
                const e = if (slot.*) |*e| e else {
                    if (free == null) free = slot;
                    continue;
                };
                if (!e.addr.eql(addr)) continue;
                e.expires = expires;
                if (expires > now) return false;
                slot.* = null;
                return true;
            }
            if (expires <= now) return false;
            const slot = free orelse return false;
            slot.* = .{ .addr = addr, .expires = expires };
            return true;
        }

        /// Remove one router whose lifetime is over.
        pub fn expire(r: *Self, now: u64) ?Address {
            for (&r.entries) |*slot| {
                const e = slot.* orelse continue;
                if (now < e.expires) continue;
                slot.* = null;
                return e.addr;
            }
            return null;
        }

        /// The router for a new destination (section 6.3.6): one that is probably reachable, else
        /// each in turn, so that all of them get probed. `neighbors` is a `neighbor.Cache`. Asking
        /// changes nothing; `advance` is for when the answer has been used.
        pub fn select(r: *const Self, neighbors: anytype) ?Address {
            for (r.entries) |slot| {
                const e = slot orelse continue;
                if (neighbors.probablyReachable(e.addr)) return e.addr;
            }
            for (0..capacity) |i| {
                if (r.entries[(r.turn + i) % capacity]) |e| return e.addr;
            }
            return null;
        }

        /// `used` was selected: the next turn is the router after it.
        pub fn advance(r: *Self, used: Address) void {
            for (r.entries, 0..) |slot, i| if (slot) |e| {
                if (e.addr.eql(used)) r.turn = (i + 1) % capacity;
            };
        }

        pub fn nextDeadline(r: *const Self) ?u64 {
            var min: ?u64 = null;
            for (r.entries) |slot| if (slot) |e| {
                if (e.expires != forever) min = @min(min orelse e.expires, e.expires);
            };
            return min;
        }
    };
}

/// Prefixes known to be on this link. Link-local always is, and has no entry.
pub fn Prefixes(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const Entry = struct { prefix: Prefix, expires: u64 };

        entries: [capacity]?Entry = @splat(null),

        /// True when what is on-link changed. A full list ignores new prefixes.
        pub fn update(p: *Self, now: u64, prefix: Prefix, expires: u64) bool {
            var free: ?*?Entry = null;
            for (&p.entries) |*slot| {
                const e = if (slot.*) |*e| e else {
                    if (free == null) free = slot;
                    continue;
                };
                if (!e.prefix.eql(prefix)) continue;
                e.expires = expires;
                if (expires > now) return false;
                slot.* = null;
                return true;
            }
            if (expires <= now) return false;
            const slot = free orelse return false;
            slot.* = .{ .prefix = prefix, .expires = expires };
            return true;
        }

        pub fn expire(p: *Self, now: u64) bool {
            var any = false;
            for (&p.entries) |*slot| {
                const e = slot.* orelse continue;
                if (now < e.expires) continue;
                slot.* = null;
                any = true;
            }
            return any;
        }

        pub fn onLink(p: *const Self, addr: Address) bool {
            if (addr.isLinkLocal()) return true;
            for (p.entries) |slot| if (slot) |e| {
                if (e.prefix.contains(addr)) return true;
            };
            return false;
        }

        pub fn nextDeadline(p: *const Self) ?u64 {
            var min: ?u64 = null;
            for (p.entries) |slot| if (slot) |e| {
                if (e.expires != forever) min = @min(min orelse e.expires, e.expires);
            };
            return min;
        }
    };
}

/// What is remembered per destination: the next hop chosen for it, and its path MTU. An entry
/// exists only for destinations this node has sent to, which is also the check RFC 8201 section
/// 4 wants on a Packet Too Big.
pub fn Destinations(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        pub const Entry = struct {
            addr: Address,
            /// Null: choose again.
            next_hop: ?Address,
            /// Set by a Redirect, so a change of routers or prefixes leaves it alone.
            redirected: bool,
            pmtu: ?u16,
            pmtu_expires: u64,
            used: u64,
            /// Something other than answers to unproven senders goes there.
            proven: bool,
        };

        entries: [capacity]?Entry = @splat(null),
        /// How long a lowered path MTU is believed before a larger one is tried again
        /// (RFC 8201 section 4: 10 minutes, never under 5).
        pmtu_timeout_ms: u64 = 600_000,

        pub fn find(d: *Self, addr: Address) ?*Entry {
            for (&d.entries) |*slot| {
                if (slot.*) |*e| if (e.addr.eql(addr)) return e;
            }
            return null;
        }

        /// The entry for a destination about to be sent to; the least recently used gives way,
        /// unproven ones first. Null when `proven` is false and the table is full of proven ones:
        /// anyone can have answers sent to any number of forged addresses, and must not make this
        /// node forget the path MTUs and redirects of the destinations it uses.
        pub fn touch(d: *Self, now: u64, addr: Address, proven: bool) ?*Entry {
            if (d.find(addr)) |e| {
                e.used = now;
                e.proven = e.proven or proven;
                return e;
            }
            var pick: ?*?Entry = null;
            for (&d.entries) |*slot| {
                const e = slot.* orelse {
                    pick = slot;
                    break;
                };
                if (e.proven and !proven) continue;
                const best = if (pick) |p| p.*.? else {
                    pick = slot;
                    continue;
                };
                if (if (e.proven == best.proven) e.used < best.used else best.proven) pick = slot;
            }
            const slot = pick orelse return null;
            slot.* = .{
                .addr = addr,
                .next_hop = null,
                .redirected = false,
                .pmtu = null,
                .pmtu_expires = 0,
                .used = now,
                .proven = proven,
            };
            return &slot.*.?;
        }

        /// `next_hop` is gone, or no longer routes: whoever used it chooses again.
        pub fn forgetNextHop(d: *Self, next_hop: Address) void {
            for (&d.entries) |*slot| if (slot.*) |*e| {
                if (e.next_hop) |hop| if (hop.eql(next_hop)) {
                    e.next_hop = null;
                    e.redirected = false;
                };
            };
        }

        /// Routers or prefixes changed: every choice made from them is made again.
        pub fn forgetChoices(d: *Self) void {
            for (&d.entries) |*slot| if (slot.*) |*e| {
                if (!e.redirected) e.next_hop = null;
            };
        }

        /// A Packet Too Big about a packet to `addr`. True when the path MTU went down. A value
        /// under the IPv6 minimum is discarded, and the estimate never goes up (RFC 8201
        /// section 4).
        pub fn tooBig(d: *Self, now: u64, addr: Address, mtu: u32, link_mtu: u16) bool {
            if (mtu < packet.min_mtu) return false;
            const e = d.find(addr) orelse return false;
            if (mtu >= d.pathMtu(now, addr, link_mtu)) return false;
            e.pmtu = std.math.cast(u16, mtu) orelse return false;
            e.pmtu_expires = now +| d.pmtu_timeout_ms;
            return true;
        }

        pub fn pathMtu(d: *Self, now: u64, addr: Address, link_mtu: u16) u16 {
            const e = d.find(addr) orelse return link_mtu;
            const pmtu = e.pmtu orelse return link_mtu;
            if (now >= e.pmtu_expires) return link_mtu;
            return @min(pmtu, link_mtu);
        }
    };
}
