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
};

pub const Discipline = struct {
    options: Options,
    synchronized: bool = false,
    poll: u5,
    jiggle: i32 = 0,

    pub fn init(options: Options) Discipline {
        return .{ .options = options, .poll = options.min_poll };
    }

    /// update(), but a rough first estimate steps and leaves the free first step to a good one.
    pub fn act(d: *Discipline, offset: i64, e: client.Estimate) Action {
        return if (e.rough and !d.synchronized) .step else d.update(offset, e.jitter);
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
    stepped: bool = false,

    /// Whether the wall clock may be set from `wall` to `target` (Unix nanoseconds).
    pub fn allowStep(g: *Guard, wall: i64, target: i64) bool {
        const low = g.floor * time.ns_per_s;
        const high = (g.floor + time.window_seconds) * time.ns_per_s;
        if (target < low or target >= high) return false;
        if (g.stepped and @abs(target -| wall) > g.sanity_bound) return false;
        g.stepped = true;
        return true;
    }
    pub fn allowSlew(g: *const Guard, delta: i64) bool {
        return @abs(delta) <= g.sanity_bound;
    }
    pub fn allowFrequency(ppb: i64) bool {
        return @abs(ppb) <= max_frequency_ppb;
    }
};
