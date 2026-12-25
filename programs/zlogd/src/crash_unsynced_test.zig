const std = @import("std");
const zlog = @import("zlog");
const sim = @import("sim_disk.zig");
const support = @import("test_support.zig");
const crash = @import("crash_support.zig");
const testing = std.testing;
const writeRun = crash.writeRun;
const recoverAndCheck = crash.recoverAndCheck;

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
            // A segment's header is durable before its first entry is written.
            for (disk.files.values()) |f| if (f.items.len > zlog.format.header_len) {
                _ = try zlog.format.decodeHeader(f.items[0..zlog.format.header_len]);
            };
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
            try l.open(first.storage(), support.small, support.boot, 2);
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
