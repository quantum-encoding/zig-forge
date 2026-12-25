//! Which variable to decide next: the one with the highest score, or the one that was
//! needed last.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Var = @import("types.zig").Var;

/// VSIDS: a binary heap on scores that grow with every conflict a variable takes part in.
pub const Scores = struct {
    heap: std.ArrayList(Var) = .empty,
    /// Where in the heap a variable is.
    at: std.ArrayList(u32) = .empty,
    score: std.ArrayList(f64) = .empty,
    step: f64 = 1,

    const absent = std.math.maxInt(u32);
    const decay = 0.95;

    pub fn deinit(s: *Scores, gpa: Allocator) void {
        s.heap.deinit(gpa);
        s.at.deinit(gpa);
        s.score.deinit(gpa);
        s.* = undefined;
    }

    pub fn reserve(s: *Scores, gpa: Allocator, n: usize) Allocator.Error!void {
        try s.heap.ensureTotalCapacity(gpa, n);
        try s.at.ensureTotalCapacity(gpa, n);
        try s.score.ensureTotalCapacity(gpa, n);
    }

    /// Room must have been reserved.
    pub fn add(s: *Scores, v: Var) void {
        std.debug.assert(v == s.at.items.len);
        // zig-lens-ignore: ASSUME-CAPACITY the caller reserved
        s.at.appendAssumeCapacity(absent);
        // zig-lens-ignore: ASSUME-CAPACITY the caller reserved
        s.score.appendAssumeCapacity(0);
        s.insert(v);
    }

    /// Of two with the same score, the lower number first.
    fn before(s: *const Scores, a: Var, b: Var) bool {
        const x = s.score.items[a];
        const y = s.score.items[b];
        return x > y or (x == y and a < b);
    }

    pub fn insert(s: *Scores, v: Var) void {
        if (s.at.items[v] != absent) return;
        // zig-lens-ignore: ASSUME-CAPACITY the caller reserved
        s.heap.appendAssumeCapacity(v);
        s.up(s.heap.items.len - 1);
    }

    pub fn first(s: *const Scores) ?Var {
        return if (s.heap.items.len == 0) null else s.heap.items[0];
    }

    pub fn pop(s: *Scores) void {
        const h = s.heap.items;
        s.at.items[h[0]] = absent;
        const last = s.heap.pop().?;
        if (s.heap.items.len == 0) return;
        h[0] = last;
        s.down(0);
    }

    pub fn bump(s: *Scores, v: Var) void {
        s.score.items[v] += s.step;
        if (s.score.items[v] > 1e150) {
            for (s.score.items) |*x| x.* *= 1e-150;
            s.step *= 1e-150;
        }
        // Scaling can make small scores equal, which changes no order but the one by number.
        if (s.at.items[v] != absent) s.up(s.at.items[v]);
    }

    pub fn age(s: *Scores) void {
        s.step /= decay;
    }

    fn up(s: *Scores, from: usize) void {
        const h = s.heap.items;
        const v = h[from];
        var i = from;
        while (i > 0) {
            const parent = (i - 1) / 2;
            if (!s.before(v, h[parent])) break;
            h[i] = h[parent];
            s.at.items[h[i]] = @intCast(i);
            i = parent;
        }
        h[i] = v;
        s.at.items[v] = @intCast(i);
    }

    fn down(s: *Scores, from: usize) void {
        const h = s.heap.items;
        const v = h[from];
        var i = from;
        while (true) {
            var child = 2 * i + 1;
            if (child >= h.len) break;
            if (child + 1 < h.len and s.before(h[child + 1], h[child])) child += 1;
            if (!s.before(h[child], v)) break;
            h[i] = h[child];
            s.at.items[h[i]] = @intCast(i);
            i = child;
        }
        h[i] = v;
        s.at.items[v] = @intCast(i);
    }
};

/// VMTF: a list in which every variable of a conflict moves to the end.
pub const Queue = struct {
    links: std.ArrayList(Link) = .empty,
    last: u32 = none,
    first: u32 = none,
    /// Everything after this one has a value.
    search: u32 = none,
    clock: u64 = 0,

    pub const none = std.math.maxInt(u32);
    const Link = struct { prev: u32 = none, next: u32 = none, stamp: u64 = 0 };

    pub fn deinit(q: *Queue, gpa: Allocator) void {
        q.links.deinit(gpa);
        q.* = undefined;
    }

    pub fn reserve(q: *Queue, gpa: Allocator, n: usize) Allocator.Error!void {
        try q.links.ensureTotalCapacity(gpa, n);
    }

    pub fn add(q: *Queue, v: Var) void {
        std.debug.assert(v == q.links.items.len);
        // zig-lens-ignore: ASSUME-CAPACITY the caller reserved
        q.links.appendAssumeCapacity(.{});
        q.append(v);
    }

    /// `v` must have no value.
    pub fn append(q: *Queue, v: Var) void {
        q.link(v);
        q.search = v;
    }

    fn link(q: *Queue, v: Var) void {
        q.clock += 1;
        q.links.items[v] = .{ .prev = q.last, .stamp = q.clock };
        if (q.last == none) q.first = v else q.links.items[q.last].next = v;
        q.last = v;
    }

    pub fn remove(q: *Queue, v: Var) void {
        const l = q.links.items[v];
        if (l.prev == none) q.first = l.next else q.links.items[l.prev].next = l.next;
        if (l.next == none) q.last = l.prev else q.links.items[l.next].prev = l.prev;
        if (q.search == v) q.search = if (l.prev != none) l.prev else l.next;
    }

    pub fn bump(q: *Queue, v: Var, has_value: bool) void {
        if (q.last == v) return;
        q.remove(v);
        q.link(v);
        if (!has_value) q.search = v;
    }

    pub fn stamp(q: *const Queue, v: Var) u64 {
        return q.links.items[v].stamp;
    }

    /// `v` lost its value.
    pub fn freed(q: *Queue, v: Var) void {
        if (q.search == none or q.stamp(v) > q.stamp(@intCast(q.search))) q.search = v;
    }
};

test "scores keep their order over any number of conflicts" {
    const gpa = std.testing.allocator;
    var s: Scores = .{};
    defer s.deinit(gpa);
    try s.reserve(gpa, 3);
    for (0..3) |v| s.add(@intCast(v));
    for (0..50_000) |i| {
        s.bump(@intCast(i % 3));
        s.age();
    }
    try std.testing.expect(std.math.isFinite(s.step));
    // The latest one bumped has the highest score.
    for ([_]Var{ 1, 0, 2 }) |v| {
        try std.testing.expectEqual(v, s.first().?);
        s.pop();
    }
    try std.testing.expectEqual(null, s.first());
}
