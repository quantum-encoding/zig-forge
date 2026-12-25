//! Shared by the crash tests: write a log on a recording disk, cut the power, recover, check.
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

pub const Run = struct {
    disk: SimDisk,
    lens: std.ArrayList(usize) = .empty,
    /// synced[k] = entries known durable once ops[0..k] have happened.
    synced: std.ArrayList(struct { op: usize, entries: u64 }) = .empty,

    pub fn durable(r: *const Run, n: usize) u64 {
        var best: u64 = 0;
        for (r.synced.items) |s| if (s.op <= n) {
            best = s.entries;
        };
        return best;
    }
};

/// A log written for a while, with syncs, padding, rotation and removal of old segments.
pub fn writeRun(arena: std.mem.Allocator, entries: usize, seed: u64, lens_max: usize) !*Run {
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
pub fn recoverAndCheck(run: *const Run, disk: *SimDisk, l: *zlog.Log, durable: u64, in_order: bool) !void {
    var lens: [256]usize = undefined;
    @memcpy(lens[0..run.lens.items.len], run.lens.items);
    const before = try readBack(disk, run.lens.items);
    try l.open(disk.storage(), small, boot, 2);
    const after = try readBack(disk, run.lens.items);
    if (durable > 0) try testing.expect(after.last >= durable and after.hole > durable);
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
