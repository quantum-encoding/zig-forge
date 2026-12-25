//! Fragment reassembly (RFC 8200 section 4.5, RFC 5722, 6946, 7112, 3168 section 5.3) in fixed storage,
//! and the reverse: cutting a packet into fragments.
//!
//! Overlapping fragments void the whole packet, including fragments still to come. An exact
//! duplicate (same place, same octets) is ignored, as RFC 8200 allows.

const std = @import("std");
const packet = @import("packet.zig");
const Address = @import("address.zig").Address;

pub const Options = struct {
    /// Packets under reassembly at once.
    slots: usize = 4,
    /// Largest Fragmentable Part put back together. RFC 8200 section 5 asks for packets of 1500.
    max_payload: usize = 8192,
    /// Per-Fragment headers kept from the first fragment, IPv6 header included.
    max_headers: usize = 256,
    /// Fragments one packet may arrive in.
    max_fragments: usize = 64,
    timeout_ms: u64 = 60_000,
};

pub const Result = union(enum) {
    /// Kept, or a duplicate; more fragments are needed.
    pending,
    /// The whole packet, Fragment header removed. Valid until the next call to the reassembler.
    complete: []const u8,
    /// Refused; answer with this Parameter Problem about the fragment.
    problem: packet.Problem,
    /// Refused in silence.
    discard: Reason,

    pub const Reason = enum { overlap, too_big, too_many, empty, inconsistent };
};

