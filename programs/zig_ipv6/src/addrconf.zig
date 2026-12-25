//! The addresses of an interface: stateless autoconfiguration and duplicate address detection
//! (RFC 4862, with the nonces of RFC 7527), stable identifiers (RFC 7217) and temporary
//! addresses (RFC 8981), in a fixed table.

const std = @import("std");
const address = @import("address.zig");
const nd = @import("nd.zig");
const route = @import("route.zig");
const Address = address.Address;
const Prefix = address.Prefix;
const Mac = address.Mac;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

const two_hours_ms = 2 * 60 * 60 * 1000;
/// IDGEN_RETRIES of RFC 7217 and TEMP_IDGEN_RETRIES of RFC 8981.
const max_regenerations = 3;
/// MAX_RTR_SOLICITATION_DELAY (RFC 4861 section 10).
const max_start_delay_ms = 1000;

/// How interface identifiers are made.
pub const Identifier = union(enum) {
    /// From the link-layer address (RFC 4291 appendix A). Shows the hardware address to everyone.
    eui64,
    /// Random-looking, the same each time on the same network (RFC 7217).
    stable: struct {
        /// Kept across restarts, and used for nothing else.
        secret: [32]u8,
        /// Names the network when something does, such as an SSID.
        network_id: []const u8 = "",
    },
};

pub const Settings = struct {
    mac: Mac,
    identifier: Identifier = .eui64,
    /// DupAddrDetectTransmits; 0 turns detection off.
    dad_transmits: u8 = 1,
    /// Temporary addresses beside each autoconfigured one.
    temporary: bool = false,
    temp_valid_s: u32 = 2 * 86400,
    temp_preferred_s: u32 = 86400,
};

pub const Origin = enum { link_local, autoconf, temporary, manual };

pub const State = enum {
    /// Being checked for duplicates: not usable (RFC 4862 section 5.4).
    tentative,
    assigned,
    /// Someone else has it. Kept so that the next Router Advertisement does not try it again.
    duplicate,
};

pub const Entry = struct {
    addr: Address,
    prefix_len: u8,
    origin: Origin,
    state: State = .tentative,
    preferred_until: u64 = route.forever,
    valid_until: u64 = route.forever,
    /// The router whose advertisement it comes from (RFC 6724 rule 5.5).
    router: ?Address = null,
    /// When the next detection step is due, while tentative.
    timer: u64 = 0,
    probes_sent: u8 = 0,
    /// In the solicited-node group.
    joined: bool = false,
    nonce: nd.Nonce = @splat(0),
    /// Identifiers tried before this one that were taken.
    attempts: u8 = 0,
    // Temporary addresses only (RFC 8981 section 3.4).
    created: u64 = 0,
    desync_ms: u64 = 0,
    /// Its successor has been made, or must not be.
    replaced: bool = false,

    pub fn deprecated(e: Entry, now: u64) bool {
        return now >= e.preferred_until;
    }
};

pub const Action = union(enum) {
    /// Join the solicited-node group of this address.
    join: Address,
    leave: Address,
    /// Send a DAD probe.
    probe: struct { target: Address, nonce: nd.Nonce },
    /// Detection found nobody: the address can be used.
    assigned: Origin,
};

/// What a Neighbor Solicitation for a target asks of this node.
pub const Solicited = enum { not_ours, ignore, answer };

