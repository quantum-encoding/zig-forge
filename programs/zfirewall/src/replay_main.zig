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
        try std.Io.File.stdout().writeStreamingAll(init.io, out.written());
        bad = bad or tally.mismatches != 0;
    }
    return @intFromBool(bad);
}
