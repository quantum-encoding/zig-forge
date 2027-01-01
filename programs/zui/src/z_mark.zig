//! The Zigix Z, in a box of 800 by 742: two hooks, and between them a slanted frame.
//! Only data, so that a program without a canvas can draw it too.

pub const Point = [2]f32;

pub const box: Point = .{ 800, 742 };
pub const shape = [_][]const Point{
    &.{ .{ 0, 0 }, .{ 453, 0 }, .{ 413, 61 }, .{ 111, 61 }, .{ 171, 158 }, .{ 338, 158 }, .{ 299, 221 }, .{ 137, 221 } },
    &.{ .{ 528, 0 }, .{ 800, 0 }, .{ 272, 742 }, .{ 0, 742 } },
    // Round the other way: the hole.
    &.{ .{ 561, 61 }, .{ 115, 681 }, .{ 240, 681 }, .{ 685, 61 } },
    &.{ .{ 502, 521 }, .{ 666, 521 }, .{ 800, 742 }, .{ 348, 742 }, .{ 388, 681 }, .{ 693, 681 }, .{ 634, 584 }, .{ 462, 584 } },
};
