//! `zfsimg-fuzz FIRST COUNT`: hostile cases from seed FIRST on.

const std = @import("std");
const hostile = @import("fat_hostile");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const count = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 10000;
    var failures: u64 = 0;
    var stats: hostile.Stats = .{};
    for (0..hostile.kinds.len) |k| {
        const clean = try hostile.image(init.gpa, k);
        defer init.gpa.free(clean);
        for (first..first + count) |seed| hostile.case(init.gpa, clean, seed, &stats) catch |e| {
            std.debug.print("{s}\n", .{@errorName(e)});
            failures += 1;
        };
    }
    std.debug.print("{d} failures; {any}\n", .{ failures, stats });
    return @intFromBool(failures != 0);
}
