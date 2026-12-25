const std = @import("std");
const zlog = @import("zlog");
const sim = @import("sim_disk.zig");
const support = @import("test_support.zig");
const entry = zlog.entry;
const format = zlog.format;
const SimDisk = sim.SimDisk;
const testing = std.testing;
const boot = support.boot;
const small = support.small;
const makeEntry = support.makeEntry;
const readBack = support.readBack;
const Counts = support.Counts;
const verify = support.verify;

const Run = struct {
    disk: SimDisk,
    lens: std.ArrayList(usize) = .empty,
    /// synced[k] = entries known durable once ops[0..k] have happened.
    synced: std.ArrayList(struct { op: usize, entries: u64 }) = .empty,

    fn durable(r: *const Run, n: usize) u64 {
        var best: u64 = 0;
        for (r.synced.items) |s| if (s.op <= n) {
            best = s.entries;
        };
        return best;
    }
};

/// A log written for a while, with syncs, padding, rotation and removal of old segments.
fn writeRun(arena: std.mem.Allocator, entries: usize, seed: u64, lens_max: usize) !*Run {
    const run = try arena.create(Run);
    run.* = .{ .disk = .{ .arena = arena } };
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    const l = try arena.create(zlog.Log);
    try l.open(run.disk.storage(), small, boot, 1);
    var buf: [entry.max_len]u8 = undefined;
    for (1..entries + 1) |n| {
        const len = if (rng.uintLessThan(u8, 4) == 0) rng.uintLessThan(usize, lens_max) else rng.uintLessThan(usize, 200);
        try run.lens.append(arena, len);
        try testing.expectEqual(n, try l.append(makeEntry(&buf, n, len), 1));
        if (rng.uintLessThan(u8, 5) == 0) {
            try l.sync();
            try run.synced.append(arena, .{ .op = run.disk.ops.items.len, .entries = n });
        }
    }
    return run;
}

/// Open the log after a cut, check it, append to it, and check it again.
fn recoverAndCheck(run: *const Run, disk: *SimDisk, l: *zlog.Log, durable: u64, in_order: bool) !void {
    var lens: [256]usize = undefined;
    @memcpy(lens[0..run.lens.items.len], run.lens.items);
    const before = try readBack(disk, run.lens.items);
    try l.open(disk.storage(), small, boot, 2);
    const after = try readBack(disk, run.lens.items);
    if (after.count > 0 or durable > 0) try testing.expect(after.last >= durable);
    // Recovery itself loses nothing that was readable, except old segments for room.
    try testing.expectEqual(before.last, after.last);
    if (in_order) try testing.expectEqual(0, after.gaps);

    var buf: [entry.max_len]u8 = undefined;
    var n = after.last;
    for (0..3) |_| {
        n += 1;
        lens[n - 1] = 40;
        _ = try l.append(makeEntry(&buf, n, 40), 2);
    }
    try l.sync();
    const more = try readBack(disk, lens[0..n]);
    try testing.expectEqual(n, more.last);
    var c: Counts = .{};
    const rep = try verify(disk, &c, null);
    try testing.expectEqual(0, c.other);
    try testing.expectEqual(0, rep.unfinished);
    if (in_order) try testing.expectEqual(Counts{}, c);
}

test "crash: a cut at every operation and every byte of every write loses only what was not synced" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const run = try writeRun(arena_state.allocator(), 60, 7, 2000);
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const l = try testing.allocator.create(zlog.Log);
    defer testing.allocator.destroy(l);
    const ops = run.disk.ops.items;
    var cuts: usize = 0;
    for (0..ops.len + 1) |n| {
        const bytes = if (n < ops.len and ops[n] == .write) ops[n].write.bytes.len else 1;
        for (0..bytes) |b| {
            _ = scratch.reset(.retain_capacity);
            var disk = sim.cutInOrder(scratch.allocator(), ops, n, b);
            try recoverAndCheck(run, &disk, l, run.durable(n), true);
            cuts += 1;
        }
    }
    try testing.expect(cuts > 15_000);
}

test "crash: rotation and removal of old segments, cut at every operation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const run = try writeRun(arena_state.allocator(), 220, 11, 32_000);
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const l = try testing.allocator.create(zlog.Log);
    defer testing.allocator.destroy(l);
    const ops = run.disk.ops.items;
    var removes: usize = 0;
    for (ops) |op| removes += @intFromBool(op == .remove);
    try testing.expect(removes >= 3);
    for (0..ops.len + 1) |n| {
        const len = if (n < ops.len and ops[n] == .write) ops[n].write.bytes.len else 0;
        for ([_]usize{ 0, 1, 7, 8, 55, 56, 57, len / 2, len -| 1 }) |b| {
            _ = scratch.reset(.retain_capacity);
            var disk = sim.cutInOrder(scratch.allocator(), ops, n, b);
            try recoverAndCheck(run, &disk, l, run.durable(n), true);
        }
    }
}

test "crash: unsynced sectors lost, zeroed or replaced by noise in any combination" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const l = try testing.allocator.create(zlog.Log);
    defer testing.allocator.destroy(l);
    var prng = std.Random.DefaultPrng.init(99);
    for (0..3) |round| {
        const run = try writeRun(arena_state.allocator(), 100, 20 + round, if (round == 0) 32_000 else 3000);
        const ops = run.disk.ops.items;
        for (0..ops.len + 1) |n| for (0..12) |_| {
            _ = scratch.reset(.retain_capacity);
            var disk = sim.cutUnsynced(scratch.allocator(), ops, n, prng.random());
            try recoverAndCheck(run, &disk, l, run.durable(n), false);
        };
    }
}

test "crash: a second cut during recovery" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const run = try writeRun(arena_state.allocator(), 100, 31, 20_000);
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const l = try testing.allocator.create(zlog.Log);
    defer testing.allocator.destroy(l);
    const ops = run.disk.ops.items;
    for (0..ops.len + 1) |n| {
        const len = if (n < ops.len and ops[n] == .write) ops[n].write.bytes.len else 0;
        for ([_]usize{ 0, len / 2 }) |b| {
            _ = scratch.reset(.retain_capacity);
            const a = scratch.allocator();
            var first = sim.cutInOrder(a, ops, n, b);
            const start = first.copy(a);
            first.ops = .empty;
            try l.open(first.storage(), small, boot, 2);
            for (0..first.ops.items.len) |k| for ([_]usize{ 0, 60 }) |kb| {
                var again = start.copy(a);
                for (first.ops.items[0..k]) |op| again.apply(op);
                if (first.ops.items[k] == .write) {
                    var w = first.ops.items[k];
                    w.write.bytes = w.write.bytes[0..@min(kb, w.write.bytes.len)];
                    again.apply(w);
                }
                try recoverAndCheck(run, &again, l, run.durable(n), true);
            };
        }
    }
}
