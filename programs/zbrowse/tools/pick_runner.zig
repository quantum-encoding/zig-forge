//! Runs the tests whose name contains one of the arguments, or all: `zig build pick -- <text>…`.
//! One binary serves every choice, where `-Dfilter` builds one for each.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

pub fn main(init: std.process.Init.Minimal) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const wanted = (try init.args.toSlice(arena.allocator()))[1..];
    var ran: usize = 0;
    var bad: usize = 0;
    for (builtin.test_functions) |t| {
        const chosen = wanted.len == 0 or for (wanted) |x| {
            if (std.mem.indexOf(u8, t.name, x) != null) break true;
        } else false;
        if (!chosen) continue;
        ran += 1;
        testing.allocator_instance = .init(std.heap.page_allocator, .{ .canary = 0xc3a701ba, .check_write_after_free = true });
        testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.args), .environ = init.environ });
        testing.environ = init.environ;
        std.debug.print("{s} ... ", .{t.name});
        const failed = if (t.func()) |_| false else |e| e != error.SkipZigTest and blk: {
            std.debug.print("{t}\n", .{e});
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            break :blk true;
        };
        testing.io_instance.deinit();
        const leaks = testing.allocator_instance.deinit();
        if (leaks != 0) std.debug.print("leaked memory, ", .{});
        if (failed or leaks != 0) bad += 1;
        std.debug.print("{s}\n", .{if (failed or leaks != 0) "FAILED" else "ok"});
    }
    std.debug.print("{d} run, {d} failed\n", .{ ran, bad });
    // A choice that fits nothing is a mistake in the choice.
    if (bad > 0 or ran == 0) std.process.exit(1);
}
