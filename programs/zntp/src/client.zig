//! The NTP client as a state machine: no sockets, no clock, no allocation.
//!
//! The caller sends the datagrams `next` hands out from a fresh socket on a random port
//! (RFC 9109), calls `sent` with the raw clock read just before sending, passes answers to
//! `receive` with the raw clock read on arrival, and asks `estimate` for the time. All
//! `now` arguments are nanoseconds of one monotonic clock that nothing slews or steps.

const std = @import("std");
const time = @import("time.zig");
const packet = @import("packet.zig");
const filter = @import("filter.zig");
const selection = @import("select.zig");
const frequency = @import("frequency.zig");

pub const max_sources = selection.max_candidates;

pub const Options = struct {
    /// Poll intervals, log2 seconds.
    min_poll: u5 = 6,
    max_poll: u5 = 10,
    /// Oldest believable time, Unix seconds.
    floor: i64 = time.default_floor,
    /// Local clock reading error, seconds.
    precision: f64 = 1e-6,
    /// Servers that must agree. Null: a strict majority of those configured.
    min_agree: ?usize = null,
    /// Largest root distance of a usable server, seconds.
    max_distance: f64 = 1.5,

    pub const Error = error{BadOptions};

    pub fn check(o: Options) Error!void {
        if (o.min_poll < poll_floor or o.max_poll > poll_ceiling or o.min_poll > o.max_poll) return error.BadOptions;
        if (o.floor < 0 or o.floor > time.max_floor) return error.BadOptions;
        if (!(o.precision > 0 and o.precision < 1) or !(o.max_distance > 0 and o.max_distance <= 16)) return error.BadOptions;
        if (o.min_agree) |n| if (n == 0 or n > max_sources) return error.BadOptions;
    }
};

pub const never: i64 = std.math.maxInt(i64);

/// No configuration polls a server more often than every 16 s after the first burst.
pub const poll_floor = 4;
/// RFC 5905 MAXPOLL: 36 hours.
pub const poll_ceiling = 17;

const reply_timeout = 2 * time.ns_per_s;
/// Longer than the timeout, so there is a moment without an answer outstanding.
const burst_spacing = reply_timeout + 100 * std.time.ns_per_ms;
const burst_samples = 4;
const burst_requests = 8;
/// Polls without an answer before the interval starts to grow.
const unreachable_after = 12;
/// RFC 5905 MAXDISP.
const max_root_distance: f64 = 16;

pub const Outcome = enum {
    sample,
    /// Not an answer to the outstanding request; the request stays outstanding.
    ignored_no_request,
    ignored_malformed,
    ignored_wrong_origin,
    ignored_unauthenticated,
    /// An answer, but not one to take time from.
    rejected_unsynchronized,
    rejected_timestamps,
    rejected_distance,
    rejected_before_floor,
    /// Kiss-o'-death.
    kiss_denied,
    kiss_rate,
    kiss_nts_nak,
    kiss_other,
    /// Kiss-o'-death that anyone on the path could have made; see `unprotectedKiss`.
    kiss_unconfirmed,
};

pub const Source = struct {
    state: State = .free,
    /// Answers must have passed NTS verification.
    authenticated: bool = false,
    filter: filter.Filter = .{},
    track: frequency.Track = .{},
    /// The random transmit timestamp of the outstanding request.
    nonce: ?u64 = null,
    /// An unprotected kiss-o'-death and the request it answered.
    kiss: ?struct { code: packet.Kiss, nonce: u64 } = null,
    sent_at: i64 = 0,
    next_at: i64 = 0,
    min_poll: u5,
    poll: u5,
    burst_left: u8 = burst_requests,
    burst_good: u8 = 0,
    reach: u8 = 0,
    unanswered: u32 = 0,
    leap: u2 = packet.Header.leap_unsynchronized,
    stratum: u8 = 16,
    root_delay: f64 = 0,
    root_dispersion: f64 = 0,
    reference_id: [4]u8 = @splat(0),
    requests: u64 = 0,
    samples: u64 = 0,

    pub const State = enum { free, active, denied };

    /// What RATE asks for: a longer interval each time, and at least `asked`.
    fn slowDown(s: *Source, asked: u5) void {
        s.min_poll = @min(@max(s.min_poll + 1, asked), poll_ceiling);
        s.poll = @max(s.poll, s.min_poll);
        s.burst_left = 0;
        s.next_at = @max(s.next_at, s.sent_at +| seconds(s.poll));
    }
};

