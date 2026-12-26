//! Reading the wall clock against the raw one, and setting it, where the program may be held up
//! between any two system calls: by the scheduler, a virtual machine's host, or a kernel at work.
//!
//! The two clocks cannot be read at one moment, so the wall clock is read between two readings
//! of the raw one, and those bound the error. `c` has `raw()`, `wall()` and `set(unix_ns)`.

const std = @import("std");
const time = @import("time.zig");

/// A reading this close is not tried again.
pub const close: i64 = std.time.ns_per_ms;
/// A worse one is none: well below the threshold at which a clock is stepped, and above the
/// 10 ms ticks some clocks move in.
pub const enough: i64 = 50 * std.time.ns_per_ms;

const tries = 8;

pub const Reading = struct {
    wall_minus_raw: i64,
    raw: i64,
    /// Most `wall_minus_raw` can be wrong by.
    within: i64,
};

/// The closest of a few readings, or null if the program was held up in all of them.
pub fn compare(c: anytype) ?Reading {
    var best: ?Reading = null;
    var before = c.raw();
    const begun = before;
    for (0..tries) |_| {
        const wall = c.wall();
        const after = c.raw();
        const width = after -| before;
        if (width >= 0 and (best == null or width < 2 * best.?.within)) best = .{
            .wall_minus_raw = wall -| (before +| @divFloor(width, 2)),
            .raw = after,
            .within = @divFloor(width + 1, 2),
        };
        if (best) |b| if (b.within <= close) return b;
        if (after -| begun > time.ns_per_s) break;
        before = after;
    }
    const b = best orelse return null;
    return if (b.within <= enough) b else null;
}

/// Set the wall clock to the raw one plus `wall_minus_raw`. Being held up on the way leaves it
/// behind, so it is read back and set again.
pub fn set(c: anytype, wall_minus_raw: i64) !void {
    const begun = c.raw();
    var off: i64 = std.math.maxInt(i64);
    for (0..tries) |_| {
        try c.set(wall_minus_raw +| c.raw());
        off = std.math.maxInt(i64);
        if (compare(c)) |r| {
            off = @intCast(@min(@abs(r.wall_minus_raw -| wall_minus_raw), std.math.maxInt(i64)));
            if (off <= close +| r.within) return;
        }
        if (c.raw() -| begun > 5 * time.ns_per_s) break;
    }
    // Two clocks that tick at different moments never agree better than by a tick.
    if (off > enough) return error.HeldUp;
}
