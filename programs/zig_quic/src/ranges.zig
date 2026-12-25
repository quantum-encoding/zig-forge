//! A sorted set of disjoint half-open ranges of u64, with a caller-chosen cap on how many
//! pieces a peer can make us remember.
const std = @import("std");

pub const Range = struct {
    start: u64,
    end: u64,

    pub fn len(r: Range) u64 {
        return r.end - r.start;
    }
};

pub const RangeSet = struct {
    /// Ascending, disjoint and never touching.
    items: std.ArrayList(Range) = .empty,

    pub const empty: RangeSet = .{};
    pub const InsertError = error{ OutOfMemory, TooManyRanges };

    pub fn deinit(s: *RangeSet, gpa: std.mem.Allocator) void {
        s.items.deinit(gpa);
        s.* = .empty;
    }

    pub fn clear(s: *RangeSet) void {
        s.items.clearRetainingCapacity();
    }

    pub fn isEmpty(s: *const RangeSet) bool {
        return s.items.items.len == 0;
    }

    /// Index of the first range whose end is at or after `v`.
    fn lowerBound(s: *const RangeSet, v: u64) usize {
        var lo: usize = 0;
        var hi: usize = s.items.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (s.items.items[mid].end < v) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub fn contains(s: *const RangeSet, v: u64) bool {
        const i = s.lowerBound(v + 1);
        return i < s.items.items.len and s.items.items[i].start <= v;
    }

    /// Add [start, end). Fails, unchanged, when that would leave more than `max` pieces.
    pub fn insert(s: *RangeSet, gpa: std.mem.Allocator, start: u64, end: u64, max: usize) InsertError!void {
        if (start >= end) return;
        const list = &s.items;
        const from = s.lowerBound(start);
        var to = from;
        var merged: Range = .{ .start = start, .end = end };
        while (to < list.items.len and list.items[to].start <= end) : (to += 1) {
            merged.start = @min(merged.start, list.items[to].start);
            merged.end = @max(merged.end, list.items[to].end);
        }
        if (from == to) {
            if (list.items.len >= max) return error.TooManyRanges;
            try list.insert(gpa, from, merged);
        } else {
            list.items[from] = merged;
            const gone = to - from - 1;
            std.mem.copyForwards(Range, list.items[from + 1 ..], list.items[to..]);
            list.shrinkRetainingCapacity(list.items.len - gone);
        }
    }

    /// Remove [start, end). May split one range in two, hence the allocator.
    pub fn remove(s: *RangeSet, gpa: std.mem.Allocator, start: u64, end: u64) error{OutOfMemory}!void {
        if (start >= end) return;
        const list = &s.items;
        var i = s.lowerBound(start + 1);
        while (i < list.items.len and list.items[i].start < end) {
            const r = list.items[i];
            if (r.start < start and r.end > end) {
                try list.insert(gpa, i + 1, .{ .start = end, .end = r.end });
                list.items[i].end = start;
                return;
            }
            if (r.start < start) {
                list.items[i].end = start;
                i += 1;
            } else if (r.end > end) {
                list.items[i].start = end;
                return;
            } else {
                _ = list.orderedRemove(i);
            }
        }
    }

    pub fn first(s: *const RangeSet) ?Range {
        return if (s.isEmpty()) null else s.items.items[0];
    }

    pub fn last(s: *const RangeSet) ?Range {
        return if (s.isEmpty()) null else s.items.items[s.items.items.len - 1];
    }

    /// Drop the lowest range.
    pub fn removeFirst(s: *RangeSet) void {
        _ = s.items.orderedRemove(0);
    }
};
