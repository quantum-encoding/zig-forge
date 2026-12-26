//! A simulated network for the tests: servers with chosen errors, a path with delay and loss,
//! a local oscillator that runs fast or slow, and a wall clock that starts wrong. Time is a
//! number, so hours pass in milliseconds and every run is repeatable from its seed.

const std = @import("std");
const zntp = @import("zntp");
const time = zntp.time;
const packet = zntp.packet;

pub const Behaviour = union(enum) {
    honest,
    /// Time wrong by this many nanoseconds.
    liar: i64,
    /// Right at boot, then wrong by this many seconds more every second.
    ramp: f64,
    silent,
    /// Kiss-o'-death with this code to every request.
    kiss: *const [4]u8,
    unsynchronized,
    /// Answers in time only for requests before this raw time.
    honest_until: i64,
};

pub const Server = struct {
    behaviour: Behaviour = .honest,
    /// One-way delays, nanoseconds.
    out: i64 = 10_000_000,
    back: i64 = 10_000_000,
    /// Random extra per direction, at most.
    noise: u32 = 1_000_000,
    /// Percent of packets lost.
    loss: u8 = 0,
    requests: u32 = 0,
    first_gap: i64 = std.math.maxInt(i64),
    last_at: ?i64 = null,
};

const Delivery = struct { at: i64, source: usize, bytes: [48]u8 };

pub const Sim = struct {
    /// Raw clock, nanoseconds since boot.
    raw: i64 = 0,
    /// True Unix time at raw 0.
    truth_at_zero: i64,
    /// How much faster than the raw clock true time runs.
    drift: f64 = 0,
    /// Wall clock minus raw clock at raw 0, and the slews applied since.
    wall_offset: i64,
    wall_frequency: f64 = 0,
    slew_left: i64 = 0,
    wall_at: i64 = 0,
    steps: u32 = 0,
    refusals: u32 = 0,
    largest_step: i64 = 0,

    client: zntp.Client,
    discipline: zntp.Discipline,
    servers: []Server,
    prng: std.Random.DefaultPrng,
    flight: [64]?Delivery = @splat(null),

    pub fn init(servers: []Server, true_time: i64, wall_time: i64, client_options: zntp.client.Options, options: zntp.discipline.Options, seed: u64) !Sim {
        var s: Sim = .{
            .truth_at_zero = true_time,
            .wall_offset = wall_time,
            .client = try .init(client_options),
            .discipline = .init(options),
            .servers = servers,
            .prng = .init(seed),
        };
        for (servers) |_| _ = try s.client.add(0, false);
        return s;
    }

    pub fn truth(s: *const Sim) i64 {
        return s.truth_at_zero + s.raw + time.fromSeconds(s.drift * time.toSeconds(s.raw));
    }
    /// Change the raw clock's error from here on.
    pub fn setDrift(s: *Sim, drift: f64) void {
        s.truth_at_zero += time.fromSeconds((s.drift - drift) * time.toSeconds(s.raw));
        s.drift = drift;
    }
    pub fn wall(s: *const Sim) i64 {
        return s.wall_offset + s.raw;
    }
    pub fn wallError(s: *const Sim) i64 {
        return s.truth() - s.wall();
    }

    /// Let the wall clock run to the present, as the kernel does: frequency, and at most
    /// 500 microseconds of slew per second.
    fn advanceWall(s: *Sim) void {
        const dt = s.raw - s.wall_at;
        s.wall_at = s.raw;
        s.wall_offset += time.fromSeconds(s.wall_frequency * time.toSeconds(dt));
        const most = @divFloor(dt, 2000);
        const d = std.math.clamp(s.slew_left, -most, most);
        s.slew_left -= d;
        s.wall_offset += d;
    }

    pub fn run(s: *Sim, until: i64) void {
        const random = s.prng.random();
        while (true) {
            var at = s.client.nextWake() orelse std.math.maxInt(i64);
            for (s.flight) |f| if (f) |d| {
                at = @min(at, d.at);
            };
            if (at > until) {
                s.raw = until;
                s.advanceWall();
                return;
            }
            s.raw = @max(at, s.raw);
            s.advanceWall();

            while (s.client.expired(s.raw)) |_| if (!s.discipline.synchronized) s.react();
            while (s.client.next(s.raw, random)) |r| s.transmit(r);
            for (&s.flight) |*f| if (f.*) |d| if (d.at <= s.raw) {
                f.* = null;
                if (s.client.receive(d.source, &d.bytes, s.raw, false) == .sample) s.react();
            };
        }
    }

    fn react(s: *Sim) void {
        const e = s.client.correction(s.raw, s.wall_offset) orelse return;
        const offset = e.unix_minus_raw - s.wall_offset;
        switch (s.discipline.act(s.raw, offset, e)) {
            .none => {},
            .wait => return,
            .refuse => {
                s.refusals += 1;
                return;
            },
            .step => {
                s.steps += 1;
                s.largest_step = @max(s.largest_step, @as(i64, @intCast(@abs(offset))));
                s.wall_offset = e.unix_minus_raw;
                s.slew_left = 0;
            },
            .slew => s.slew_left = offset,
        }
        if (!e.rough and s.client.learnFrequency(e.truechimers) and !s.discipline.options.step_only) s.wall_frequency = s.client.frequency;
        s.client.setPoll(s.discipline.poll);
    }

    fn transmit(s: *Sim, r: zntp.client.Request) void {
        const random = s.prng.random();
        const v = &s.servers[r.source];
        v.requests += 1;
        if (v.last_at) |l| v.first_gap = @min(v.first_gap, s.raw - l);
        v.last_at = s.raw;
        if (random.uintLessThan(u8, 100) < v.loss) return;

        const there = v.out + random.uintAtMost(u32, v.noise);
        const back = v.back + random.uintAtMost(u32, v.noise);
        const at_server = s.truth() + there;
        var h: packet.Header = .{
            .leap = 0,
            .version = 4,
            .mode = .server,
            .stratum = 2,
            .poll = 6,
            .precision = -24,
            .root_delay = 0x0100,
            .root_dispersion = 0x0100,
            .reference_id = .{ 10, 0, 0, @intCast(r.source) },
            .reference = .fromUnix(at_server - 5_000_000_000),
            .origin = packet.Header.decode(&r.header).transmit,
            .receive = .fromUnix(at_server),
            .transmit = .fromUnix(at_server + 20_000),
        };
        switch (v.behaviour) {
            .honest => {},
            .silent => return,
            .honest_until => |t| if (s.raw > t) return,
            .liar, .ramp => {
                const by = switch (v.behaviour) {
                    .liar => |by| by,
                    .ramp => |rate| time.fromSeconds(rate * time.toSeconds(s.raw)),
                    else => unreachable,
                };
                h.reference = .fromUnix(at_server + by - 5_000_000_000);
                h.receive = .fromUnix(at_server + by);
                h.transmit = .fromUnix(at_server + by + 20_000);
            },
            .kiss => |code| {
                h.stratum = 0;
                h.leap = 3;
                h.reference_id = code.*;
            },
            .unsynchronized => h.leap = 3,
        }
        for (&s.flight) |*f| if (f.* == null) {
            f.* = .{ .at = s.raw + there + 20_000 + back, .source = r.source, .bytes = undefined };
            h.encode(&f.*.?.bytes);
            return;
        };
    }
};
