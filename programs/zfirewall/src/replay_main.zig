//! Development tool: `replay FILE.vec`, for corpora too large to check in.

const std = @import("std");
const replay = @import("replay.zig");

var mem: replay.Mem = undefined;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var bad = false;
    for (args[1..]) |path| {
        const text = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.arena.allocator(), .limited(1 << 30));
        var out: std.Io.Writer.Allocating = .init(init.gpa);
        defer out.deinit();
        const tally = replay.run(text, &mem, &out.writer) catch |e| fail: {
            try out.writer.print("{s}: {t}\n", .{ path, e });
            break :fail replay.Tally{ .mismatches = 1 };
        };
        try out.writer.print("{s}: {d} cases, {d} packets: {d} accepted, {d} dropped ({d} on purpose), {d} fragments held, {d} mismatches\n", .{
            path, tally.cases, tally.packets, tally.accepts, tally.drops, tally.stricter, tally.held, tally.mismatches,
        });
        for (replay.only_here, 0..) |n, i| if (n != 0) try out.writer.print("  {t}: {d}\n", .{ @as(@import("types.zig").Reason, @enumFromInt(i)), n });
        if (replay.only_there != 0) try out.writer.print("  SYN or RST only the kernel refuses: {d}\n", .{replay.only_there});
        replay.only_here = @splat(0);
        replay.only_there = 0;
        try std.Io.File.stdout().writeStreamingAll(init.io, out.written());
        bad = bad or tally.mismatches != 0;
    }
    return @intFromBool(bad);
}
