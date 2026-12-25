//! NTP timestamps and the eras they repeat in (RFC 5905 §6).
//!
//! Inside zntp a time of day is nanoseconds since 1970 in an i64, and a local instant is
//! nanoseconds of a raw monotonic clock in an i64. NTP's 32 bits of seconds wrap in February
//! 2036; which era a timestamp belongs to is decided by a fixed floor (the oldest time that is
//! believable, normally the build date), never by the local clock, which may be decades wrong.

const std = @import("std");

/// Seconds from 1 January 1900 (NTP era 0) to 1 January 1970.
pub const unix_epoch_in_ntp: i64 = 2_208_988_800;
pub const ns_per_s: i64 = 1_000_000_000;

/// The oldest time zntp believes: 25 December 2026 00:00 UTC.
pub const default_floor: i64 = 1_798_156_800;

/// How far past the floor a time is believed. Half an era, so a server whose clock is behind
/// the floor is recognised instead of being read as 136 years ahead.
pub const window_seconds: i64 = 1 << 31;

/// Largest floor for which every time in the window fits i64 nanoseconds.
pub const max_floor: i64 = @divFloor(std.math.maxInt(i64), ns_per_s) - window_seconds - 1;

/// 64-bit NTP timestamp: 32 bits of seconds, 32 of fraction.
pub const Timestamp = struct {
    raw: u64,

    pub fn seconds(t: Timestamp) u32 {
        return @intCast(t.raw >> 32);
    }
    pub fn fraction(t: Timestamp) u32 {
        return @truncate(t.raw);
    }

    /// Unix nanoseconds, or null when the time is outside [floor, floor + window).
    pub fn toUnix(t: Timestamp, floor: i64) ?i64 {
        std.debug.assert(floor >= 0 and floor <= max_floor);
        const floor_ntp = floor + unix_epoch_in_ntp;
        const past: i64 = t.seconds() -% @as(u32, @truncate(@as(u64, @intCast(floor_ntp))));
        if (past >= window_seconds) return null;
        const nanos: i64 = @intCast((@as(u64, t.fraction()) * @as(u64, @intCast(ns_per_s))) >> 32);
        return (floor + past) * ns_per_s + nanos;
    }

    pub fn fromUnix(ns: i64) Timestamp {
        const secs = @divFloor(ns, ns_per_s);
        const rest: u64 = @intCast(@mod(ns, ns_per_s));
        const era_seconds: u32 = @truncate(@as(u64, @bitCast(secs +% unix_epoch_in_ntp)));
        // Rounded up, so that converting back (which rounds down) gives the same nanosecond.
        const frac = ((rest << 32) + @as(u64, @intCast(ns_per_s)) - 1) / @as(u64, @intCast(ns_per_s));
        return .{ .raw = (@as(u64, era_seconds) << 32) | frac };
    }

    /// The era a Unix time falls in and its offset there (RFC 5905 Figure 4).
    pub fn eraOf(unix_seconds: i64) struct { era: i64, offset: u32 } {
        const s = unix_seconds + unix_epoch_in_ntp;
        return .{ .era = @divFloor(s, 1 << 32), .offset = @intCast(@mod(s, 1 << 32)) };
    }
};

/// 32-bit NTP short format (16.16), as seconds.
pub fn shortToSeconds(v: u32) f64 {
    return @as(f64, @floatFromInt(v)) / 65536.0;
}

/// 2^e seconds, for the poll and precision fields.
pub fn exp2(e: i8) f64 {
    return std.math.ldexp(@as(f64, 1.0), e);
}

pub fn toSeconds(ns: i64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e9;
}

/// Saturating: a hostile or absurd value cannot trap.
pub fn fromSeconds(s: f64) i64 {
    if (std.math.isNan(s)) return 0;
    const ns = s * 1e9;
    if (ns >= 9.2e18) return std.math.maxInt(i64);
    if (ns <= -9.2e18) return std.math.minInt(i64);
    return @intFromFloat(@round(ns));
}
