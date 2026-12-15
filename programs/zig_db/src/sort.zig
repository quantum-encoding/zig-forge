//! Heapsort: in place, O(n log n), and a few hundred bytes of code per instantiation
//! (std.mem.sort's block sort is the largest thing in the library otherwise).

const std = @import("std");

pub fn heapSort(comptime T: type, items: []T, ctx: anytype, comptime lessThan: fn (@TypeOf(ctx), T, T) bool) void {
    const n = items.len;
    if (n < 2) return;
    var start = n / 2;
    while (start > 0) {
        start -= 1;
        siftDown(T, items, start, n, ctx, lessThan);
    }
    var end = n;
    while (end > 1) {
        end -= 1;
        std.mem.swap(T, &items[0], &items[end]);
        siftDown(T, items, 0, end, ctx, lessThan);
    }
}

fn siftDown(comptime T: type, items: []T, root_in: usize, n: usize, ctx: anytype, comptime lessThan: fn (@TypeOf(ctx), T, T) bool) void {
    var root = root_in;
    while (true) {
        var child = 2 * root + 1;
        if (child >= n) return;
        if (child + 1 < n and lessThan(ctx, items[child], items[child + 1])) child += 1;
        if (!lessThan(ctx, items[root], items[child])) return;
        std.mem.swap(T, &items[root], &items[child]);
        root = child;
    }
}

fn u64Less(_: void, a: u64, b: u64) bool {
    return a < b;
}

pub fn sortU64(items: []u64) void {
    heapSort(u64, items, {}, u64Less);
}

test "sort: heapsort orders every permutation-ish input" {
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    var buf: [300]u64 = undefined;
    var len: usize = 1;
    while (len < buf.len) : (len += 37) {
        for (buf[0..len]) |*x| x.* = r.uintLessThan(u64, 50);
        sortU64(buf[0..len]);
        for (1..len) |i| try std.testing.expect(buf[i - 1] <= buf[i]);
    }
}
