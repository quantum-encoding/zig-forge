//! Every member of every interface, used on all kinds of objects with all kinds of arguments. What
//! comes back does not matter: the page may be told no, and the browser goes on.
//!
//! `-Drounds` tries more, `-Dseed` others, and `-Dtrace` names each member before it is used, so
//! that the last name is the one that ended the program.

const std = @import("std");
const options = @import("build_options");
const bind = @import("bind.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Live = @import("tests.zig").Live;
const testing = std.testing;

var last: [120]u8 = undefined;
var last_len: usize = 0;
var seen: std.StringHashMapUnmanaged(void) = .empty;
var uses: usize = 0;

/// `mark(name, one by one)`.
fn mark(rt: *js.Runtime, c: *const js.Call) bind.Error!js.Value {
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    last_len = @min(t.s.len, last.len);
    @memcpy(last[0..last_len], t.s[0..last_len]);
    if (rt.toBoolean(c.arg(1))) {
        const g = try seen.getOrPut(std.heap.smp_allocator, t.s);
        if (!g.found_existing) g.key_ptr.* = try std.heap.smp_allocator.dupe(u8, t.s);
    } else uses += 1;
    if (options.trace) std.debug.print("{s}\n", .{t.s});
    return .undefined;
}

fn gc(rt: *js.Runtime, _: *const js.Call) bind.Error!js.Value {
    rt.heap.collect();
    return .undefined;
}

const names = blk: {
    @setEvalBranchQuota(100_000);
    var s: []const u8 = "";
    for (std.enums.values(bind.Id)) |id| s = s ++ " " ++ @tagName(id);
    break :blk s;
};

const Start = struct {
    seed: u64,
    part: usize,
    parts: usize,

    fn run(s: Start, w: *World) bind.Error!void {
        const rt = w.rt;
        try bind.putMethod(rt, rt.realm.global, .{ .name = "gc", .f = gc });
        try bind.putMethod(rt, rt.realm.global, .{ .name = "mark", .f = mark });
        const source = try std.fmt.allocPrint(w.a, "Object.defineProperty(window, 'surface', {{ value: ({s})('{s}'.trim().split(' '), {d}, {d}, {d}) }}); 0", .{ std.mem.trimEnd(u8, @embedFile("surface.js")[std.mem.find(u8, @embedFile("surface.js"), "(names").? ..], "\n"), names, s.seed, s.part, s.parts });
        defer w.a.free(source);
        _ = try js.evalScript(rt, source);
    }
};

const Piece = struct {
    random: usize,
    /// How many members there are, once all are done; null when the test itself failed.
    done: *?f64,

    fn run(p: Piece, w: *World) bind.Error!void {
        const f = try w.rt.realm.global.get(w.rt, try bind.keyOf(w.rt, "surface"));
        const r = try w.callback(f, .undefined, &.{bind.number(p.random)}) orelse return;
        p.done.* = try w.rt.toNumber(r);
    }
};

/// Counts what is held. The allocator of `std.testing` keeps a stack trace for each allocation, which
/// is too much for the millions here; freed memory is overwritten all the same.
const Counted = struct {
    held: usize = 0,

    const below = std.heap.smp_allocator;

    fn allocator(c: *Counted) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn of(ctx: *anyopaque) *Counted {
        return @ptrCast(@alignCast(ctx));
    }
    fn alloc(ctx: *anyopaque, n: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const p = below.rawAlloc(n, a, ra) orelse return null;
        of(ctx).held += n;
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        if (!below.rawResize(m, a, n, ra)) return false;
        of(ctx).held = of(ctx).held - m.len + n;
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const p = below.rawRemap(m, a, n, ra) orelse return null;
        of(ctx).held = of(ctx).held - m.len + n;
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        of(ctx).held -= m.len;
        below.rawFree(m, a, ra);
    }
};

fn page(seed: u64, part: usize, parts: usize, random: usize, stress: bool) !usize {
    var counted: Counted = .{};
    const n = try pageIn(counted.allocator(), seed, part, parts, random, stress);
    try testing.expectEqual(@as(usize, 0), counted.held);
    return n;
}

fn pageIn(gpa: std.mem.Allocator, seed: u64, part: usize, parts: usize, random: usize, stress: bool) !usize {
    const l = try Live.load(gpa, .{ .url = "http://localhost:3000/", .bytes = "<!doctype html><title>t</title><style>p { color: red } @media print { p { top: 0 } }</style><body><p id=i>text", .source = .this_computer });
    defer l.close();
    try l.finish();
    const e = l.engine;
    e.task_ms = 1e9;
    e.total_limit = null;
    e.task(Start{ .seed = seed, .part = part, .parts = parts }, Start.run);
    var left: usize = if (random > 0) 20 else 10_000;
    while (left > 0) : (left -= 1) {
        e.world.rt.heap.stress = stress;
        var done: ?f64 = null;
        e.task(Piece{ .random = random, .done = &done }, Piece.run);
        e.world.rt.heap.stress = false;
        // A page may use up what it is allowed, but not while the members are gone through.
        if (e.ended != null and random > 0) return 0;
        if (done == null) {
            std.debug.print("seed {d}, part {d}: stopped at {s}\n{s}\n", .{ seed, part, last[0..last_len], l.log.items[l.log.items.len -| 600 ..] });
            return error.TestStopped;
        }
        l.clock += 100;
        l.run();
        e.frame();
        while (l.asked.items.len > 0) try l.answer(0);
        _ = try e.view.fresh();
        if (e.ended != null and random == 0) {
            std.debug.print("seed {d}, part {d}: ended after {s}\n{s}\n", .{ seed, part, last[0..last_len], l.log.items[l.log.items.len -| 600 ..] });
            return error.TestStopped;
        }
        l.log.clearRetainingCapacity();
        if (random == 0 and done.? > 0) return @trunc(done.?);
    }
    return 0;
}

test "every member of every interface, on every kind of object, with every kind of argument" {
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| std.heap.smp_allocator.free(k.*);
        seen.deinit(std.heap.smp_allocator);
        seen = .empty;
    }
    const parts = 8;
    var members: usize = 0;
    for (0..parts) |i| {
        members = try page(options.seed +% i, i, parts, 0, false);
        if (options.trace) std.debug.print("part {d} done, {d} uses\n", .{ i, uses });
    }
    const one_by_one = uses;
    // Again in random order on each other's results, every fourth time with a collection at each allocation.
    for (0..options.rounds / 30) |i| _ = if (i % 4 == 3) try page(options.seed +% i, 0, 1, 10, true) else try page(options.seed +% i, 0, 1, 500, false);
    std.debug.print("interfaces: {d} members, {d} uses one by one, {d} at random\n", .{ members, one_by_one, uses - one_by_one });
    try testing.expect(members > 1500);
    try testing.expectEqual(members, seen.count());
}
