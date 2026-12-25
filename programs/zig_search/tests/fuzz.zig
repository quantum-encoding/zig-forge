//! `zig build fuzz -- SECONDS [SEED]`
const std = @import("std");
const hostile = @import("hostile.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = if (args.len > 1) try std.fmt.parseInt(u32, args[1], 10) else 10;
    var seed = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 1 << 32;
    const records = try hostile.sample(init.arena.allocator());
    const file = try hostile.sampleFile(init.arena.allocator(), records);
    const from = std.Io.Clock.awake.now(init.io).nanoseconds;
    var rounds: u64 = 0;
    var slowest: i96 = 0;
    var last = from;
    while (last - from < @as(i96, seconds) * std.time.ns_per_s) : (seed += 1) {
        errdefer std.debug.print("seed {d}\n", .{seed});
        if (seed % 2 == 0) try hostile.round(seed, records) else try hostile.fileRound(seed, file);
        const now = std.Io.Clock.awake.now(init.io).nanoseconds;
        slowest = @max(slowest, now - last);
        last = now;
        rounds += 1;
        if (rounds % 5000 == 0) std.debug.print("{d} rounds, seed {d}\n", .{ rounds, seed });
    }
    std.debug.print("{d} rounds, clean, slowest {d} ms\n", .{ rounds, @divFloor(slowest, std.time.ns_per_ms) });
}
