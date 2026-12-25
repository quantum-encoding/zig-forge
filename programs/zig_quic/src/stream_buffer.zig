//! The two halves of an ordered byte stream over lossy packets, used for STREAM and CRYPTO data.
const std = @import("std");
const ranges = @import("ranges.zig");
const RangeSet = ranges.RangeSet;

/// Most separate pieces kept per stream. A sender that fragments worse than this is refused:
/// a full default window in 1200-byte packets with every other one lost makes under 500.
pub const max_pieces = 1024;

/// Bytes written by the application until the peer has acknowledged them.
pub const SendBuffer = struct {
    /// Stream bytes [base, base + data.len); `head` of `data` is already acknowledged and
    /// waits to be compacted away.
    data: std.ArrayList(u8) = .empty,
    head: usize = 0,
    /// Offset of data.items[head]: everything below is acknowledged.
    base: u64 = 0,
    /// Next byte that has never been sent.
    next: u64 = 0,
    /// Sent, then declared lost: to be sent again before anything new.
    lost: RangeSet = .empty,
    /// Acknowledged above `base`.
    acked: RangeSet = .empty,

    pub fn deinit(b: *SendBuffer, gpa: std.mem.Allocator) void {
        b.data.deinit(gpa);
        b.lost.deinit(gpa);
        b.acked.deinit(gpa);
        b.* = .{};
    }

    /// Offset one past the last byte written.
    pub fn end(b: *const SendBuffer) u64 {
        return b.base + (b.data.items.len - b.head);
    }

    pub fn buffered(b: *const SendBuffer) usize {
        return b.data.items.len - b.head;
    }

    pub fn append(b: *SendBuffer, gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!void {
        // Amortised: moves at most as many bytes as were acknowledged since the last move.
        if (b.head > 4096 and b.head * 2 >= b.data.items.len) {
            const live = b.data.items.len - b.head;
            std.mem.copyForwards(u8, b.data.items[0..live], b.data.items[b.head..]);
            b.data.shrinkRetainingCapacity(live);
            b.head = 0;
        }
        try b.data.appendSlice(gpa, bytes);
    }

    pub const Chunk = struct { offset: u64, data: []const u8 };

    /// What to send next: lost bytes first, else new ones below `limit` (flow control). At
    /// most `max` bytes. Nothing is marked; call `sent` with what went out.
    pub fn peek(b: *const SendBuffer, limit: u64, max: usize) ?Chunk {
        if (max == 0) return null;
        const r: ranges.Range = b.lost.first() orelse .{ .start = b.next, .end = @min(limit, b.end()) };
        if (r.start >= r.end) return null;
        const n: usize = @intCast(@min(r.len(), max));
        const at = b.head + @as(usize, @intCast(r.start - b.base));
        return .{ .offset = r.start, .data = b.data.items[at..][0..n] };
    }

    pub fn sent(b: *SendBuffer, gpa: std.mem.Allocator, offset: u64, len: usize) error{OutOfMemory}!void {
        const to = offset + len;
        if (offset >= b.next) b.next = to else try b.lost.remove(gpa, offset, to);
    }

    pub fn onLost(b: *SendBuffer, gpa: std.mem.Allocator, offset: u64, len: u64) error{OutOfMemory}!void {
        // Only what is still unacknowledged; pieces are bounded by the packets in flight.
        const to = offset + len;
        var from = @max(offset, b.base);
        for (b.acked.items.items) |a| {
            if (a.end <= from) continue;
            if (a.start >= to) break;
            if (a.start > from) try b.markLost(gpa, from, a.start);
            from = a.end;
        }
        if (from < to) try b.markLost(gpa, from, to);
    }

    fn markLost(b: *SendBuffer, gpa: std.mem.Allocator, from: u64, to: u64) error{OutOfMemory}!void {
        b.lost.insert(gpa, from, to, std.math.maxInt(usize)) catch return error.OutOfMemory;
    }

    pub fn onAcked(b: *SendBuffer, gpa: std.mem.Allocator, offset: u64, len: u64) error{OutOfMemory}!void {
        const to = offset + len;
        if (to <= b.base) return;
        try b.lost.remove(gpa, offset, to);
        b.acked.insert(gpa, @max(offset, b.base), to, std.math.maxInt(usize)) catch return error.OutOfMemory;
        const f = b.acked.first() orelse return;
        if (f.start != b.base) return;
        b.head += @intCast(f.end - b.base);
        b.base = f.end;
        b.acked.removeFirst();
        if (b.head == b.data.items.len) {
            b.data.clearRetainingCapacity();
            b.head = 0;
        }
    }

    /// Forget what was sent, so it all goes out again (after a Retry).
    pub fn rewind(b: *SendBuffer) void {
        std.debug.assert(b.base == 0);
        b.next = 0;
        b.lost.clear();
    }

    pub fn allAcked(b: *const SendBuffer) bool {
        return b.buffered() == 0;
    }
};

/// Bytes received, in any order, until the application has read them. The caller bounds the
/// offsets it passes in (flow control), and so the memory used.
pub const RecvBuffer = struct {
    /// Bytes from offset `base - head` up; holes hold stale bytes and are never returned.
    data: std.ArrayList(u8) = .empty,
    head: usize = 0,
    /// Offset of the next byte to read.
    base: u64 = 0,
    /// Received at or above `base`.
    have: RangeSet = .empty,

    pub fn deinit(b: *RecvBuffer, gpa: std.mem.Allocator) void {
        b.data.deinit(gpa);
        b.have.deinit(gpa);
        b.* = .{};
    }

    /// Store `bytes` at `offset`. Bytes received before win over a retransmission that
    /// disagrees, so nothing already readable changes.
    pub fn write(b: *RecvBuffer, gpa: std.mem.Allocator, offset: u64, bytes: []const u8) RangeSet.InsertError!void {
        const to = offset + bytes.len;
        if (to <= b.base or bytes.len == 0) return;
        const from = @max(offset, b.base);
        const src = bytes[@intCast(from - offset)..];

        // Claim the range first: it is what can be refused.
        var gaps_from = from;
        var gap_buf: [64]ranges.Range = undefined;
        var gap_len: usize = 0;
        var overflow = false;
        for (b.have.items.items) |h| {
            if (h.end <= gaps_from) continue;
            if (h.start >= to) break;
            if (h.start > gaps_from) {
                if (gap_len == gap_buf.len) {
                    overflow = true;
                    break;
                }
                gap_buf[gap_len] = .{ .start = gaps_from, .end = h.start };
                gap_len += 1;
            }
            gaps_from = h.end;
        }
        if (gaps_from < to and !overflow) {
            if (gap_len == gap_buf.len) {
                overflow = true;
            } else {
                gap_buf[gap_len] = .{ .start = gaps_from, .end = to };
                gap_len += 1;
            }
        }
        // One frame across more than 64 holes comes from no real sender.
        if (overflow) return error.TooManyRanges;
        if (gap_len == 0) return;

        b.compact();
        const need = b.head + @as(usize, @intCast(to - b.base));
        if (need > b.data.items.len) try b.data.resize(gpa, need);
        try b.have.insert(gpa, from, to, max_pieces);
        for (gap_buf[0..gap_len]) |g| {
            const at = b.head + @as(usize, @intCast(g.start - b.base));
            const n: usize = @intCast(g.len());
            @memcpy(b.data.items[at..][0..n], src[@intCast(g.start - from)..][0..n]);
        }
    }

    fn compact(b: *RecvBuffer) void {
        if (b.head == 0) return;
        if (b.head == b.data.items.len) {
            b.data.clearRetainingCapacity();
            b.head = 0;
        } else if (b.head > 4096 and b.head * 2 >= b.data.items.len) {
            const live = b.data.items.len - b.head;
            std.mem.copyForwards(u8, b.data.items[0..live], b.data.items[b.head..]);
            b.data.shrinkRetainingCapacity(live);
            b.head = 0;
        }
    }

    /// Free the memory when nothing is held and there is more of it than `max` bytes.
    pub fn releaseIdle(b: *RecvBuffer, gpa: std.mem.Allocator, max: usize) void {
        if (!b.have.isEmpty() or b.data.capacity <= max) return;
        b.data.clearAndFree(gpa);
        b.head = 0;
    }

    /// The contiguous bytes ready to be read.
    pub fn readable(b: *const RecvBuffer) []const u8 {
        const f = b.have.first() orelse return "";
        if (f.start != b.base) return "";
        return b.data.items[b.head..][0..@intCast(f.len())];
    }

    pub fn consume(b: *RecvBuffer, n: usize) void {
        if (n == 0) return;
        const f = &b.have.items.items[0];
        std.debug.assert(f.start == b.base and n <= f.len());
        f.start += n;
        b.base += n;
        b.head += n;
        if (f.start == f.end) b.have.removeFirst();
    }
};
