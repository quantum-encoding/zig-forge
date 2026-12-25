const std = @import("std");
const zlog = @import("zlog");
const sim = @import("sim_disk.zig");
const crash = @import("crash_support.zig");
const testing = std.testing;
const writeRun = crash.writeRun;
const recoverAndCheck = crash.recoverAndCheck;

test "crash: a cut at every operation and every byte of every write loses only what was not synced" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const run = try writeRun(arena_state.allocator(), 40, 7, 600);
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
    try testing.expect(cuts > 6_000);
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
