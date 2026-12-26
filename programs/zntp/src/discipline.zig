//! What to do to the clock: step it once at boot, slew it afterwards, refuse absurd changes,
//! and remember the oscillator's frequency error between runs.

const std = @import("std");
const time = @import("time.zig");
const frequency = @import("frequency.zig");
const client = @import("client.zig");

pub const max_frequency_ppb: i64 = @intFromFloat(frequency.max * 1e9);

pub const Options = struct {
    /// At the first update a larger offset is stepped, a smaller one slewed.
    step_threshold: i64 = 128 * std.time.ns_per_ms,
    /// After the first update an offset beyond this is refused.
    sanity_bound: i64 = 1000 * time.ns_per_s,
    min_poll: u5 = 6,
    max_poll: u5 = 10,
    /// The system can only step (no adjtimex): correct by stepping once the threshold is
    /// passed.
    step_only: bool = false,
};

pub const Action = union(enum) {
    /// Within the error of the measurement, or too small to step.
    none,
    step,
    slew,
    refuse,
    /// Nothing was measured since the last step: a second one could only repeat its error.
    wait,
};

pub const Discipline = struct {
    options: Options,
    synchronized: bool = false,
    poll: u5,
    jiggle: i32 = 0,
    /// Raw clock at the last step.
    stepped_at: ?i64 = null,

    pub fn init(options: Options) Discipline {
        return .{ .options = options, .poll = options.min_poll };
    }

    /// update(), but a rough first estimate steps and leaves the free first step to a good one.
    /// `now` on the raw clock.
    pub fn act(d: *Discipline, now: i64, offset: i64, e: client.Estimate) Action {
        if (d.stepped_at) |at| if (e.newest <= at) return .wait;
        const action: Action = if (e.rough and !d.synchronized) .step else d.update(offset, e.jitter);
        if (action == .step) d.stepped_at = now;
        return action;
    }

    /// The first step was not carried out: the next correction is the first again.
    pub fn notDone(d: *Discipline) void {
        d.synchronized = false;
    }

    /// `offset`: true time minus wall clock, nanoseconds; `jitter` in seconds.
    pub fn update(d: *Discipline, offset: i64, jitter: f64) Action {
        const size = @abs(offset);
        if (!d.synchronized) {
            d.synchronized = true;
            if (size > d.options.step_threshold) return .step;
            return if (d.options.step_only) .none else .slew;
        }
        if (size > d.options.sanity_bound) return .refuse;

        // RFC 5905 A.5.5.6: poll less often while the offset stays within the noise.
        if (@abs(time.toSeconds(offset)) < 4 * jitter) {
            d.jiggle += d.poll;
            if (d.jiggle > 30) {
                d.jiggle = 0;
                d.poll = @min(d.poll + 1, d.options.max_poll);
            }
        } else {
            d.jiggle -= 2 * @as(i32, d.poll);
            if (d.jiggle < -30) {
                d.jiggle = 0;
                d.poll = @max(d.poll - 1, d.options.min_poll);
            }
        }
        if (d.options.step_only) return if (size > d.options.step_threshold) .step else .none;
        return .slew;
    }
};

/// The drift file: the frequency error in parts per million, as chrony and ntpd write first.
pub fn parseDrift(text: []const u8) ?i64 {
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    const ppm = std.fmt.parseFloat(f64, words.next() orelse return null) catch return null;
    const ppb = ppm * 1000;
    if (!(@abs(ppb) <= @as(f64, @floatFromInt(max_frequency_ppb)))) return null;
    return @intFromFloat(@round(ppb));
}

pub fn formatDrift(buf: []u8, ppb: i64) error{NoSpaceLeft}![]const u8 {
    const sign: []const u8 = if (ppb < 0) "-" else "";
    const n = @abs(ppb);
    return std.fmt.bufPrint(buf, "{s}{d}.{d:0>3}\n", .{ sign, n / 1000, n % 1000 });
}

/// The rules of the process that holds the right to set the clock. It does not trust the
/// process that talks to the network.
pub const Guard = struct {
    floor: i64,
    sanity_bound: i64,
    /// The clock has been corrected once.
    stepped: bool = false,
    /// How far later steps have moved the clock, less `sanity_bound` for every hour since.
    moved: u64 = 0,
    /// Raw clock when `moved` was worked out.
    moved_at: i64 = 0,

    const forget_ns: u128 = 3600 * time.ns_per_s;

    /// Whether the wall clock may be set from `wall` to `target` (Unix nanoseconds) at `raw` on
    /// the raw clock. After the first correction all steps in an hour share one bound.
    pub fn allowStep(g: *Guard, raw: i64, wall: i64, target: i64) bool {
        const low = g.floor * time.ns_per_s;
        const high = (g.floor + time.window_seconds) * time.ns_per_s;
        if (target < low or target >= high) return false;
        if (g.stepped) {
            const forgotten = @as(u128, @intCast(@max(0, raw -| g.moved_at))) * @as(u64, @intCast(g.sanity_bound)) / forget_ns;
            const moved = g.moved -| (std.math.cast(u64, forgotten) orelse std.math.maxInt(u64));
            const after = moved +| @abs(target -| wall);
            if (after > g.sanity_bound) return false;
            g.moved = after;
        }
        g.moved_at = raw;
        g.stepped = true;
        return true;
    }
    pub fn allowSlew(g: *Guard, delta: i64) bool {
        if (@abs(delta) > g.sanity_bound) return false;
        g.stepped = true;
        return true;
    }
    pub fn allowFrequency(ppb: i64) bool {
        return @abs(ppb) <= max_frequency_ppb;
    }
};
