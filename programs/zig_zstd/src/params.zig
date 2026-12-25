//! What a level means.

const std = @import("std");
const tables = @import("tables.zig");

pub const Strategy = enum { fast, double, greedy, lazy, lazy2, tree, optimal, ultra, ultra2 };

pub const Params = struct {
    /// The logarithms of sizes: how far back matches go, and entries of the tables.
    window: u5,
    chain: u5,
    hash: u5,
    /// Of the number of candidates looked at.
    search: u5,
    /// Of a match.
    min: u4,
    /// A match of this length is taken without looking further; for `fast` the step.
    target: u16,
    strategy: Strategy,

    pub const level_min = -131072;
    pub const level_max = 22;
    pub const level_default = 3;

    /// These are the numbers of zstd 1.5, lib/compress/clevels.h, so that a level asks
    /// for as much memory and about as much work as there.
    const levels = [23]Params{
        .{ .window = 19, .chain = 12, .hash = 13, .search = 1, .min = 6, .target = 1, .strategy = .fast },
        .{ .window = 19, .chain = 13, .hash = 14, .search = 1, .min = 7, .target = 0, .strategy = .fast },
        .{ .window = 20, .chain = 15, .hash = 16, .search = 1, .min = 6, .target = 0, .strategy = .fast },
        .{ .window = 21, .chain = 16, .hash = 17, .search = 1, .min = 5, .target = 0, .strategy = .double },
        .{ .window = 21, .chain = 18, .hash = 18, .search = 1, .min = 5, .target = 0, .strategy = .double },
        .{ .window = 21, .chain = 18, .hash = 19, .search = 3, .min = 5, .target = 2, .strategy = .greedy },
        .{ .window = 21, .chain = 18, .hash = 19, .search = 3, .min = 5, .target = 4, .strategy = .lazy },
        .{ .window = 21, .chain = 19, .hash = 20, .search = 4, .min = 5, .target = 8, .strategy = .lazy },
        .{ .window = 21, .chain = 19, .hash = 20, .search = 4, .min = 5, .target = 16, .strategy = .lazy2 },
        .{ .window = 22, .chain = 20, .hash = 21, .search = 4, .min = 5, .target = 16, .strategy = .lazy2 },
        .{ .window = 22, .chain = 21, .hash = 22, .search = 5, .min = 5, .target = 16, .strategy = .lazy2 },
        .{ .window = 22, .chain = 21, .hash = 22, .search = 6, .min = 5, .target = 16, .strategy = .lazy2 },
        .{ .window = 22, .chain = 22, .hash = 23, .search = 6, .min = 5, .target = 32, .strategy = .lazy2 },
        .{ .window = 22, .chain = 22, .hash = 22, .search = 4, .min = 5, .target = 32, .strategy = .tree },
        .{ .window = 22, .chain = 22, .hash = 23, .search = 5, .min = 5, .target = 32, .strategy = .tree },
        .{ .window = 22, .chain = 23, .hash = 23, .search = 6, .min = 5, .target = 32, .strategy = .tree },
        .{ .window = 22, .chain = 22, .hash = 22, .search = 5, .min = 5, .target = 48, .strategy = .optimal },
        .{ .window = 23, .chain = 23, .hash = 22, .search = 5, .min = 4, .target = 64, .strategy = .optimal },
        .{ .window = 23, .chain = 23, .hash = 22, .search = 6, .min = 3, .target = 64, .strategy = .ultra },
        .{ .window = 23, .chain = 24, .hash = 22, .search = 7, .min = 3, .target = 256, .strategy = .ultra2 },
        .{ .window = 25, .chain = 25, .hash = 23, .search = 7, .min = 3, .target = 256, .strategy = .ultra2 },
        .{ .window = 26, .chain = 26, .hash = 24, .search = 7, .min = 3, .target = 512, .strategy = .ultra2 },
        .{ .window = 27, .chain = 27, .hash = 25, .search = 9, .min = 3, .target = 999, .strategy = .ultra2 },
    };

    /// For `size` bytes, if that is known, with those of a dictionary. 0 is the default
    /// level, and negative ones are faster.
    pub fn of(level: i32, size: ?u64) Params {
        const l = std.math.clamp(if (level == 0) level_default else level, level_min, level_max);
        var p = levels[@intCast(@max(l, 0))];
        if (l < 0) p.target = @intCast(@min(-l, 0xffff));
        // In little data short matches pay, and little is lost by looking for more.
        if (size) |n| if (n <= 256 * 1024 and l > 0) {
            if (p.strategy == .fast) p.min = 5;
            if (p.strategy == .double) p.min = 4;
            if (@intFromEnum(p.strategy) > @intFromEnum(Strategy.double)) p.min = @min(p.min, 4);
            if (@intFromEnum(p.strategy) > @intFromEnum(Strategy.tree)) p.min = 3;
        };
        return p.fit(size);
    }

    /// No larger tables than the data needs.
    pub fn fit(from: Params, size: ?u64) Params {
        var p = from;
        if (size) |n| {
            const need: u5 = if (n <= 1 << 10) 10 else if (n > 1 << 30) 31 else @intCast(std.math.log2_int(u64, n - 1) + 1);
            p.window = @min(p.window, need);
        }
        p.hash = @min(p.hash, p.window + 1);
        // A tree has two entries for a byte.
        const tree = @intFromEnum(p.strategy) >= @intFromEnum(Strategy.tree);
        p.chain = @min(p.chain, p.window + @intFromBool(tree));
        p.hash = @max(p.hash, 6);
        p.chain = @max(p.chain, 6);
        return p;
    }
};
