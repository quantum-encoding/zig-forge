//! The Neighbor Cache and its reachability state machine (RFC 4861 sections 7.2, 7.3 and
//! appendix C), in a fixed table.

const std = @import("std");
const address = @import("address.zig");
const nd = @import("nd.zig");
const Address = address.Address;
const Mac = address.Mac;

pub const max_multicast_solicit = 3;
pub const max_unicast_solicit = 3;
pub const delay_first_probe_ms = 5_000;

pub const State = enum { incomplete, reachable, stale, delay, probe };

pub const Entry = struct {
    addr: Address,
    state: State,
    /// Unknown while `incomplete`.
    mac: Mac,
    is_router: bool,
    /// When `reachable` lapses, `delay` ends, or the next solicitation is due.
    deadline: u64,
    /// Solicitations sent in this `incomplete` or `probe`.
    sent: u8,
    used: u64,
};

pub const Action = union(enum) {
    /// Send a Neighbor Solicitation: to `mac`, or to the solicited-node group when null.
    solicit: struct { target: Address, mac: ?Mac },
    /// The neighbor did not answer, and its entry is gone.
    failed: Address,
};

pub fn Cache(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        entries: [capacity]?Entry = @splat(null),
        /// How long a confirmation lasts; RFC 4861 wants it random around BaseReachableTime.
        reachable_ms: u32 = 30_000,
        retrans_ms: u32 = 1_000,

        pub fn has(c: *const Self, addr: Address) bool {
            for (&c.entries) |*slot| {
                if (slot.*) |*e| if (e.addr.eql(addr)) return true;
            }
            return false;
        }

        pub fn find(c: *Self, addr: Address) ?*Entry {
            for (&c.entries) |*slot| {
                if (slot.*) |*e| if (e.addr.eql(addr)) return e;
            }
            return null;
        }

        /// A packet is about to go to `addr`. Its link-layer address, or null while that is
        /// being found out: keep the packet until `Learned.resolved` or `Action.failed`.
        pub fn use(c: *Self, now: u64, addr: Address) ?Mac {
            const e = c.find(addr) orelse {
                _ = c.create(now, addr, .incomplete, undefined);
                return null;
            };
            e.used = now;
            if (e.state == .reachable and now >= e.deadline) e.state = .stale;
            switch (e.state) {
                .incomplete => return null,
                .stale => {
                    e.state = .delay;
                    e.deadline = now +| delay_first_probe_ms;
                },
                .reachable, .delay, .probe => {},
            }
            return e.mac;
        }

        fn create(c: *Self, now: u64, addr: Address, state: State, mac: Mac) *Entry {
            const slot = c.room(now);
            slot.* = .{
                .addr = addr,
                .state = state,
                .mac = mac,
                .is_router = false,
                .deadline = now,
                .sent = 0,
                .used = now,
            };
            return &slot.*.?;
        }

        /// A free slot, or the entry that is missed least: anyone can make entries (RFC 6583),
        /// so hosts go before routers, among them those with no known address first, then
        /// unconfirmed ones, and then by last use.
        fn room(c: *Self, now: u64) *?Entry {
            var pick = &c.entries[0];
            var pick_cost: u64 = std.math.maxInt(u64);
            for (&c.entries) |*slot| {
                const e = slot.* orelse return slot;
                const confirmed = e.state == .reachable and now < e.deadline;
                const known: u64 = if (confirmed) 2 else @intFromBool(e.state != .incomplete);
                const rank = @as(u64, @intFromBool(e.is_router)) * 4 + known;
                const cost = rank << 61 | @min(e.used, (1 << 61) - 1);
                if (cost < pick_cost) {
                    pick = slot;
                    pick_cost = cost;
                }
            }
            return pick;
        }

        /// A Neighbor Solicitation, Router Advertisement or Redirect gave `addr` this
        /// link-layer address. True when that ends address resolution: packets kept for it can go.
        pub fn learn(c: *Self, now: u64, addr: Address, mac: Mac) bool {
            const e = c.find(addr) orelse {
                _ = c.create(now, addr, .stale, mac);
                return false;
            };
            const resolved = e.state == .incomplete;
            if (resolved or !std.mem.eql(u8, &e.mac, &mac)) {
                e.mac = mac;
                e.state = .stale;
            }
            return resolved;
        }

        pub const Learned = struct {
            /// Address resolution ended: packets kept for it can go.
            resolved: bool = false,
            /// It was a router and is no longer one.
            router_lost: bool = false,
        };

        /// A valid Neighbor Advertisement (section 7.2.5).
        pub fn advertised(c: *Self, now: u64, na: nd.Advertisement) Learned {
            const e = c.find(na.target) orelse return .{};
            if (e.state == .incomplete) {
                const was_router = e.is_router;
                e.is_router = na.router;
                const mac = na.target_lladdr orelse return .{ .router_lost = was_router and !na.router };
                e.mac = mac;
                if (na.solicited) c.setReachable(now, e) else e.state = .stale;
                return .{ .resolved = true, .router_lost = was_router and !na.router };
            }
            const differs = if (na.target_lladdr) |mac| !std.mem.eql(u8, &mac, &e.mac) else false;
            if (differs and !na.override) {
                // Someone else claims the address: check the one we have before believing it.
                if (e.state == .reachable) e.state = .stale;
                return .{};
            }
            if (differs) e.mac = na.target_lladdr.?;
            if (na.solicited) {
                c.setReachable(now, e);
            } else if (differs) {
                e.state = .stale;
            }
            const lost = e.is_router and !na.router;
            e.is_router = na.router;
            return .{ .router_lost = lost };
        }

        fn setReachable(c: *Self, now: u64, e: *Entry) void {
            e.state = .reachable;
            e.deadline = now +| c.reachable_ms;
        }

        /// An upper layer saw forward progress (section 7.3.1).
        pub fn confirm(c: *Self, now: u64, addr: Address) void {
            const e = c.find(addr) orelse return;
            if (e.state != .incomplete) c.setReachable(now, e);
        }

        /// Whether a packet sent to `addr` would probably arrive (section 6.3.6).
        pub fn probablyReachable(c: *Self, addr: Address) bool {
            const e = c.find(addr) orelse return false;
            return e.state != .incomplete;
        }

        /// Do what is due. Call until it returns null.
        pub fn poll(c: *Self, now: u64) ?Action {
            for (&c.entries) |*slot| {
                const e = if (slot.*) |*e| e else continue;
                if (now < e.deadline) continue;
                switch (e.state) {
                    .reachable, .stale => continue, // `use` finds out
                    .delay => {
                        e.state = .probe;
                        e.sent = 0;
                    },
                    .incomplete, .probe => {},
                }
                const max: u8 = if (e.state == .incomplete) max_multicast_solicit else max_unicast_solicit;
                if (e.sent == max) {
                    const addr = e.addr;
                    slot.* = null;
                    return .{ .failed = addr };
                }
                e.sent += 1;
                e.deadline = now +| c.retrans_ms;
                return .{ .solicit = .{
                    .target = e.addr,
                    .mac = if (e.state == .incomplete) null else e.mac,
                } };
            }
            return null;
        }

        pub fn nextDeadline(c: *const Self) ?u64 {
            var min: ?u64 = null;
            for (&c.entries) |*slot| {
                const e = if (slot.*) |*e| e else continue;
                switch (e.state) {
                    .incomplete, .delay, .probe => min = @min(min orelse e.deadline, e.deadline),
                    .reachable, .stale => {},
                }
            }
            return min;
        }
    };
}
