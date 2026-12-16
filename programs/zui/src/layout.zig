//! Box layout along one axis: fixed, flex and percentage children, ported from
//! programs/zig_tui/src/layout/box.zig. Sizes are whole logical pixels and always fit: fixed and
//! percentage children take their size first (cut short when space runs out), flex children
//! share the rest by weight, and the remainder of that division goes one pixel at a time to the
//! first flex children, so with any flex child the children and the gaps fill the space exactly.

const std = @import("std");

pub const Constraint = union(enum) {
    fixed: u32,
    flex: u32,
    percent: u8,
};

pub const Direction = enum { horizontal, vertical };

/// Sizes for `cs` in `available` pixels with `spacing` between neighbours, into `out`.
pub fn distribute(cs: []const Constraint, available: u32, spacing: u32, out: []u32) void {
    @memset(out[0..cs.len], 0);
    if (cs.len == 0) return;
    const gaps = std.math.mul(u64, spacing, cs.len - 1) catch return;
    if (gaps >= available) return;
    const space: u64 = available - gaps;
    var left = space;
    var weight: u64 = 0;
    for (cs, out[0..cs.len]) |c, *o| switch (c) {
        .fixed => |f| {
            o.* = @intCast(@min(f, left));
            left -= o.*;
        },
        .percent => |p| {
            o.* = @intCast(@min(space * @min(p, 100) / 100, left));
            left -= o.*;
        },
        .flex => |w| weight += w,
    };
    if (weight == 0) return;
    const free = left;
    var given: u64 = 0;
    for (cs, out[0..cs.len]) |c, *o| if (c == .flex) {
        o.* = @intCast(free * c.flex / weight);
        given += o.*;
    };
    // The rounding remainder, a pixel each to the first flex children that take any.
    var rem = free - given;
    for (cs, out[0..cs.len]) |c, *o| {
        if (rem == 0) break;
        if (c == .flex and c.flex > 0) {
            o.* += 1;
            rem -= 1;
        }
    }
}

const testing = std.testing;

test "fixed, percent and flex share the space exactly" {
    var out: [4]u32 = undefined;
    distribute(&.{ .{ .fixed = 30 }, .{ .flex = 1 }, .{ .percent = 25 }, .{ .flex = 2 } }, 200, 4, &out);
    // 200 - 3*4 = 188 to share: fixed 30, 25% of 188 = 47, flex 111 split 1:2 = 37, 74.
    try testing.expectEqualSlices(u32, &.{ 30, 37, 47, 74 }, &out);
}

test "the flex remainder goes to the first flex children" {
    var out: [3]u32 = undefined;
    distribute(&.{ .{ .flex = 1 }, .{ .flex = 1 }, .{ .flex = 1 } }, 100, 0, &out);
    try testing.expectEqualSlices(u32, &.{ 34, 33, 33 }, &out);
}

test "over-constrained: sizes are cut short, never overflow" {
    var out: [3]u32 = undefined;
    distribute(&.{ .{ .fixed = 60 }, .{ .fixed = 60 }, .{ .flex = 1 } }, 100, 10, &out);
    try testing.expectEqualSlices(u32, &.{ 60, 20, 0 }, &out);
    distribute(&.{ .{ .fixed = 5 }, .{ .flex = 1 } }, 3, 10, &out);
    try testing.expectEqualSlices(u32, &.{ 0, 0 }, out[0..2]);
    distribute(&.{ .{ .percent = 200 }, .{ .flex = 0 } }, 50, 0, &out);
    try testing.expectEqualSlices(u32, &.{ 50, 0 }, out[0..2]);
}

test "property: children and gaps never exceed the space, and fill it when a child flexes" {
    var prng = std.Random.DefaultPrng.init(0x1a70);
    const r = prng.random();
    var cs: [8]Constraint = undefined;
    var out: [8]u32 = undefined;
    for (0..5000) |_| {
        const n = r.intRangeAtMost(usize, 1, cs.len);
        var flexes = false;
        for (cs[0..n]) |*c| c.* = switch (r.uintLessThan(u8, 3)) {
            0 => .{ .fixed = r.uintAtMost(u32, 300) },
            1 => blk: {
                const w = r.uintAtMost(u32, 5);
                flexes = flexes or w > 0;
                break :blk .{ .flex = w };
            },
            else => .{ .percent = r.uintAtMost(u8, 120) },
        };
        const avail = r.uintAtMost(u32, 2000);
        const spacing = r.uintAtMost(u32, 20);
        distribute(cs[0..n], avail, spacing, out[0..n]);
        const gaps = spacing * @as(u32, @intCast(n - 1));
        var sum: u64 = 0;
        for (out[0..n]) |v| sum += v;
        if (gaps >= avail) {
            try testing.expectEqual(@as(u64, 0), sum);
            continue;
        }
        try testing.expect(sum <= avail - gaps);
        var rigid: u64 = 0;
        for (cs[0..n]) |c| rigid += switch (c) {
            .fixed => |f| f,
            .percent => |p| @as(u64, avail - gaps) * @min(p, 100) / 100,
            .flex => 0,
        };
        if (flexes and rigid <= avail - gaps) try testing.expectEqual(@as(u64, avail - gaps), sum);
        // Flex shares are within a pixel of their exact proportion.
        if (flexes and rigid <= avail - gaps) {
            var weight: u64 = 0;
            for (cs[0..n]) |c| if (c == .flex) {
                weight += c.flex;
            };
            const free = avail - gaps - rigid;
            for (cs[0..n], out[0..n]) |c, v| if (c == .flex) {
                const exact = @as(f64, @floatFromInt(free)) * @as(f64, @floatFromInt(c.flex)) / @as(f64, @floatFromInt(weight));
                try testing.expect(@abs(@as(f64, @floatFromInt(v)) - exact) < 1.0 + 1e-9);
            };
        }
    }
}
