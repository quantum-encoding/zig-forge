// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! How long to wait before a request is sent again.

/// 1 s before the second attempt, twice as long before each further one, a minute at most.
/// `attempt` counts from 1, the first that is a repetition.
pub fn delayMs(attempt: u32) u64 {
    return @min(@as(u64, 1000) << @intCast(@min(attempt -| 1, 6)), 60_000);
}

test "the wait grows to a minute" {
    const std = @import("std");
    for ([_][2]u64{ .{ 1, 1000 }, .{ 2, 2000 }, .{ 6, 32_000 }, .{ 7, 60_000 }, .{ 70, 60_000 }, .{ 4294967295, 60_000 } }) |c|
        try std.testing.expectEqual(c[1], delayMs(@intCast(c[0])));
}
