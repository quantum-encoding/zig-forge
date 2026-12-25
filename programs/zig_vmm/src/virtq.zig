//! The device's side of a split virtqueue (virtio 1.3, section 2.7).
//!
//! The driver is hostile. The three areas are checked against guest memory once, when the
//! queue is enabled, and after that are only indexed modulo the queue's size. Every
//! descriptor is copied out once, before it is judged, so changing it later changes
//! nothing. A chain ends after at most `size` descriptors, loop or not. Any violation is an
//! error; the device then stops the queue and asks for a reset (2.1.2).

const std = @import("std");
const memory = @import("memory.zig");
const Memory = memory.Memory;

/// The largest queue any device here offers, and so the longest chain.
pub const max_size = 256;

const f_next = 1;
const f_write = 2;
const f_indirect = 4;

pub const Error = error{
    /// More buffers made available than the queue holds.
    BadAvailIndex,
    /// A descriptor number outside its table.
    BadDescriptorIndex,
    /// A chain longer than the queue, which includes every loop.
    ChainTooLong,
    /// A buffer that is not wholly in guest memory.
    BadAddress,
    /// A device-readable buffer after a device-writable one.
    ReadableAfterWritable,
    /// An indirect table that is empty, ragged, nested, chained or not negotiated.
    BadIndirect,
};

pub const EnableError = error{ BadSize, Misaligned, OutOfBounds };

/// A request: its buffers, readable ones first.
pub const Chain = struct {
    head: u16 = 0,
    segments: [max_size][]u8 = undefined,
    readable: u16 = 0,
    count: u16 = 0,

    pub fn in(c: *const Chain) []const []u8 {
        return c.segments[0..c.readable];
    }

    pub fn out(c: *const Chain) []const []u8 {
        return c.segments[c.readable..c.count];
    }
};

pub fn length(segments: []const []u8) u64 {
    var n: u64 = 0;
    for (segments) |s| n += s.len;
    return n;
}

/// The part of `segments` from byte `skip` on, at most `limit` bytes, a piece at a time.
/// How the driver divides a request into buffers means nothing (section 2.7.4).
pub const Pieces = struct {
    segments: []const []u8,
    skip: u64 = 0,
    limit: u64 = std.math.maxInt(u64),

    pub fn next(p: *Pieces) ?[]u8 {
        while (p.segments.len > 0 and p.limit > 0) {
            const s = p.segments[0];
            p.segments = p.segments[1..];
            if (p.skip >= s.len) {
                p.skip -= s.len;
                continue;
            }
            const rest = s[@intCast(p.skip)..];
            p.skip = 0;
            const n: usize = @intCast(@min(rest.len, p.limit));
            p.limit -= n;
            return rest[0..n];
        }
        return null;
    }
};

/// Copy from the guest's buffers, from byte `skip` on. Returns how much there was.
pub fn gather(segments: []const []u8, skip: u64, to: []u8) usize {
    var pieces: Pieces = .{ .segments = segments, .skip = skip, .limit = to.len };
    var n: usize = 0;
    while (pieces.next()) |p| : (n += p.len) @memcpy(to[n..][0..p.len], p);
    return n;
}

/// Copy to the guest's buffers, from byte `skip` on. Returns how much fitted.
pub fn scatter(segments: []const []u8, skip: u64, from: []const u8) usize {
    var pieces: Pieces = .{ .segments = segments, .skip = skip, .limit = from.len };
    var n: usize = 0;
    while (pieces.next()) |p| : (n += p.len) @memcpy(p, from[n..][0..p.len]);
    return n;
}

