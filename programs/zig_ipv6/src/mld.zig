//! Multicast Listener Discovery for a listener (RFC 9777, which is MLDv2), falling back to MLDv1
//! (RFC 2710) while an MLDv1 querier is on the link. Any-source listening only: a group is either
//! listened to, from everyone, or not.

const std = @import("std");
const address = @import("address.zig");
const icmpv6 = @import("icmpv6.zig");
const Address = address.Address;

const robustness = 2;
const query_interval_ms = 125_000;
const unsolicited_interval_ms = 1_000;

const record = struct {
    const is_include = 1;
    const is_exclude = 2;
    const to_include = 3;
    const to_exclude = 4;
};

/// A message to send with hop limit 1 and a Router Alert option.
pub const Report = struct { dst: Address, message: []u8 };

pub fn Listener(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const max_sources = 8;

        const Group = struct {
            addr: Address,
            /// Listeners; 0 once left, while the leaving is still being reported.
            users: u16,
            /// State changes still to report, and when the next is due.
            changes: u8 = 0,
            change_at: u64 = 0,
            /// When the answer to a query about this group is due.
            answer_at: ?u64 = null,
            /// The sources a source-specific query asked about; none when it is about the group.
            sources: [max_sources]Address = undefined,
            source_count: usize = 0,
        };

        /// The longest message `poll` writes.
        pub const max_message = @max(8 + capacity * 20, 8 + 20 + max_sources * 16);

        groups: [capacity]?Group = @splat(null),
        /// When the answer to a General Query is due.
        general_at: ?u64 = null,
        /// MLDv1 compatibility lasts until then.
        v1_until: u64 = 0,

        fn find(l: *Self, addr: Address) ?*Group {
            for (&l.groups) |*slot| {
                if (slot.*) |*g| if (g.addr.eql(addr)) return g;
            }
            return null;
        }

        /// ff02::1 and groups of scope 0 or 1 are never reported (section 6).
        fn silent(addr: Address) bool {
            return addr.eql(.all_nodes) or @intFromEnum(addr.scope()) < 2;
        }

        pub fn isMember(l: *Self, addr: Address) bool {
            if (addr.eql(.all_nodes)) return true;
            const g = l.find(addr) orelse return false;
            return g.users != 0;
        }

        /// Listen to `addr`. Joins count: each needs its `leave`.
        pub fn join(l: *Self, now: u64, addr: Address) error{ NotMulticast, NoRoom }!void {
            if (!addr.isMulticast()) return error.NotMulticast;
            const g = l.find(addr) orelse blk: {
                for (&l.groups) |*slot| {
                    if (slot.* != null) continue;
                    slot.* = .{ .addr = addr, .users = 0 };
                    break :blk &slot.*.?;
                }
                return error.NoRoom;
            };
            if (g.users == std.math.maxInt(u16)) return error.NoRoom;
            g.users += 1;
            if (g.users == 1) l.changed(now, g);
        }

        pub fn leave(l: *Self, now: u64, addr: Address) void {
            const g = l.find(addr) orelse return;
            if (g.users == 0) return;
            g.users -= 1;
            if (g.users != 0) return;
            g.answer_at = null;
            l.changed(now, g);
            l.dropDone(g);
        }

        fn changed(l: *Self, now: u64, g: *Group) void {
            _ = l;
            g.changes = if (silent(g.addr)) 0 else robustness;
            g.change_at = now;
        }

        /// Forget a group that was left once nothing is to be said about it.
        fn dropDone(l: *Self, g: *Group) void {
            if (g.users != 0 or g.changes != 0) return;
            for (&l.groups) |*slot| if (slot.*) |*x| {
                if (x == g) slot.* = null;
            };
        }

        /// The interface has a link-local address now: report everything again, since reports
        /// sent from the unspecified address do not count with routers (section 5.2.14).
        pub fn announceAll(l: *Self, now: u64) void {
            for (&l.groups) |*slot| if (slot.*) |*g| {
                if (g.users != 0) l.changed(now, g);
            };
        }

        /// A Query, type octet first. The caller has checked the source, the hop limit, the
        /// Router Alert and the checksum (section 6.2).
        pub fn query(l: *Self, now: u64, rng: std.Random, m: []const u8) void {
            const v1 = m.len == 24;
            if (!v1 and m.len < 28) return; // section 8.1
            const code = std.mem.readInt(u16, m[4..6], .big);
            const group: Address = .{ .bytes = m[8..24].* };
            const max_delay: u64 = if (v1 or code < 0x8000)
                code
            else
                @as(u64, code & 0x0fff | 0x1000) << @intCast((code >> 12 & 7) + 3);
            const general = group.isUnspecified();
            if (v1 and general) {
                if (now >= l.v1_until) { // a change of mode drops what was pending (section 8.2.1)
                    l.general_at = null;
                    for (&l.groups) |*slot| if (slot.*) |*g| {
                        g.answer_at = null;
                        g.changes = 0;
                        l.dropDone(g);
                    };
                }
                l.v1_until = now +| (robustness * query_interval_ms + max_delay);
            }
            // Uniform in [0, max]; a zero maximum asks for an answer at once.
            const at = now +| rng.uintAtMost(u64, max_delay);

            if (l.v1Mode(now)) { // each group answers for itself
                for (&l.groups) |*slot| if (slot.*) |*g| {
                    if (g.users == 0 or silent(g.addr) or !(general or g.addr.eql(group))) continue;
                    const own = now +| rng.uintAtMost(u64, max_delay);
                    g.answer_at = @min(g.answer_at orelse own, own);
                };
                return;
            }
            if (l.general_at) |pending| if (pending <= at) return; // rule 1
            if (general) { // rule 2
                l.general_at = at;
                return;
            }
            const g = l.find(group) orelse return;
            if (g.users == 0 or silent(group)) return;
            const claimed: usize = if (v1) 0 else std.mem.readInt(u16, m[26..28], .big);
            const sources = m[@min(m.len, 28)..];
            if (claimed * 16 > sources.len) return;
            if (claimed == 0 or (g.answer_at != null and g.source_count == 0)) {
                g.source_count = 0; // rule 4: the whole group
            } else {
                if (g.answer_at == null) g.source_count = 0; // rule 3
                for (0..claimed) |i| {
                    const s: Address = .{ .bytes = sources[i * 16 ..][0..16].* };
                    const known = for (g.sources[0..g.source_count]) |x| {
                        if (x.eql(s)) break true;
                    } else false;
                    if (known) continue;
                    if (g.source_count == max_sources) { // too many to list: report the group
                        g.source_count = 0;
                        break;
                    }
                    g.sources[g.source_count] = s;
                    g.source_count += 1;
                }
            }
            g.answer_at = @min(g.answer_at orelse at, at);
        }

        /// Someone else's MLDv1 Report: no need to answer for that group too (RFC 2710
        /// section 4).
        pub fn overheard(l: *Self, now: u64, group: Address) void {
            if (!l.v1Mode(now)) return;
            const g = l.find(group) orelse return;
            g.answer_at = null;
        }

        fn v1Mode(l: *const Self, now: u64) bool {
            return now < l.v1_until;
        }

        /// Write the next report that is due into `out`, checksum zero. Call until null.
        pub fn poll(l: *Self, now: u64, rng: std.Random, out: *[max_message]u8) ?Report {
            if (l.v1Mode(now)) return l.pollV1(now, rng, out);
            var w: Writer = .{ .out = out };
            if (l.general_at) |at| if (now >= at) {
                l.general_at = null;
                for (&l.groups) |*slot| if (slot.*) |*g| {
                    if (g.users != 0 and !silent(g.addr)) w.add(record.is_exclude, g.addr, &.{});
                };
                if (w.count != 0) return w.finish();
            };
            for (&l.groups) |*slot| if (slot.*) |*g| {
                const at = g.answer_at orelse continue;
                if (now < at) continue;
                g.answer_at = null;
                // Listening to every source, the answer about some of them is: those.
                const sources = g.sources[0..g.source_count];
                w.add(if (sources.len == 0) record.is_exclude else record.is_include, g.addr, sources);
                return w.finish();
            };
            for (&l.groups) |*slot| if (slot.*) |*g| {
                if (!l.takeChange(now, rng, g)) continue;
                w.add(if (g.users == 0) record.to_include else record.to_exclude, g.addr, &.{});
                l.dropDone(g);
            };
            return if (w.count != 0) w.finish() else null;
        }

        fn takeChange(l: *Self, now: u64, rng: std.Random, g: *Group) bool {
            _ = l;
            if (g.changes == 0 or now < g.change_at) return false;
            g.changes -= 1;
            g.change_at = now +| (1 + rng.uintLessThan(u64, unsolicited_interval_ms));
            return true;
        }

        fn pollV1(l: *Self, now: u64, rng: std.Random, out: *[max_message]u8) ?Report {
            for (&l.groups) |*slot| if (slot.*) |*g| {
                const answer = if (g.answer_at) |at| now >= at else false;
                if (answer) g.answer_at = null;
                if (!l.takeChange(now, rng, g) and !answer) continue;
                const left = g.users == 0;
                const kind: icmpv6.Type = if (left) .mld_done else .mld_report;
                const group = g.addr;
                if (left) g.changes = 0; // one Done is enough
                l.dropDone(g);
                out[0..8].* = .{ @intFromEnum(kind), 0, 0, 0, 0, 0, 0, 0 };
                out[8..24].* = group.bytes;
                return .{ .dst = if (left) .all_routers else group, .message = out[0..24] };
            };
            return null;
        }

        const Writer = struct {
            out: *[max_message]u8,
            len: usize = 8,
            count: u16 = 0,

            fn add(w: *Writer, kind: u8, group: Address, sources: []const Address) void {
                const r = w.out[w.len..];
                r[0..2].* = .{ kind, 0 };
                std.mem.writeInt(u16, r[2..4], @intCast(sources.len), .big);
                r[4..20].* = group.bytes;
                for (sources, 0..) |s, i| r[20 + i * 16 ..][0..16].* = s.bytes;
                w.len += 20 + sources.len * 16;
                w.count += 1;
            }

            fn finish(w: *Writer) Report {
                w.out[0..6].* = .{ @intFromEnum(icmpv6.Type.mldv2_report), 0, 0, 0, 0, 0 };
                std.mem.writeInt(u16, w.out[6..8], w.count, .big);
                return .{ .dst = .all_mldv2_routers, .message = w.out[0..w.len] };
            }
        };

        pub fn nextDeadline(l: *const Self) ?u64 {
            var min: u64 = l.general_at orelse std.math.maxInt(u64);
            for (&l.groups) |*slot| if (slot.*) |*g| {
                if (g.answer_at) |at| min = @min(min, at);
                if (g.changes != 0) min = @min(min, g.change_at);
            };
            return if (min == std.math.maxInt(u64)) null else min;
        }
    };
}
