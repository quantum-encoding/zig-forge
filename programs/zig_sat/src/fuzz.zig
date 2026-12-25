//! fuzz SECONDS [SEED]: random lives of the solver and of MaxSat, larger formulas with every
//! answer checked, and damaged files for the parsers, on all processors. A failure prints its
//! kind and seed; `fuzz one KIND SEED` repeats it.

const std = @import("std");
const sat = @import("root.zig");
const tests = @import("tests.zig");
const Limited = @import("Limited.zig");
const guard = @import("guard");
const Kind = enum { small, large, hard, maxsat, damaged };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 4 and std.mem.eql(u8, args[1], "one"))
        return one(std.meta.stringToEnum(Kind, args[2]).?, try std.fmt.parseInt(u64, args[3], 10));
    const seconds = try std.fmt.parseInt(i64, args[1], 10);
    const first = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 0;
    const until = now(init.io) + seconds;
    var next: std.atomic.Value(u64) = .init(first);
    var bad: std.atomic.Value(u64) = .init(0);
    const threads = try init.arena.allocator().alloc(std.Thread, @max(1, (try std.Thread.getCpuCount()) / 2));
    for (threads) |*t| t.* = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, work, .{ init.io, until, &next, &bad });
    for (threads) |t| t.join();
    std.debug.print("seeds {d} to {d}, {d} failures\n", .{ first, next.load(.monotonic), bad.load(.monotonic) });
    if (bad.load(.monotonic) != 0) std.process.exit(1);
}

fn now(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_s));
}

fn work(io: std.Io, until: i64, next: *std.atomic.Value(u64), bad: *std.atomic.Value(u64)) void {
    while (now(io) < until) {
        const seed = next.fetchAdd(1, .monotonic);
        for (std.enums.values(Kind)) |k| {
            // One large formula costs as much as many small ones.
            if (k == .large and seed % 4 != 0 or k == .hard and seed % 32 != 7) continue;
            one(k, seed) catch |e| {
                std.debug.print("{s} {d}: {s}\n", .{ @tagName(k), seed, @errorName(e) });
                _ = bad.fetchAdd(1, .monotonic);
            };
        }
    }
}

fn one(kind: Kind, seed: u64) !void {
    // Now and then with an allocator that notices memory used by the wrong hands.
    var strict: std.heap.DebugAllocator(.{}) = .init;
    defer if (strict.deinit() == .leak) @panic("leak");
    const gpa = switch (seed % 32) {
        0, 16 => strict.allocator(),
        // Pages that fault lie around every allocation.
        1, 5, 8 => guard.Place.end.allocator(),
        2, 6, 24 => guard.Place.start.allocator(),
        else => std.heap.smp_allocator,
    };
    switch (kind) {
        .small => try tests.life(gpa, seed),
        .maxsat => try tests.maxsatLife(gpa, seed),
        .large => try tests.large(gpa, seed),
        .hard => try tests.hard(gpa, seed),
        .damaged => try damaged(gpa, seed),
    }
}

const seeds = [_][]const u8{
    "c a\np cnf 4 5\n1 -2 0\n3 4 -1 0\n2 0\n-3 0\n-4 -2 0\n",
    "p wcnf 3 3 10\n10 1 -2 0\n3 2 0\n4 -1 3 0\n",
    "h 1 -2 0\n3 2 0\nc x\n4 -1 3 0\n",
    "4 1 0 1 2 0\n4 d 1 2 0\n5 0 4 3 0\n",
};

fn damaged(gpa: std.mem.Allocator, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var buffer: [256]u8 = undefined;
    const from = seeds[r.uintLessThan(usize, seeds.len)];
    var len = from.len;
    @memcpy(buffer[0..len], from);
    const pieces = "0123456789 -\n\nchpdw%\x00\xff";
    for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
        const at = r.uintLessThan(usize, len);
        switch (r.uintLessThan(u8, 4)) {
            0 => buffer[at] = pieces[r.uintLessThan(usize, pieces.len)],
            1 => len = @max(1, at),
            2 => buffer[at] = r.int(u8),
            else => {
                // The digits of a number, many times.
                const n = @min(buffer.len - at, r.uintAtMost(usize, 30));
                @memset(buffer[at..][0..n], '0' + r.uintLessThan(u8, 10));
                len = @max(len, at + n);
            },
        }
    }
    const text = buffer[0..len];
    // An exact copy, so that a read beyond the end leaves the allocation.
    const copy = try gpa.dupe(u8, text);
    defer gpa.free(copy);
    {
        var in: std.Io.Reader = .fixed(copy);
        var c: sat.dimacs.Cnf = .init(&in);
        defer c.deinit(gpa);
        var s: sat.Solver = .init(gpa, .{ .memory_max = 1 << 20 });
        defer s.deinit();
        readCnf(gpa, &c, &s) catch |e| switch (e) {
            error.BadInput, error.OutOfMemory => return,
            else => return e,
        };
        _ = try s.solve(&.{}, .{ .conflicts = 100 });
    }
    {
        var in: std.Io.Reader = .fixed(copy);
        var c: sat.dimacs.Wcnf = .init(&in);
        defer c.deinit(gpa);
        while (true) _ = (c.next(gpa) catch |e| if (e == error.BadInput) break else return e) orelse break;
    }
    {
        var in: std.Io.Reader = .fixed(copy);
        var p: sat.dimacs.Lrat = .{ .input = .{ .in = &in } };
        defer p.deinit(gpa);
        // A proof can name any variable up to the limit: whoever takes it from a stranger has
        // to bound the memory or `vars`.
        var limited: Limited = .{ .child = gpa, .max = 1 << 20 };
        if (r.boolean()) p.vars = 4;
        var checker: sat.Checker = .init(limited.allocator());
        defer checker.deinit();
        const cnf = [_][]const i32{ &.{ 1, 2 }, &.{ 1, -2 }, &.{-1} };
        for (cnf, 1..) |c, id| {
            var lits: [2]sat.Lit = undefined;
            for (lits[0..c.len], c) |*l, n| l.* = sat.Lit.fromDimacs(n).?;
            try checker.addOriginal(id, lits[0..c.len]);
        }
        while (p.step(gpa, &checker) catch |e| switch (e) {
            error.BadInput, error.BadProof => false,
            else => return e,
        }) {}
    }
}

fn readCnf(gpa: std.mem.Allocator, c: *sat.dimacs.Cnf, s: *sat.Solver) !void {
    try c.header();
    while (try c.next(gpa)) |lits| try s.addClause(lits);
}