pub const Request = struct { source: usize, header: [packet.header_len]u8 };

pub const Estimate = struct {
    /// True time minus the raw clock.
    unix_minus_raw: i64,
    jitter: f64,
    /// Most the estimate can be wrong by if the majority is honest, seconds.
    distance: f64,
    truechimers: u16,
    survivors: u16,
    /// When the newest sample it rests on arrived, on the raw clock.
    newest: i64,
    /// Good to a few seconds only.
    rough: bool = false,
};

pub const Client = struct {
    options: Options,
    sources: [max_sources]Source,
    /// Frequency error of the raw clock, seconds per second.
    frequency: f64 = 0,
    /// How wide the range is that it may be in.
    frequency_unsure: f64 = 2 * filter.unmeasured,
    /// The interval the discipline wants, log2 seconds.
    poll: u5,

    pub fn init(options: Options) Options.Error!Client {
        try options.check();
        const idle: Source = .{ .min_poll = options.min_poll, .poll = options.min_poll };
        return .{ .options = options, .sources = @splat(idle), .poll = options.min_poll };
    }

    /// A server without an address yet is added with `now` = `never` and started later, so that
    /// it counts towards the quorum from the beginning.
    pub fn add(c: *Client, now: i64, authenticated: bool) error{TooManySources}!usize {
        for (&c.sources, 0..) |*s, i| if (s.state == .free) {
            s.* = .{
                .state = .active,
                .authenticated = authenticated,
                .next_at = now,
                .min_poll = c.options.min_poll,
                .poll = c.poll,
            };
            return i;
        };
        return error.TooManySources;
    }

    /// Begin again with a new address for this source, keeping nothing of the old one.
    pub fn restart(c: *Client, source: usize, now: i64) void {
        const s = &c.sources[source];
        s.* = .{
            .state = .active,
            .authenticated = s.authenticated,
            .next_at = now,
            .min_poll = c.options.min_poll,
            .poll = c.poll,
        };
    }

    pub fn configured(c: *const Client) usize {
        var n: usize = 0;
        for (c.sources) |s| if (s.state != .free) {
            n += 1;
        };
        return n;
    }

    /// Servers that must agree before the time is believed. Servers that are silent or refuse
    /// us count as configured, so silencing the honest ones does not leave liars a majority.
    pub fn quorum(c: *const Client) usize {
        return c.options.min_agree orelse c.configured() / 2 + 1;
    }

    /// When `next` has something to do; null when no source may be polled.
    pub fn nextWake(c: *const Client) ?i64 {
        var at: ?i64 = null;
        for (c.sources) |s| if (s.state == .active) {
            const t = if (s.nonce != null) @min(s.next_at, s.sent_at +| reply_timeout) else s.next_at;
            at = if (at) |a| @min(a, t) else t;
        };
        return at;
    }

    /// A source whose request timed out: its socket can be closed.
    pub fn expired(c: *Client, now: i64) ?usize {
        for (&c.sources, 0..) |*s, i| {
            if (s.state != .active or s.nonce == null) continue;
            if (now -| s.sent_at < reply_timeout) continue;
            s.nonce = null;
            return i;
        }
        return null;
    }

    /// The next request that is due. Call until null.
    pub fn next(c: *Client, now: i64, random: std.Random) ?Request {
        for (&c.sources, 0..) |*s, i| {
            if (s.state != .active or now < s.next_at) continue;
            s.reach <<= 1;
            if (s.reach == 0) s.unanswered +|= 1;
            if (s.reach & 7 == 0 and s.requests >= 3) s.filter.push(null);

            // Never zero: zero is what a server that lost the request would echo.
            var nonce = random.int(u64);
            while (nonce == 0) nonce = random.int(u64);
            s.nonce = nonce;
            s.sent_at = now;
            s.requests +|= 1;

            if (s.burst_left > 0 and s.burst_good < burst_samples) {
                s.burst_left -= 1;
            } else s.burst_left = 0;
            if (s.burst_left > 0) {
                s.next_at = now +| burst_spacing;
            } else {
                if (s.unanswered >= unreachable_after) {
                    s.poll = @min(s.poll + 1, poll_ceiling);
                    s.unanswered = 0;
                }
                s.next_at = now +| interval(s.poll, random);
            }

            var out: Request = .{ .source = i, .header = undefined };
            packet.Header.request(nonce).encode(&out.header);
            return out;
        }
        return null;
    }

    /// The raw clock read just before the request left.
    pub fn sent(c: *Client, source: usize, at: i64) void {
        c.sources[source].sent_at = at;
    }

    /// An NTS server that does not know our keys can only answer without protection, and then so
    /// can anyone on the path. The request stays outstanding; `confirmedKiss` reports the kiss if
    /// no protected answer comes (RFC 8915 §5.7). For datagrams nts.Session.verify calls `kiss`.
    pub fn unprotectedKiss(c: *Client, source: usize, datagram: []const u8) Outcome {
        const s = &c.sources[source];
        const nonce = s.nonce orelse return .ignored_no_request;
        if (s.state != .active) return .ignored_no_request;
        if (datagram.len < packet.header_len) return .ignored_malformed;
        const h = packet.Header.decode(datagram[0..packet.header_len]);
        if (h.mode != .server or h.version != 4) return .ignored_malformed;
        if (h.origin.raw != nonce) return .ignored_wrong_origin;
        const code = packet.kiss(h) orelse return .ignored_unauthenticated;
        if (code == .other) return .ignored_unauthenticated;
        s.kiss = .{ .code = code, .nonce = nonce };
        return .kiss_unconfirmed;
    }

    /// A server whose last word on a request that is over was an unprotected kiss-o'-death. RATE
    /// has already been obeyed; for the others the caller establishes new keys, at intervals.
    pub fn confirmedKiss(c: *Client) ?struct { source: usize, code: packet.Kiss } {
        for (&c.sources, 0..) |*s, i| {
            const k = s.kiss orelse continue;
            if (s.nonce == k.nonce) continue;
            s.kiss = null;
            if (k.code == .rate) s.slowDown(0);
            return .{ .source = i, .code = k.code };
        }
        return null;
    }

    /// `verified`: nts.Session.verify called the datagram authentic. It only matters for a
    /// source added as authenticated.
    pub fn receive(c: *Client, source: usize, datagram: []const u8, arrived: i64, verified: bool) Outcome {
        const s = &c.sources[source];
        const nonce = s.nonce orelse return .ignored_no_request;
        if (s.state != .active) return .ignored_no_request;
        if (datagram.len < packet.header_len) return .ignored_malformed;
        const h = packet.Header.decode(datagram[0..packet.header_len]);
        if (h.mode != .server or h.version != 4) return .ignored_malformed;
        if (h.origin.raw != nonce) return .ignored_wrong_origin;

        if (packet.kiss(h)) |code| {
            if (s.authenticated and !verified) return .ignored_unauthenticated;
            s.nonce = null;
            s.kiss = null;
            switch (code) {
                .deny, .restrict => {
                    s.state = .denied;
                    return .kiss_denied;
                },
                .rate => {
                    s.slowDown(@intCast(std.math.clamp(h.poll, 0, poll_ceiling)));
                    return .kiss_rate;
                },
                .nts_nak => return .kiss_nts_nak,
                .other => return .kiss_other,
            }
        }
        if (s.authenticated and !verified) return .ignored_unauthenticated;

        // The answer is used up whatever it says, so replaying it does nothing.
        s.nonce = null;
        s.kiss = null;
        if (h.leap == packet.Header.leap_unsynchronized or h.stratum >= 16) {
            s.leap = packet.Header.leap_unsynchronized;
            return .rejected_unsynchronized;
        }
        if (h.receive.raw == 0 or h.transmit.raw == 0) return .rejected_timestamps;
        const t2 = h.receive.toUnix(c.options.floor) orelse return .rejected_before_floor;
        const t3 = h.transmit.toUnix(c.options.floor) orelse return .rejected_before_floor;
        const elapsed = arrived -| s.sent_at;
        const held = t3 -| t2;
        if (elapsed < 0 or held < 0) return .rejected_timestamps;
        // The reference time may be absent, but not later than the answer.
        if (h.reference.raw != 0 and @as(i64, @bitCast(h.transmit.raw -% h.reference.raw)) < 0) return .rejected_timestamps;

        const rho = @max(c.options.precision, time.exp2(std.math.clamp(h.precision, -32, 0)));
        const travel = time.toSeconds(elapsed - held);
        const drift = filter.phi * time.toSeconds(elapsed);
        // The server cannot have held the request for longer than we waited.
        if (travel < -(rho + c.options.precision + drift + frequency.max * time.toSeconds(elapsed))) return .rejected_timestamps;

        const root_delay = time.shortToSeconds(h.root_delay);
        const root_dispersion = time.shortToSeconds(h.root_dispersion);
        if (root_delay / 2 + root_dispersion >= max_root_distance) return .rejected_distance;

        // ((T2 - T1) + (T3 - T4)) / 2, with T1 and T4 on the raw clock.
        const sum = (@as(i128, t2) - s.sent_at) + (@as(i128, t3) - arrived);
        const server_minus_raw: i64 = @intCast(@divFloor(sum, 2));
        s.track.add(arrived, server_minus_raw);
        s.filter.push(.{
            .at = arrived,
            .server_minus_raw = server_minus_raw,
            .delay = @max(travel, c.options.precision),
            .dispersion = c.options.precision + time.exp2(std.math.clamp(h.precision, -32, 4)) + drift,
        });
        s.leap = h.leap;
        s.stratum = h.stratum;
        s.root_delay = root_delay;
        s.root_dispersion = root_dispersion;
        s.reference_id = h.reference_id;
        s.reach |= 1;
        s.unanswered = 0;
        s.poll = @max(c.poll, s.min_poll);
        s.samples +|= 1;
        s.burst_good +|= 1;
        if (s.burst_left > 0 and s.burst_good >= burst_samples) {
            s.burst_left = 0;
            s.next_at = s.sent_at +| seconds(s.poll);
        }
        return .sample;
    }

    /// The estimate, or where there is none a rough one, if the wall clock is wrong by at least
    /// ten times the rough one's bound, so that it can only get better. Where the raw clock loses ticks a server's samples
    /// contradict each other by seconds; that is no reason to leave a clock wrong by years.
    pub fn correction(c: *const Client, now: i64, wall_minus_raw: i64) ?Estimate {
        if (c.estimate(now)) |e| return e;
        const e = c.rough(now) orelse return null;
        return if (@abs(time.toSeconds(e.unix_minus_raw -| wall_minus_raw)) >= 10 * e.distance) e else null;
    }

    /// From the newest sample of each server, once no burst is under way. True time is taken to
    /// run at up to twice the raw clock's rate since the sample.
    fn rough(c: *const Client, now: i64) ?Estimate {
        var list: [max_sources]selection.Candidate = undefined;
        var n: usize = 0;
        var reference: i64 = 0;
        for (c.sources, 0..) |s, i| {
            if (s.state != .active) continue;
            if (s.burst_left > 0 and s.next_at != never) return null;
            if (s.reach == 0) continue;
            if (s.leap == packet.Header.leap_unsynchronized or s.stratum == 0 or s.stratum >= 16) continue;
            const e = s.filter.newest() orelse continue;
            if (n == 0) reference = e.server_minus_raw;
            list[n] = .{
                .id = i,
                .offset = time.toSeconds(e.server_minus_raw -| reference),
                .distance = (s.root_delay + e.delay) / 2 + s.root_dispersion + e.dispersion + @max(0, time.toSeconds(now -| e.at)),
                .jitter = c.options.precision,
                .stratum = s.stratum,
            };
            n += 1;
        }
        const r = selection.select(list[0..n], c.quorum()) orelse return null;
        // Only one in the majority need be honest, and it may be the one whose sample is oldest.
        var widest: f64 = 0;
        for (list[0..n]) |l| if (r.truechimers >> @intCast(l.id) & 1 != 0) {
            widest = @max(widest, l.distance);
        };
        return .{
            .unix_minus_raw = reference +| time.fromSeconds(r.offset),
            .jitter = widest,
            .distance = widest,
            .truechimers = r.truechimers,
            .survivors = r.survivors,
            .newest = c.newest(r.truechimers),
            .rough = true,
        };
    }

    /// The time according to the majority, or null while there is none.
    pub fn estimate(c: *const Client, now: i64) ?Estimate {
        var list: [max_sources]selection.Candidate = undefined;
        var n: usize = 0;
        var reference: i64 = 0;
        for (c.sources, 0..) |s, i| {
            if (s.state != .active or s.reach == 0) continue;
            if (s.leap == packet.Header.leap_unsynchronized or s.stratum == 0 or s.stratum >= 16) continue;
            const e = s.filter.evaluate(now, c.frequency, c.frequency_unsure, c.options.precision) orelse continue;
            const distance = @max(0.01, s.root_delay + e.delay) / 2 + s.root_dispersion + e.dispersion + e.jitter;
            if (distance > c.options.max_distance + filter.phi * time.exp2(s.poll)) continue;
            if (n == 0) reference = e.server_minus_raw;
            list[n] = .{
                .id = i,
                .offset = time.toSeconds(e.server_minus_raw -| reference),
                .distance = distance,
                .jitter = e.jitter,
                .stratum = s.stratum,
            };
            n += 1;
        }
        const r = selection.select(list[0..n], c.quorum()) orelse return null;
        return .{
            .unix_minus_raw = reference +| time.fromSeconds(r.offset),
            .jitter = r.jitter,
            .distance = r.distance,
            .truechimers = r.truechimers,
            .survivors = r.survivors,
            .newest = c.newest(r.truechimers),
        };
    }

    fn newest(c: *const Client, sources: u16) i64 {
        var at: i64 = std.math.minInt(i64);
        for (c.sources, 0..) |s, i| if (sources >> @intCast(i) & 1 != 0) {
            if (s.filter.newest()) |e| at = @max(at, e.at);
        };
        return at;
    }

    /// Take the frequency error of the raw clock from the servers in `truechimers`, but follow them
    /// only as far as more of them agree than can be wrong. How well a line fits is no measure of a
    /// server's honesty. False while too few slopes are known well enough.
    pub fn learnFrequency(c: *Client, truechimers: u16) bool {
        var slopes: [max_sources]f64 = undefined;
        var n: usize = 0;
        for (&c.sources, 0..) |*s, i| {
            if (truechimers >> @intCast(i) & 1 == 0) continue;
            const f = s.track.fit() orelse continue;
            slopes[n] = f.slope;
            n += 1;
        }
        const all = c.configured();
        const wrong = @min(all -| c.quorum(), (all -| 1) / 2);
        if (n <= wrong) return false;
        std.sort.insertion(f64, slopes[0..n], {}, std.sort.asc(f64));
        // One honest server at least says no less than `low`, and one no more than `high`.
        const low = slopes[n - 1 - wrong];
        const high = slopes[wrong];
        c.frequency = if (low < high)
            std.math.clamp(c.frequency, low, high)
        else
            (slopes[(n - 1) / 2] + slopes[n / 2]) / 2;
        c.frequency_unsure = @min(@abs(high - low), 2 * filter.unmeasured);
        return true;
    }

    /// Ask for a new poll interval. Each server's own minimum still holds, and one that has
    /// stopped answering keeps its longer interval until it answers.
    pub fn setPoll(c: *Client, poll: u5) void {
        c.poll = std.math.clamp(poll, c.options.min_poll, c.options.max_poll);
        for (&c.sources) |*s| if (s.reach != 0) {
            s.poll = @max(c.poll, s.min_poll);
        };
    }

    /// Forget all measurements, for when the raw clock lost time (suspend).
    pub fn forget(c: *Client) void {
        for (&c.sources) |*s| {
            s.filter.clear();
            s.track.clear();
        }
    }
};

fn seconds(poll: u5) i64 {
    return (@as(i64, 1) << poll) * time.ns_per_s;
}

/// The poll interval plus up to a sixteenth, so clients started together drift apart.
fn interval(poll: u5, random: std.Random) i64 {
    const whole = seconds(poll);
    return whole + random.uintLessThan(u32, 1 << 16) * @divFloor(whole, 1 << 20);
}
