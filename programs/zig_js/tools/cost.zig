//! How long can a script hold the processor for a given instruction budget?
//!
//! Usage: zig-js-cost <file of one-line scripts> [budget] [prefix of the lines to run]
//!
//! Prints wall-clock milliseconds, the budget used and the outcome per script. A script whose
//! time is out of line with the budget it used has found work that is not charged.
const std = @import("std");
const js = @import("zig_js");

fn run(init: std.process.Init) void {
    work(init) catch |e| std.debug.panic("cost: {t}", .{e});
}

pub fn main(init: std.process.Init) !void {
    const t = try std.Thread.spawn(.{ .stack_size = 16 << 20 }, run, .{init});
    t.join();
}

fn work(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const budget = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 10_000_000;
    const only: []const u8 = if (args.len > 3) args[3] else "";
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 20));
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "//") or !std.mem.startsWith(u8, line, only)) continue;
        const start = std.Io.Clock.awake.now(init.io).toMilliseconds();
        const rt = try js.Runtime.create(std.heap.smp_allocator, .{ .memory_limit = 64 << 20, .instruction_limit = budget, .native_stack = 1 << 20 });
        rt.enter();
        const how: []const u8 = if (js.evalScript(rt, line)) |_| "ok" else |e| @errorName(e);
        rt.runJobs() catch {};
        const used = budget - rt.fuel - (rt.fuel_left orelse 0);
        const collections = rt.heap.collections;
        rt.leave();
        rt.destroy();
        const ms = std.Io.Clock.awake.now(init.io).toMilliseconds() - start;
        std.debug.print("{d:>7} ms {d:>9} units {d:>6} gc  {s:<12} {s}\n", .{ ms, used, collections, how, line[0..@min(line.len, 110)] });
    }
}
