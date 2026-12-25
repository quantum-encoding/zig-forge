//! The time of day, which std.time no longer has.
const std = @import("std");

/// Seconds since 1970; 0 if the clock cannot be read.
pub fn timestamp() i64 {
    return @divFloor(milliTimestamp(), std.time.ms_per_s);
}

/// Milliseconds since 1970; 0 if the clock cannot be read.
pub fn milliTimestamp() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @as(i64, ts.sec) * std.time.ms_per_s + @divTrunc(ts.nsec, std.time.ns_per_ms);
}
