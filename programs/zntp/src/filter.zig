//! The clock filter (RFC 5905 §10): of the last eight exchanges with a server, the one with the
//! shortest round trip says most about its clock.
//!
//! A sample is kept as "server time minus the raw monotonic clock", so stepping or slewing the
//! wall clock does not invalidate it. The raw clock's own frequency error is passed in when the
//! samples are evaluated.

const std = @import("std");
const time = @import("time.zig");

pub const stages = 8;
/// Dispersion of an empty stage, seconds.
pub const max_dispersion: f64 = 16;
/// Assumed frequency tolerance, seconds per second.
pub const phi: f64 = 15e-6;
/// What an oscillator may well be off by, either way, while nobody has measured it, seconds per second.
pub const unmeasured: f64 = 100e-6;

pub const Sample = struct {
    /// Raw clock when the answer arrived.
    at: i64,
    /// Server time minus raw clock.
    server_minus_raw: i64,
    /// Round trip, seconds.
    delay: f64,
    /// Reading error of both clocks plus drift during the exchange, seconds.
    dispersion: f64,
};

pub const Estimate = struct {
    /// Raw clock of the sample chosen.
    at: i64,
    /// Server time minus raw clock, brought forward to the time of evaluation.
    server_minus_raw: i64,
    delay: f64,
    dispersion: f64,
    jitter: f64,
    samples: usize,
};

pub const Filter = struct {
    ring: [stages]?Sample = @splat(null),
    head: usize = 0,

    /// Shift a sample in; null stands for polls that got no answer.
    pub fn push(f: *Filter, s: ?Sample) void {
        f.ring[f.head] = s;
        f.head = (f.head + 1) % stages;
    }

    pub fn clear(f: *Filter) void {
        f.* = .{};
    }

    pub fn newest(f: *const Filter) ?Sample {
        for (1..stages + 1) |back| if (f.ring[(f.head + stages - back) % stages]) |s| return s;
        return null;
    }

    /// `frequency` is how much faster than the raw clock true time runs, seconds per second, and
    /// `unsure` the width of what it may be: an old sample has to be that much quicker to count.
    pub fn evaluate(f: *const Filter, now: i64, frequency: f64, unsure: f64, precision: f64) ?Estimate {
        var list: [stages]Sample = undefined;
        var n: usize = 0;
        for (f.ring) |slot| if (slot) |s| {
            var i = n;
            while (i > 0 and cost(list[i - 1], now, unsure) > cost(s, now, unsure)) : (i -= 1) list[i] = list[i - 1];
            list[i] = s;
            n += 1;
        };
        if (n == 0) return null;

        const best = list[0];
        const best_now = carried(best, now, frequency);
        var dispersion: f64 = 0;
        var weight: f64 = 0.5;
        var squares: f64 = 0;
        for (0..stages) |i| {
            if (i < n) {
                const age = time.toSeconds(now -| list[i].at);
                dispersion += weight * @min(max_dispersion, list[i].dispersion + phi * @max(0, age));
                const d = time.toSeconds(carried(list[i], now, frequency) -| best_now);
                squares += d * d;
            } else dispersion += weight * max_dispersion;
            weight /= 2;
        }
        const jitter = if (n > 1) @sqrt(squares / @as(f64, @floatFromInt(n - 1))) else 0;
        return .{
            .at = best.at,
            .server_minus_raw = best_now,
            .delay = best.delay,
            .dispersion = dispersion,
            .jitter = @max(jitter, precision),
            .samples = n,
        };
    }

    fn cost(s: Sample, now: i64, unsure: f64) f64 {
        return s.delay + unsure * time.toSeconds(now -| s.at);
    }

    fn carried(s: Sample, now: i64, frequency: f64) i64 {
        return s.server_minus_raw +| time.fromSeconds(frequency * time.toSeconds(now -| s.at));
    }
};
