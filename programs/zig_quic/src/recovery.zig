//! Loss detection and NewReno congestion control (RFC 9002, following the pseudocode of its
//! Appendices A and B). Times are microseconds on the caller's monotonic clock.
const std = @import("std");

pub const packet_threshold = 3;
pub const granularity: u64 = 1_000;
pub const initial_rtt: u64 = 333_000;
const persistent_congestion_threshold = 3;
/// Keeps `pto << pto_count` far from overflow; long before this the idle timeout ends it.
const max_pto_shift = 20;

pub const Rtt = struct {
    latest: u64 = 0,
    smoothed: u64 = initial_rtt,
    variance: u64 = initial_rtt / 2,
    min: u64 = 0,
    /// When the first sample was taken; persistent congestion ignores packets sent before.
    first_sample_at: ?u64 = null,

    /// Section 5.3. `ack_delay` is already capped to the peer's max_ack_delay where required.
    pub fn update(r: *Rtt, now: u64, sample: u64, ack_delay: u64) void {
        r.latest = sample;
        if (r.first_sample_at == null) {
            r.min = sample;
            r.smoothed = sample;
            r.variance = sample / 2;
            r.first_sample_at = now;
            return;
        }
        r.min = @min(r.min, sample);
        const adjusted = if (sample >= r.min + ack_delay) sample - ack_delay else sample;
        const diff = if (r.smoothed > adjusted) r.smoothed - adjusted else adjusted - r.smoothed;
        r.variance = (3 * r.variance + diff) / 4;
        r.smoothed = (7 * r.smoothed + adjusted) / 8;
    }

    /// The probe timeout without backoff (section 6.2.1).
    pub fn pto(r: *const Rtt, max_ack_delay: u64) u64 {
        return r.smoothed + @max(4 * r.variance, granularity) + max_ack_delay;
    }

    /// Section 6.1.2: 9/8 of the larger of the latest and smoothed RTT.
    pub fn lossDelay(r: *const Rtt) u64 {
        return @max(9 * @max(r.latest, r.smoothed) / 8, granularity);
    }
};

pub fn backoff(base: u64, count: u32) u64 {
    return base << @intCast(@min(count, max_pto_shift));
}

/// NewReno (section 7, Appendix B) with a token-bucket pacer (section 7.7).
pub const Congestion = struct {
    mss: u64,
    window: u64,
    ssthresh: u64 = std.math.maxInt(u64),
    in_flight: u64 = 0,
    recovery_start: ?u64 = null,
    /// Bytes the pacer lets out now, and when that was worked out.
    tokens: u64,
    tokens_at: u64 = 0,

    pub fn init(mss: u64) Congestion {
        const w = initialWindow(mss);
        return .{ .mss = mss, .window = w, .tokens = w };
    }

    fn initialWindow(mss: u64) u64 {
        return @min(10 * mss, @max(2 * mss, 14_720));
    }

    fn minimumWindow(c: *const Congestion) u64 {
        return 2 * c.mss;
    }

    pub fn hasRoom(c: *const Congestion) bool {
        return c.in_flight + c.mss <= c.window;
    }

    pub fn onSent(c: *Congestion, bytes: u64) void {
        c.in_flight += bytes;
        c.tokens -|= bytes;
    }

    /// The window was not what held us back, so acknowledgments must not grow it (section 7.8).
    pub fn underUsed(c: *const Congestion) bool {
        if (c.window < c.ssthresh) return c.in_flight * 2 < c.window;
        return c.in_flight + 3 * c.mss < c.window;
    }

    /// The packet's key or space is gone, or it was acknowledged or lost.
    pub fn leaveFlight(c: *Congestion, bytes: u64) void {
        c.in_flight -|= bytes;
    }

    pub fn onAcked(c: *Congestion, bytes: u64, sent_at: u64, app_limited: bool) void {
        c.leaveFlight(bytes);
        if (app_limited or c.inRecovery(sent_at)) return;
        if (c.window < c.ssthresh) {
            c.window += bytes;
        } else {
            c.window += c.mss * bytes / c.window;
        }
    }

    fn inRecovery(c: *const Congestion, sent_at: u64) bool {
        return if (c.recovery_start) |r| sent_at <= r else false;
    }

    /// One reduction per round trip (section 7.3.1).
    pub fn onCongestion(c: *Congestion, now: u64, sent_at: u64) void {
        if (c.inRecovery(sent_at)) return;
        c.recovery_start = now;
        c.ssthresh = c.window / 2;
        c.window = @max(c.ssthresh, c.minimumWindow());
    }

    pub fn onPersistentCongestion(c: *Congestion) void {
        c.window = c.minimumWindow();
        c.recovery_start = null;
    }

    fn burst(c: *const Congestion) u64 {
        return initialWindow(c.mss);
    }

    /// When a full packet may be paced out: `now` or later. Rate is 1.25 windows per RTT.
    pub fn paceAt(c: *Congestion, now: u64, srtt: u64) u64 {
        const elapsed = now -| c.tokens_at;
        const earned = std.math.lossyCast(u64, @as(u128, c.window) * 5 * elapsed / (4 * @max(srtt, 1)));
        // Keep `tokens_at` until something was earned, or rounding would starve slow paths.
        if (earned > 0) {
            c.tokens = @min(c.burst(), c.tokens + earned);
            c.tokens_at = now;
        }
        if (c.tokens >= c.mss) return now;
        const missing = c.mss - c.tokens;
        return now + @max(missing * 4 * srtt / (5 * c.window), 1);
    }
};

/// Section 7.6: whether losses spanning [`oldest`, `newest`] (send times of ack-eliciting
/// packets, none acknowledged between) establish persistent congestion.
pub fn isPersistent(rtt: *const Rtt, max_ack_delay: u64, oldest: u64, newest: u64) bool {
    const first = rtt.first_sample_at orelse return false;
    if (oldest <= first) return false;
    return newest - oldest > rtt.pto(max_ack_delay) * persistent_congestion_threshold;
}
