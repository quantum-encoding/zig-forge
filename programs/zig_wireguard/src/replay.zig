//! The sliding window that refuses a data counter seen before (RFC 6479's block layout).

const std = @import("std");

pub const Window = struct {
    /// The highest counter accepted, meaningful once anything has been.
    last: u64 = 0,
    ring: [blocks]u64 = @splat(0),

    const blocks = 128;
    /// How far behind the highest counter a packet may arrive.
    pub const size = (blocks - 1) * 64;

    /// True once per counter, for counters below `limit` and not further than `size` behind.
    /// Call only after the packet has been authenticated.
    pub fn accept(w: *Window, counter: u64, limit: u64) bool {
        if (counter >= limit) return false;
        const block = counter >> 6;
        if (counter > w.last) {
            const current = w.last >> 6;
            const fresh = @min(block - current, blocks);
            for (0..@intCast(fresh)) |i| w.ring[@intCast((current + 1 + i) % blocks)] = 0;
            w.last = counter;
        } else if (w.last - counter > size) return false;

        const word = &w.ring[@intCast(block % blocks)];
        const bit = @as(u64, 1) << @truncate(counter);
        if (word.* & bit != 0) return false;
        word.* |= bit;
        return true;
    }
};