pub const Queue = struct {
    /// Set by the driver before it enables the queue.
    size: u16 = 0,
    desc_addr: u64 = 0,
    avail_addr: u64 = 0,
    used_addr: u64 = 0,

    enabled: bool = false,
    indirect: bool = false,
    event_idx: bool = false,

    desc: []u8 = &.{},
    avail: []u8 = &.{},
    used: []u8 = &.{},
    next_avail: u16 = 0,
    next_used: u16 = 0,
    /// next_used when the driver was last told.
    signalled: u16 = 0,

    pub fn enable(q: *Queue, mem: *const Memory) EnableError!void {
        if (q.size == 0 or q.size > max_size or !std.math.isPowerOfTwo(q.size)) return error.BadSize;
        if (q.desc_addr % 16 != 0 or q.avail_addr % 2 != 0 or q.used_addr % 4 != 0) return error.Misaligned;
        const n: u64 = q.size;
        q.desc = try mem.slice(q.desc_addr, 16 * n);
        q.avail = try mem.slice(q.avail_addr, 6 + 2 * n);
        q.used = try mem.slice(q.used_addr, 6 + 8 * n);
        q.next_avail = 0;
        q.next_used = 0;
        q.signalled = 0;
        q.enabled = true;
    }

    fn availIndex(q: *const Queue) u16 {
        return memory.loadAcquire(u16, q.avail[2..]);
    }

    /// Take the next request, or null if there is none.
    pub fn pop(q: *Queue, mem: *const Memory, chain: *Chain) Error!?*Chain {
        if (!q.enabled) return null;
        const waiting = q.availIndex() -% q.next_avail;
        if (waiting == 0) return null;
        if (waiting > q.size) return error.BadAvailIndex;
        const slot: usize = q.next_avail % q.size;
        const head = memory.load(u16, q.avail[4 + 2 * slot ..]);
        chain.* = .{ .head = head };
        try q.walk(mem, chain);
        q.next_avail +%= 1;
        return chain;
    }

    fn walk(q: *const Queue, mem: *const Memory, chain: *Chain) Error!void {
        var table: []const u8 = q.desc;
        var entries: usize = q.size;
        var index: usize = chain.head;
        var direct = true;
        var seen: usize = 0;
        while (true) {
            if (index >= entries) return error.BadDescriptorIndex;
            // The indirect descriptor itself is not a buffer and is not counted.
            if (seen == q.size) return error.ChainTooLong;
            const raw = memory.load(u128, table[16 * index ..][0..16]);
            const addr: u64 = @truncate(raw);
            const len: u32 = @truncate(raw >> 64);
            const flags: u16 = @truncate(raw >> 96);
            const next: u16 = @truncate(raw >> 112);
            if (flags & f_indirect != 0) {
                if (!direct or !q.indirect or flags & f_next != 0) return error.BadIndirect;
                if (len == 0 or len % 16 != 0) return error.BadIndirect;
                table = mem.slice(addr, len) catch return error.BadAddress;
                entries = len / 16;
                index = 0;
                direct = false;
                continue;
            }
            seen += 1;
            const buffer = mem.slice(addr, len) catch return error.BadAddress;
            if (flags & f_write == 0) {
                if (chain.readable != chain.count) return error.ReadableAfterWritable;
                chain.readable += 1;
            }
            chain.segments[chain.count] = buffer;
            chain.count += 1;
            if (flags & f_next == 0) return;
            index = next;
        }
    }

    /// Put back the request taken last, for when there is nothing to answer it with yet.
    pub fn unpop(q: *Queue) void {
        q.next_avail -%= 1;
    }

    /// Give a request back; `written` bytes of its writable buffers were filled.
    pub fn push(q: *Queue, head: u16, written: u32) void {
        const slot: usize = q.next_used % q.size;
        memory.store(u32, q.used[4 + 8 * slot ..], head);
        memory.store(u32, q.used[8 + 8 * slot ..], written);
        q.next_used +%= 1;
        memory.storeRelease(u16, q.used[2..], q.next_used);
    }

    /// Whether the driver wants an interrupt for what was pushed since it last had one.
    pub fn wantsInterrupt(q: *Queue) bool {
        if (q.next_used == q.signalled) return false;
        memory.fence();
        const old = q.signalled;
        q.signalled = q.next_used;
        if (!q.event_idx) return memory.load(u16, q.avail) & 1 == 0;
        const event = memory.load(u16, q.avail[4 + 2 * @as(usize, q.size) ..]);
        return q.next_used -% event -% 1 < q.next_used -% old;
    }

    /// Ask to be told of the next request. True if one came in the meantime.
    pub fn rearm(q: *Queue) bool {
        if (!q.enabled) return false;
        if (q.event_idx) memory.store(u16, q.used[4 + 8 * @as(usize, q.size) ..], q.next_avail);
        memory.fence();
        return q.availIndex() != q.next_avail;
    }
};