pub fn Reassembler(comptime options: Options) type {
    comptime {
        std.debug.assert(options.max_payload <= 65535 and options.max_payload % 8 == 0);
        std.debug.assert(options.max_headers >= packet.header_len);
    }
    return struct {
        const Self = @This();

        const Range = struct { start: u16, end: u16 };

        const Slot = struct {
            state: enum { free, collecting, void_until_timeout } = .free,
            src: Address = undefined,
            dst: Address = undefined,
            id: u32 = undefined,
            deadline: u64 = 0,
            /// Known once the last fragment is in.
            total: ?u16 = null,
            received: u16 = 0,
            ranges: [options.max_fragments]Range = undefined,
            range_count: usize = 0,
            /// Length of the Per-Fragment headers; 0 until the first fragment is in.
            headers_len: usize = 0,
            named_at: usize = 0,
            first_len: usize = 0,
            next_header: u8 = 0,
            link_multicast: bool = false,
            /// The ECN codepoints seen, bit n for codepoint n.
            marks: u4 = 0,
            /// Headers end, and data starts, at `options.max_headers`, so the finished packet
            /// is already in one piece.
            buffer: [options.max_headers + options.max_payload]u8 = undefined,
        };

        slots: [options.slots]Slot = @splat(.{}),
        /// Slots taken from an unfinished packet to make room for a newer one.
        evictions: u64 = 0,

        /// Take a fragment. `whole` is the fragment packet, `f` what `packet.walk` found in it.
        pub fn add(
            r: *Self,
            now: u64,
            whole: packet.Packet,
            f: packet.Fragment,
            limits: packet.Limits,
            link_multicast: bool,
        ) Result {
            const data = whole.bytes[f.offset + packet.fragment_header_len ..];
            const start: usize = f.header.offset;
            if (f.header.more and data.len % 8 != 0) {
                return .{ .problem = .{ .code = .erroneous_field, .pointer = 4 } };
            }
            // The Per-Fragment headers of this fragment stand in for the first one's.
            if (f.offset - packet.header_len + start + data.len > 65535) {
                return .{ .problem = .{ .code = .erroneous_field, .pointer = @intCast(f.offset + 2) } };
            }
            if (start == 0 and !holdsWholeChain(whole, f, limits)) {
                return .{ .problem = .{ .code = .incomplete_first_fragment, .pointer = 0 } };
            }
            // Hop-by-Hop Options may only follow the IPv6 header, which the finished packet would
            // make it look like (RFC 8200 section 4).
            if (start == 0 and f.header.next_header == packet.proto.hop_by_hop) {
                return .{ .problem = .{ .code = .unrecognized_next_header, .pointer = @intCast(f.offset) } };
            }
            if (data.len == 0) return .{ .discard = .empty };

            const s = r.slotFor(now, whole.header.src, whole.header.dst, f.header.id);
            if (s.state == .void_until_timeout) return .{ .discard = .overlap };
            const end = start + data.len;
            if (end > options.max_payload or f.offset > options.max_headers) return voidSlot(s, .too_big);

            for (s.ranges[0..s.range_count]) |have| {
                if (have.start == start and have.end == end) {
                    const same_end = f.header.more == (s.total == null or s.total.? != end);
                    const kept = s.buffer[options.max_headers + start ..][0..data.len];
                    if (same_end and std.mem.eql(u8, kept, data)) return .pending;
                    return voidSlot(s, .overlap);
                }
                if (start < have.end and have.start < end) return voidSlot(s, .overlap);
                // The last fragment ends the packet: nothing may lie beyond it.
                if (!f.header.more and have.end > end) return voidSlot(s, .inconsistent);
            }
            if (s.total) |total| if (!f.header.more or end > total) return voidSlot(s, .inconsistent);
            if (s.range_count == options.max_fragments) return voidSlot(s, .too_many);

            s.ranges[s.range_count] = .{ .start = @intCast(start), .end = @intCast(end) };
            s.range_count += 1;
            s.received += @intCast(data.len);
            if (!f.header.more) s.total = @intCast(end);
            s.marks |= @as(u4, 1) << @as(u2, @truncate(whole.header.traffic_class));
            @memcpy(s.buffer[options.max_headers + start ..][0..data.len], data);
            if (start == 0) {
                s.headers_len = f.offset;
                s.named_at = f.named_at;
                s.first_len = data.len;
                s.next_header = f.header.next_header;
                s.link_multicast = link_multicast;
                @memcpy(s.buffer[options.max_headers - f.offset ..][0..f.offset], whole.bytes[0..f.offset]);
            }

            // Ranges never overlap, so having `total` octets means having all of them.
            const total = s.total orelse return .pending;
            if (s.received != total) return .pending;
            s.state = .free;
            const out = s.buffer[options.max_headers - s.headers_len .. options.max_headers + total];
            const payload = out.len - packet.header_len;
            if (payload > 65535) return .{ .discard = .too_big };
            // RFC 3168 section 5.3: congestion that any fragment met counts for the packet, and
            // one sender marks all of them as capable of ECN or none.
            if (s.marks & 1 != 0 and s.marks != 1) return .{ .discard = .inconsistent };
            if (s.marks & 8 != 0) out[1] |= 0x30;
            out[s.named_at] = s.next_header;
            std.mem.writeInt(u16, out[4..6], @intCast(payload), .big);
            return .{ .complete = out };
        }

        fn voidSlot(s: *Slot, reason: Result.Reason) Result {
            s.state = .void_until_timeout;
            return .{ .discard = reason };
        }

        fn slotFor(r: *Self, now: u64, src: Address, dst: Address, id: u32) *Slot {
            for (&r.slots) |*s| {
                if (s.state == .free or s.id != id or !s.src.eql(src) or !s.dst.eql(dst)) continue;
                if (now < s.deadline) return s;
                s.state = .free; // too late to join: this fragment starts a new packet
            }
            var pick = &r.slots[0];
            for (&r.slots) |*s| {
                if (s.state == .free) {
                    pick = s;
                    break;
                }
                // Full: the oldest packet gives way, so a flood of fragments that never
                // complete cannot shut reassembly down for a minute.
                if (s.deadline < pick.deadline) pick = s;
            }
            if (pick.state != .free) r.evictions += 1;
            pick.state = .collecting;
            pick.src = src;
            pick.dst = dst;
            pick.id = id;
            pick.deadline = now +| options.timeout_ms;
            pick.total = null;
            pick.received = 0;
            pick.range_count = 0;
            pick.headers_len = 0;
            pick.marks = 0;
            return pick;
        }

        pub fn nextDeadline(r: *const Self) ?u64 {
            var min: ?u64 = null;
            for (&r.slots) |*s| {
                if (s.state != .free) min = @min(min orelse s.deadline, s.deadline);
            }
            return min;
        }

        pub const Expired = struct {
            /// The first fragment as it arrived, cut to `out`, when it arrived at all: the packet
            /// a Time Exceeded (code 1) goes back about.
            first: ?[]const u8,
            link_multicast: bool,
        };

        /// Drop one packet whose time is up. Call until it returns null.
        pub fn expire(r: *Self, now: u64, out: []u8) ?Expired {
            for (&r.slots) |*s| {
                if (s.state == .free or now < s.deadline) continue;
                const report = s.state == .collecting and s.headers_len != 0;
                s.state = .free;
                if (!report) return .{ .first = null, .link_multicast = false };
                var fh: [packet.fragment_header_len]u8 = undefined;
                (packet.FragmentHeader{
                    .next_header = s.next_header,
                    .offset = 0,
                    .more = true,
                    .id = s.id,
                }).write(&fh);
                const parts = [_][]const u8{
                    s.buffer[options.max_headers - s.headers_len .. options.max_headers],
                    &fh,
                    s.buffer[options.max_headers..][0..s.first_len],
                };
                var n: usize = 0;
                for (parts) |part| {
                    const take = @min(part.len, out.len - n);
                    @memcpy(out[n..][0..take], part[0..take]);
                    n += take;
                }
                return .{ .first = out[0..n], .link_multicast = s.link_multicast };
            }
            return null;
        }
    };
}

