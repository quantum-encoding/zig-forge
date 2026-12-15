//! Monotonic nanoseconds for progress lines and benchmarks (never for correctness).

const std = @import("std");
const builtin = @import("builtin");

pub fn nowNs() u64 {
    if (builtin.os.tag == .linux and !builtin.link_libc) {
        var ts: std.os.linux.timespec = undefined;
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}
