//! zig build soak -Doptimize=ReleaseSafe -- [seconds] [seed]
//!
//! Mutated conversations against the server and the client on four threads until the time is
//! up; a panic or a broken bound ends it. It needs no corpus directory, so it also runs where
//! `zig build test --fuzz` cannot.

const std = @import("std");
const hostile = @import("hostile.zig");
const Io = std.Io;

const batch = 2000;
var stop: std.atomic.Value(bool) = .init(false);
var done: std.atomic.Value(u64) = .init(0);
var failed: std.atomic.Value(bool) = .init(false);

fn work(seed: u64, k: u64) void {
    var i: u64 = k;
    while (!stop.load(.monotonic)) : (i += 4) {
        hostile.run(std.heap.smp_allocator, seed +% i, if (i / 4 % 2 == 0) .server else .client, batch) catch |e| {
            std.debug.print("seed {d}: {t}\n", .{ seed +% i, e });
            failed.store(true, .monotonic);
            return;
        };
        _ = done.fetchAdd(batch, .monotonic);
    }
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = if (args.len > 1) try std.fmt.parseInt(i64, args[1], 10) else 30;
    const seed = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 1;
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, k| t.* = try std.Thread.spawn(.{}, work, .{ seed, k });
    try init.io.sleep(.fromSeconds(seconds), .awake);
    stop.store(true, .monotonic);
    for (threads) |t| t.join();
    std.debug.print("{d} conversations in {d} s from seed {d}\n", .{ done.load(.monotonic), seconds, seed });
    return @intFromBool(failed.load(.monotonic));
}