/// Whether a first fragment holds every header through the upper-layer one (RFC 7112).
fn holdsWholeChain(whole: packet.Packet, f: packet.Fragment, limits: packet.Limits) bool {
    // Walk on from the Fragment header as if it were an atomic fragment.
    var next = f.header.next_header;
    var at = f.offset + packet.fragment_header_len;
    const b = whole.bytes;
    var headers: usize = 0;
    while (true) : (headers += 1) {
        switch (next) {
            packet.proto.hop_by_hop, packet.proto.routing, packet.proto.destination_options => {},
            // Refused later, whatever follows.
            packet.proto.fragment, packet.proto.none => return true,
            else => return b.len - at >= packet.minUpperLen(next),
        }
        if (headers > limits.max_headers) return true; // `walk` refuses the finished packet
        if (b.len - at < 8) return false;
        const len = (@as(usize, b[at + 1]) + 1) * 8;
        if (len > b.len - at) return false;
        next = b[at];
        at += len;
    }
}

/// Cuts a packet into fragments no longer than an MTU.
pub const Fragmenter = struct {
    whole: []const u8,
    /// Length of the Per-Fragment headers.
    headers_len: usize,
    /// The Next Header octet of the last Per-Fragment header.
    named_at: usize,
    id: u32,
    /// Octets of the Fragmentable Part in each fragment but the last.
    step: usize,
    at: usize = 0,

    /// `whole` is a finished packet. Its Hop-by-Hop Options and Routing headers are repeated in
    /// every fragment, the rest is divided. Null when `mtu` leaves no room or the packet is not
    /// one `packet.Packet.parse` accepts.
    pub fn init(whole: []const u8, mtu: usize, id: u32) ?Fragmenter {
        const p = packet.Packet.parse(whole) catch return null;
        var headers_len: usize = packet.header_len;
        var named_at: usize = 6;
        while (true) {
            const following = p.bytes[named_at];
            if (following != packet.proto.hop_by_hop and following != packet.proto.routing) break;
            if (p.bytes.len - headers_len < 8) return null;
            const len = (@as(usize, p.bytes[headers_len + 1]) + 1) * 8;
            if (len > p.bytes.len - headers_len) return null;
            named_at = headers_len;
            headers_len += len;
        }
        const overhead = headers_len + packet.fragment_header_len;
        if (mtu < overhead + 8) return null;
        return .{
            .whole = p.bytes,
            .headers_len = headers_len,
            .named_at = named_at,
            .id = id,
            .step = @min(mtu - overhead, 65528) & ~@as(usize, 7),
        };
    }

    pub fn count(f: Fragmenter) usize {
        return (f.whole.len - f.headers_len + f.step - 1) / f.step;
    }

    /// Write the next fragment packet into `out`, which must hold the MTU given to `init`.
    pub fn next(f: *Fragmenter, out: []u8) ?[]const u8 {
        const body = f.whole[f.headers_len..];
        if (f.at >= body.len) return null;
        const data = body[f.at..][0..@min(f.step, body.len - f.at)];
        const total = f.headers_len + packet.fragment_header_len + data.len;
        @memcpy(out[0..f.headers_len], f.whole[0..f.headers_len]);
        out[f.named_at] = packet.proto.fragment;
        std.mem.writeInt(u16, out[4..6], @intCast(total - packet.header_len), .big);
        (packet.FragmentHeader{
            .next_header = f.whole[f.named_at],
            .offset = @intCast(f.at),
            .more = f.at + data.len < body.len,
            .id = f.id,
        }).write(out[f.headers_len..][0..packet.fragment_header_len]);
        @memcpy(out[total - data.len ..][0..data.len], data);
        f.at += data.len;
        return out[0..total];
    }
};
