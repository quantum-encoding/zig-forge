//! A limit for sizes that an image claims. They can be anything up to 2^64 - 1, so they are
//! taken from what is left and never added up.

const std = @import("std");

pub const Budget = struct {
    left: u64,

    pub fn take(b: *Budget, size: u64) error{TooMuch}!void {
        if (size > b.left) return error.TooMuch;
        b.left -= size;
    }
};

test "sizes that an image claims are not added up" {
    const max = std.math.maxInt(u64);
    var b: Budget = .{ .left = 100 };
    try b.take(5);
    try std.testing.expectError(error.TooMuch, b.take(max));
    try std.testing.expectError(error.TooMuch, b.take(max - 4));
    try std.testing.expectError(error.TooMuch, b.take(96));
    try b.take(95);
    try b.take(0);
    try std.testing.expectError(error.TooMuch, b.take(1));
    var all: Budget = .{ .left = max };
    try all.take(max);
    try std.testing.expectError(error.TooMuch, all.take(1));
}
