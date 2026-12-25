//! Fragments, without buffering them. The first fragment must hold the whole transport
//! header, so the rules can judge it; its verdict then covers the rest of the datagram.
//!
//! The host behind the filter does the reassembly. What it must never see is a datagram that
//! reassembles into something other than what was judged. So later fragments pass only after
//! the first; a piece lying wholly inside what already passed is dropped as a duplicate; and
//! one that overlaps in part condemns the whole datagram (RFC 1858, RFC 3128, RFC 5722).

const std = @import("std");
const t = @import("types.zig");
const packet = @import("packet.zig");

/// Separate stretches of one datagram that may be outstanding at a time.
pub const max_ranges = 8;

pub const Range = struct { start: u32, end: u32 };

/// The connection a fragmented TCP segment belongs to: its sequence numbers are only settled
/// when the last piece shows how long it was.
pub const TcpTail = struct { entry: u32, serial: u32, from: u1, first_end: u32, first_len: u32 };

pub const Datagram = struct {
    used: bool = false,
    direction: t.Direction = .in,
    src: t.Addr = undefined,
    dst: t.Addr = undefined,
    id: u32 = 0,
    /// IPv4 identifies datagrams per protocol (RFC 791); IPv6 does not (RFC 8200 4.5).
    protocol: u8 = 0,
    expires: u64 = 0,
    /// Overlapping fragments were seen; nothing more of this datagram passes.
    condemned: bool = false,
    /// Payload size, once the last fragment has shown it.
    total: ?u32 = null,
    ranges: [max_ranges]Range = undefined,
    n: u8 = 0,
    tcp: ?TcpTail = null,

    /// Sorted, disjoint, not even touching. False when `r` overlaps or there is no room.
    fn add(d: *Datagram, r: Range) bool {
        var at: usize = 0;
        while (at < d.n and d.ranges[at].end < r.start) at += 1;
        const joins_left = at < d.n and d.ranges[at].end == r.start;
        const next = if (joins_left) at + 1 else at;
        if (next < d.n and d.ranges[next].start < r.end) return false;
        const joins_right = next < d.n and d.ranges[next].start == r.end;
        if (joins_left and joins_right) {
            d.ranges[at].end = d.ranges[next].end;
            std.mem.copyForwards(Range, d.ranges[next .. d.n - 1], d.ranges[next + 1 .. d.n]);
            d.n -= 1;
        } else if (joins_left) {
            d.ranges[at].end = r.end;
        } else if (joins_right) {
            d.ranges[at].start = r.start;
        } else {
            if (d.n == max_ranges) return false;
            std.mem.copyBackwards(Range, d.ranges[at + 1 .. d.n + 1], d.ranges[at..d.n]);
            d.ranges[at] = r;
            d.n += 1;
        }
        return true;
    }

    fn complete(d: *const Datagram) bool {
        return d.total != null and d.n == 1 and d.ranges[0].start == 0 and d.ranges[0].end == d.total.?;
    }
};

pub const Table = struct {
    slots: []Datagram,
    /// At least as long as any host behind the filter keeps fragments: RFC 8200 says 60 s.
    timeout: u64,

    pub fn clear(self: Table) void {
        @memset(self.slots, .{});
    }

    pub fn find(self: Table, d: t.Direction, p: *const packet.Packet, now: u64) ?*Datagram {
        const id = p.fragment.?.id;
        for (self.slots) |*s| {
            if (s.used and s.expires > now and s.id == id and s.direction == d and
                (p.family == .v6 or s.protocol == p.protocol) and
                s.src.eql(p.src) and s.dst.eql(p.dst)) return s;
        }
        return null;
    }

    /// A slot for a new datagram. Without a free one the oldest inbound datagram gives way, so
    /// that a flood of first fragments cannot shut others out until they expire; the host's own
    /// give way only to each other.
    ///
    /// A datagram that starts afresh is judged again from its first fragment. What it can no
    /// longer be compared with is what already passed: overlaps are then the receiving host's
    /// to refuse.
    pub fn slotFor(self: Table, d: t.Direction, now: u64) ?*Datagram {
        var oldest: [2]?*Datagram = .{ null, null };
        for (self.slots) |*s| {
            if (!s.used or s.expires <= now) return s;
            const o = &oldest[@intFromEnum(s.direction)];
            if (o.* == null or s.expires < o.*.?.expires) o.* = s;
        }
        if (oldest[@intFromEnum(t.Direction.in)]) |s| return s;
        return if (d == .out) oldest[@intFromEnum(t.Direction.out)] else null;
    }

    /// Remember an accepted first fragment.
    pub fn start(self: Table, slot: *Datagram, d: t.Direction, p: *const packet.Packet, now: u64) void {
        const f = p.fragment.?;
        slot.* = .{ .used = true, .direction = d, .src = p.src, .dst = p.dst, .id = f.id, .protocol = p.protocol, .expires = now +| self.timeout };
        _ = slot.add(.{ .start = 0, .end = f.len });
    }

    pub const Verdict = enum { pass, complete, duplicate, overlap };

    /// Judge another fragment of an accepted datagram. A condemned one keeps its slot until
    /// it expires, so its identifier cannot start afresh meanwhile.
    pub fn next(_: Table, slot: *Datagram, p: *const packet.Packet, commit: bool) Verdict {
        var s = slot.*;
        const v = judge(&s, p.fragment.?);
        if (v == .overlap) s.condemned = true;
        if (commit) slot.* = s;
        return v;
    }

    fn judge(s: *Datagram, f: packet.Fragment) Verdict {
        if (s.condemned) return .overlap;
        const end = f.offset + f.len;
        for (s.ranges[0..s.n]) |r| if (r.start <= f.offset and end <= r.end) return .duplicate;
        const last_end = if (s.n == 0) 0 else s.ranges[s.n - 1].end;
        if (!f.more) {
            // Two ends, or an end before data already seen.
            if (s.total != null or last_end > end) return .overlap;
            s.total = end;
        } else if (s.total) |total| if (end >= total) return .overlap;
        if (!s.add(.{ .start = f.offset, .end = end })) return .overlap;
        return if (s.complete()) .complete else .pass;
    }
};
