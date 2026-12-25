//! One list for every literal. All lists share one pool, so there is one allocation and not
//! one for each literal.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Lit = @import("types.zig").Lit;

pub const Ref = u32;

pub const Watch = packed struct(u64) {
    ref: Ref,
    /// Another literal of the clause: when it is true the clause need not be read.
    blocker_index: u31,
    /// The clause is just this literal and the blocker.
    binary: bool,

    pub fn init(ref: Ref, b: Lit, binary: bool) Watch {
        return .{ .ref = ref, .blocker_index = @intCast(b.index()), .binary = binary };
    }

    pub fn blocker(w: Watch) Lit {
        return @bitCast(@as(u32, w.blocker_index));
    }
};

/// The clauses that have to be looked at when a literal becomes false.
pub const Watches = Lists(Watch);

pub fn Lists(comptime T: type) type {
    return struct {
        const Self = @This();

        pool: std.ArrayList(T) = .empty,
        heads: std.ArrayList(Head) = .empty,

        const Head = struct { start: usize = 0, len: u32 = 0, cap: u32 = 0 };

        pub fn deinit(w: *Self, gpa: Allocator) void {
            w.pool.deinit(gpa);
            w.heads.deinit(gpa);
            w.* = undefined;
        }

        pub fn of(w: *const Self, l: Lit) []T {
            const h = w.heads.items[l.index()];
            return w.pool.items[h.start..][0..h.len];
        }

        pub fn shrink(w: *Self, l: Lit, n: usize) void {
            const h = &w.heads.items[l.index()];
            std.debug.assert(n <= h.len);
            h.len = @intCast(n);
        }

        pub fn push(w: *Self, gpa: Allocator, l: Lit, x: T) Allocator.Error!void {
            const h = &w.heads.items[l.index()];
            if (h.len == h.cap) {
                const cap = @max(4, h.cap * 2);
                const start = w.pool.items.len;
                try w.pool.ensureUnusedCapacity(gpa, cap);
                w.pool.items.len += cap;
                @memcpy(w.pool.items[start..][0..h.len], w.pool.items[h.start..][0..h.len]);
                h.start = start;
                h.cap = cap;
            }
            w.pool.items[h.start + h.len] = x;
            h.len += 1;
        }

        /// Empty lists with room for as many as `counts` says, and some more.
        pub fn reset(w: *Self, gpa: Allocator, counts: []const u32) Allocator.Error!void {
            std.debug.assert(counts.len == w.heads.items.len);
            var total: usize = 0;
            for (w.heads.items, counts) |*h, n| {
                const cap = if (n == 0) 0 else n + n / 4 + 1;
                h.* = .{ .start = total, .cap = cap };
                total += cap;
            }
            w.pool.clearRetainingCapacity();
            if (w.pool.capacity / 4 > total) w.pool.shrinkAndFree(gpa, 0);
            try w.pool.ensureTotalCapacity(gpa, total);
            w.pool.items.len = total;
        }

        /// Removes one entry and keeps the order of the others.
        pub fn take(w: *Self, l: Lit, i: usize) void {
            const list = w.of(l);
            std.mem.copyForwards(T, list[i .. list.len - 1], list[i + 1 ..]);
            w.shrink(l, list.len - 1);
        }
    };
}
