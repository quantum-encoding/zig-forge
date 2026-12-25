//! `zig build fuzz`, then `zig-out/bin/zfsck-fuzz FIRST COUNT`: hostile cases from seed FIRST on, over every fixture.

const std = @import("std");
const hostile = @import("hostile.zig");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const count = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 1000;
    var failures: u64 = 0;
    var stats: hostile.Stats = .{};
    inline for (hostile.names ++ hostile.journal_names) |name| {
        const clean = try hostile.image(init.gpa, name);
        defer init.gpa.free(clean);
        for (first..first + count) |seed| hostile.case(init.gpa, &stats, name, clean, seed) catch {
            failures += 1;
        };
    }
    std.debug.print("seeds {d}..{d} x {d} images: {d} failures; {d} repaired ({d} problems), {d} undamaged, {d} refused, {d} without room to repair\n", .{
        first, first + count, hostile.names.len + hostile.journal_names.len, failures, stats.repaired, stats.problems, stats.clean, stats.refused, stats.no_room,
    });
    return @intFromBool(failures != 0);
}
