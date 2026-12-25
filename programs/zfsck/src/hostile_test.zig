//! A few hostile seeds on every test run, one program per fixture; `zig build fuzz` does many.

const std = @import("std");
const hostile = @import("hostile.zig");
const testing = std.testing;
const gpa = testing.allocator;
const fixture = @import("options").fixture;

test "random damage: no crash, the image untouched, and repair in memory ends clean" {
    var failures: usize = 0;
    var stats: hostile.Stats = .{};
    const clean = try hostile.image(gpa, fixture);
    defer gpa.free(clean);
    for (0..30) |seed| hostile.case(gpa, &stats, fixture, clean, seed) catch {
        failures += 1;
    };
    try testing.expectEqual(0, failures);
    // Most cases must really be damaged, or the test says nothing.
    try testing.expect(stats.repaired > 15);
}