pub fn Addresses(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        settings: Settings,
        entries: [capacity]?Entry = @splat(null),
        /// Groups to leave, for entries that are gone already.
        leaving: [capacity]?Address = @splat(null),
        /// The link-local address made from the hardware address is taken, so another machine
        /// has this hardware address: IPv6 stays off (RFC 4862 section 5.4.5).
        disabled: bool = false,
        /// Duplicates found by detection, and claims by others on addresses already assigned.
        duplicates: u64 = 0,
        conflicts: u64 = 0,

        pub fn find(a: *Self, addr: Address) ?*Entry {
            for (&a.entries) |*slot| {
                if (slot.*) |*e| if (e.addr.eql(addr)) return e;
            }
            return null;
        }

        /// An address packets may be sent from and received at.
        pub fn isAssigned(a: *Self, now: u64, addr: Address) bool {
            const e = a.find(addr) orelse return false;
            return e.state == .assigned and now < e.valid_until;
        }

        /// Whether `group` is the solicited-node group of an address here. True before the group
        /// is joined: detection listens from the start (RFC 4862 section 5.4.2).
        pub fn listensTo(a: *const Self, group: Address) bool {
            for (a.entries) |slot| if (slot) |e| {
                if (e.state != .duplicate and e.addr.solicitedNode().eql(group)) return true;
            };
            return false;
        }

        pub fn linkLocal(a: *Self) ?Address {
            for (a.entries) |slot| if (slot) |e| {
                if (e.state == .assigned and e.addr.isLinkLocal()) return e.addr;
            };
            return null;
        }

        /// Put an address in the table and start checking it. False when it is there already or
        /// the table is full.
        pub fn add(a: *Self, now: u64, rng: std.Random, new: Entry) bool {
            if (new.addr.isMulticast() or new.addr.isUnspecified() or new.addr.isLoopback()) return false;
            if (a.find(new.addr) != null) return false;
            const slot = for (&a.entries) |*slot| {
                if (slot.* == null) break slot;
            } else return false;
            slot.* = new;
            // The delay keeps hosts that start together, or that all heard the same Router
            // Advertisement, from probing in one burst (RFC 4862 section 5.4.2).
            slot.*.?.timer = now +| (if (a.settings.dad_transmits == 0) 0 else rng.uintAtMost(u64, max_start_delay_ms));
            rng.bytes(&slot.*.?.nonce);
            return true;
        }

        pub fn start(a: *Self, now: u64, rng: std.Random) void {
            a.addStable(now, rng, .{ .addr = Prefix.link_local.addr, .len = 64 }, .{
                .addr = undefined,
                .prefix_len = 64,
                .origin = .link_local,
            });
        }

        /// Add `like` with its address made of `prefix` and the interface's own identifier.
        fn addStable(a: *Self, now: u64, rng: std.Random, prefix: Prefix, like: Entry) void {
            var e = like;
            while (e.attempts <= max_regenerations) : (e.attempts += 1) {
                const iid = switch (a.settings.identifier) {
                    .eui64 => address.eui64(a.settings.mac),
                    .stable => |s| stableId(s.secret, prefix.addr, a.settings.mac, s.network_id, e.attempts),
                };
                e.addr = prefix.addr.withInterfaceId(iid);
                if (address.isReservedInterfaceId(iid)) {
                    if (a.settings.identifier == .eui64) return;
                    continue;
                }
                _ = a.add(now, rng, e);
                return;
            }
        }

        /// Make a temporary address beside `public` (RFC 8981 section 3.4, steps 4 to 6).
        fn addTemporary(a: *Self, now: u64, rng: std.Random, public: Entry, attempts: u8, retrans_ms: u32) void {
            const preferred_ms = @as(u64, a.settings.temp_preferred_s) * 1000;
            const advance = a.regenAdvance(retrans_ms);
            // MAX_DESYNC_FACTOR, kept under TEMP_PREFERRED_LIFETIME - REGEN_ADVANCE.
            const max_desync = @min(preferred_ms * 4 / 10, (preferred_ms -| advance) -| 1);
            const desync = rng.uintAtMost(u64, max_desync);
            const preferred_until = @min(public.preferred_until, now +| (preferred_ms - desync));
            if (preferred_until <= now +| advance) return;
            for (0..8) |_| { // a random identifier is all but never reserved or in use
                var iid: [8]u8 = undefined;
                rng.bytes(&iid);
                const addr = public.addr.withInterfaceId(iid);
                if (address.isReservedInterfaceId(iid) or a.find(addr) != null) continue;
                _ = a.add(now, rng, .{
                    .addr = addr,
                    .prefix_len = 64,
                    .origin = .temporary,
                    .preferred_until = preferred_until,
                    .valid_until = @min(public.valid_until, now +| @as(u64, a.settings.temp_valid_s) * 1000),
                    .router = public.router,
                    .attempts = attempts,
                    .created = now,
                    .desync_ms = desync,
                });
                return;
            }
        }

        /// REGEN_ADVANCE (RFC 8981 section 3.8).
        fn regenAdvance(a: *const Self, retrans_ms: u32) u64 {
            return 2000 + @as(u64, max_regenerations) * a.settings.dad_transmits * retrans_ms;
        }

        /// The autoconfigured address on the /64 `addr` is in.
        fn publicOn(a: *Self, addr: Address) ?*Entry {
            for (&a.entries) |*slot| if (slot.*) |*e| {
                if (e.origin == .autoconf and e.addr.commonPrefixLen(addr) >= 64) return e;
            };
            return null;
        }

        /// A Prefix Information option with the autonomous flag (RFC 4862 section 5.5.3, then
        /// RFC 8981 section 3.4).
        pub fn advertisedPrefix(a: *Self, now: u64, rng: std.Random, info: nd.PrefixInfo, router: Address, retrans_ms: u32) void {
            if (!info.autonomous or info.prefix.addr.isLinkLocal() or info.prefix.addr.isMulticast()) return;
            if (info.preferred_s > info.valid_s) return;
            if (info.prefix.len != 64) return; // the identifier is 64 bits, and the sum must be 128
            const valid_until = route.until(now, info.valid_s);
            const preferred_until = route.until(now, info.preferred_s);

            const known = a.publicOn(info.prefix.addr) orelse {
                if (info.valid_s == 0) return;
                a.addStable(now, rng, info.prefix, .{
                    .addr = undefined,
                    .prefix_len = 64,
                    .origin = .autoconf,
                    .preferred_until = preferred_until,
                    .valid_until = valid_until,
                    .router = router,
                });
                const made = a.publicOn(info.prefix.addr) orelse return;
                if (a.settings.temporary) a.addTemporary(now, rng, made.*, 0, retrans_ms);
                return;
            };
            known.preferred_until = preferred_until;
            known.router = router;
            // (e): an unauthenticated advertisement cannot cut the rest of a lifetime below two
            // hours.
            const remaining = known.valid_until -| now;
            if (valid_until - now > two_hours_ms or valid_until > known.valid_until) {
                known.valid_until = valid_until;
            } else if (remaining > two_hours_ms) {
                known.valid_until = now + two_hours_ms;
            }

            var newest: ?*Entry = null;
            for (&a.entries) |*slot| if (slot.*) |*e| {
                if (e.origin != .temporary or e.addr.commonPrefixLen(info.prefix.addr) < 64) continue;
                if (newest == null or e.created > newest.?.created) newest = e;
                const max_preferred = e.created +| (@as(u64, a.settings.temp_preferred_s) * 1000 -| e.desync_ms);
                const max_valid = e.created +| @as(u64, a.settings.temp_valid_s) * 1000;
                e.preferred_until = @min(preferred_until, max_preferred);
                e.valid_until = @min(known.valid_until, max_valid);
            };
            if (!a.settings.temporary or known.state == .duplicate) return;
            if (newest) |e| {
                if (e.state == .duplicate) return; // identifiers kept colliding: given up on
                // An earlier zero lifetime may have left it deprecated without a successor.
                if (e.preferred_until > now +| a.regenAdvance(retrans_ms)) e.replaced = false;
                if (!e.replaced) return;
            }
            a.addTemporary(now, rng, known.*, 0, retrans_ms);
        }

        /// A valid Neighbor Solicitation for `target` came in (RFC 4862 section 5.4.3).
        pub fn solicited(a: *Self, now: u64, rng: std.Random, target: Address, from: Address, nonce: ?[]const u8, retrans_ms: u32) Solicited {
            const e = a.find(target) orelse return .not_ours;
            switch (e.state) {
                .duplicate => return .not_ours,
                .assigned => return if (now < e.valid_until) .answer else .not_ours,
                .tentative => {
                    // From a real address: it is only resolving the target. From the unspecified
                    // address it wants the target for itself, unless it is our own probe coming
                    // back, which the nonce tells (RFC 7527 section 4.2).
                    if (!from.isUnspecified()) return .ignore;
                    if (nonce) |n| if (e.probes_sent != 0 and std.mem.eql(u8, n, &e.nonce)) return .ignore; // zig-lens-ignore: EQL-FOR-SECRETS the DAD nonce is multicast in clear
                    a.taken(now, rng, e, retrans_ms);
                    return .ignore;
                },
            }
        }

        /// A valid Neighbor Advertisement for `target` came in (section 5.4.4). True when the
        /// target is one of ours, and so not a neighbor.
        pub fn advertised(a: *Self, now: u64, rng: std.Random, target: Address, retrans_ms: u32) bool {
            const e = a.find(target) orelse return false;
            switch (e.state) {
                .duplicate => return false,
                .tentative => a.taken(now, rng, e, retrans_ms),
                .assigned => a.conflicts += 1,
            }
            return true;
        }

        /// Detection found `e` in use (section 5.4.5).
        fn taken(a: *Self, now: u64, rng: std.Random, e: *Entry, retrans_ms: u32) void {
            a.duplicates += 1;
            a.dropGroup(e);
            e.state = .duplicate;
            const old = e.*;
            const again = old.attempts < max_regenerations;
            switch (old.origin) {
                .manual => {},
                .temporary => {
                    // A temporary address is worth keeping as a mark only when giving up.
                    if (!again) return;
                    a.remove(e);
                    const public = a.publicOn(old.addr) orelse return;
                    a.addTemporary(now, rng, public.*, old.attempts + 1, retrans_ms);
                },
                .link_local, .autoconf => {
                    if (a.settings.identifier == .eui64) {
                        if (old.origin == .link_local) a.disabled = true;
                        return;
                    }
                    if (!again) return;
                    a.remove(e);
                    var next = old;
                    next.state = .tentative;
                    next.probes_sent = 0;
                    next.attempts += 1;
                    a.addStable(now, rng, .of(old.addr, 64), next);
                },
            }
        }

        fn dropGroup(a: *Self, e: *Entry) void {
            if (!e.joined) return;
            e.joined = false;
            for (&a.leaving) |*slot| if (slot.* == null) {
                slot.* = e.addr;
                return;
            };
        }

        fn remove(a: *Self, e: *Entry) void {
            a.dropGroup(e);
            for (&a.entries) |*slot| if (slot.*) |*x| {
                if (x == e) slot.* = null;
            };
        }

        /// Take an address off the interface.
        pub fn removeAddress(a: *Self, addr: Address) bool {
            const e = a.find(addr) orelse return false;
            a.remove(e);
            return true;
        }

        /// Do what is due. Call until it returns null.
        pub fn poll(a: *Self, now: u64, rng: std.Random, retrans_ms: u32) ?Action {
            const advance = a.regenAdvance(retrans_ms);
            // First, and apart: a successor may land in any slot, and may itself be due now.
            for (&a.entries) |*slot| {
                const e = if (slot.*) |*e| e else continue;
                if (now >= e.valid_until) { // section 5.5.4
                    a.remove(e);
                    continue;
                }
                if (e.origin != .temporary or e.replaced or e.preferred_until == route.forever or
                    now +| advance < e.preferred_until) continue;
                e.replaced = true;
                if (!a.settings.temporary or e.state == .duplicate) continue;
                if (a.publicOn(e.addr)) |public| a.addTemporary(now, rng, public.*, 0, retrans_ms);
            }
            for (&a.entries) |*slot| {
                const e = if (slot.*) |*e| e else continue;
                if (e.state != .tentative or now < e.timer) continue;
                if (!e.joined) {
                    e.joined = true;
                    return .{ .join = e.addr };
                }
                if (e.probes_sent < a.settings.dad_transmits) {
                    e.probes_sent += 1;
                    e.timer = now +| retrans_ms;
                    return .{ .probe = .{ .target = e.addr, .nonce = e.nonce } };
                }
                e.state = .assigned;
                return .{ .assigned = e.origin };
            }
            for (&a.leaving) |*slot| if (slot.*) |addr| {
                slot.* = null;
                return .{ .leave = addr };
            };
            return null;
        }

        pub fn nextDeadline(a: *const Self, retrans_ms: u32) ?u64 {
            var min: u64 = route.forever;
            for (a.leaving) |slot| if (slot != null) return 0;
            for (a.entries) |slot| if (slot) |e| {
                min = @min(min, e.valid_until);
                if (e.state == .tentative) min = @min(min, e.timer);
                if (e.origin == .temporary and !e.replaced and e.preferred_until != route.forever)
                    min = @min(min, e.preferred_until -| a.regenAdvance(retrans_ms));
            };
            return if (min == route.forever) null else min;
        }
    };
}

/// RFC 7217 section 5 with HMAC-SHA-256 as F: the low 64 bits of
/// F(Prefix, Net_Iface, Network_ID, DAD_Counter), keyed with the secret.
pub fn stableId(secret: [32]u8, prefix: Address, mac: Mac, network_id: []const u8, dad_counter: u8) [8]u8 {
    var h: HmacSha256 = .init(&secret);
    h.update(prefix.bytes[0..8]);
    h.update(&mac);
    h.update(network_id);
    h.update(&.{dad_counter});
    var out: [HmacSha256.mac_length]u8 = undefined;
    h.final(&out);
    return out[out.len - 8 ..][0..8].*;
}
