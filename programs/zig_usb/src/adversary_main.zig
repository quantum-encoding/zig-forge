//! `zig build adversary -- SECONDS [FIRST_SEED]`: hostile devices on the second controller model,
//! one life per seed, until the time is up. Prints the seed before each life goes wrong.

const std = @import("std");
const adversary = @import("testing/adversary.zig");

var seed: u64 = 0;

pub const panic = std.debug.FullPanic(struct {
    fn f(msg: []const u8, at: ?usize) noreturn {
        std.debug.print("seed {d}: ", .{seed});
        std.debug.defaultPanic(msg, at);
    }
}.f);

fn seconds() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @intCast(ts.sec);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const limit = if (args.len > 1) try std.fmt.parseInt(i64, args[1], 10) else 50;
    if (args.len > 2) seed = try std.fmt.parseInt(u64, args[2], 10);
    const lives = if (args.len > 3) try std.fmt.parseInt(u64, args[3], 10) else std.math.maxInt(u64);
    const end = seconds() + limit;
    var t: adversary.Totals = .{};
    while (seconds() < end and t.worlds < lives) : (seed += 1) {
        var gpa: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
        try adversary.life(gpa.allocator(), seed, &t);
        if (gpa.deinit() == .leak) std.debug.panic("memory leaked", .{});
    }
    std.debug.print("{any}\n", .{t});
}
