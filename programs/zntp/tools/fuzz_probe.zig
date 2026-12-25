//! For tools/fuzz_model.py: answers one question per line of standard input.
//!
//!   select <needed> <offset:distance,...>   the time a majority agrees on, or none
//!   ke <hex>                                what a key establishment answer means
//!   network <seed> <runs>                   simulated networks where the liars are a minority
//!   session <seed> <runs>                   protected exchanges, right and wrong answers mixed

const std = @import("std");
const zntp = @import("zntp");
const sim = @import("sim");
const nts = zntp.nts;
const packet = zntp.packet;
const time = zntp.time;
const Siv = std.crypto.aead.aes_siv.Aes128Siv;

pub fn main(init: std.process.Init) !void {
    var in_buf: [512 * 1024]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var r = std.Io.File.stdin().reader(init.io, &in_buf);
    var file = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const w = &file.interface;
    while (try r.interface.takeDelimiter('\n')) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const what = words.next() orelse continue;
        if (std.mem.eql(u8, what, "select")) {
            try select(w, try number(usize, &words), words.next().?);
        } else if (std.mem.eql(u8, what, "ke")) {
            try establish(w, words.next() orelse "");
        } else {
            const seed = try number(u64, &words);
            const runs = try number(u64, &words);
            for (seed..seed + runs) |n| if (std.mem.eql(u8, what, "network")) try network(n) else try session(n);
            try w.print("ok\n", .{});
        }
        try w.flush();
    }
}

fn number(comptime T: type, words: anytype) !T {
    return std.fmt.parseInt(T, words.next().?, 10);
}

fn select(w: *std.Io.Writer, need: usize, text: []const u8) !void {
    var list: [16]zntp.select.Candidate = undefined;
    var n: usize = 0;
    var clocks = std.mem.tokenizeScalar(u8, text, ',');
    while (clocks.next()) |c| : (n += 1) {
        const colon = std.mem.indexOfScalar(u8, c, ':').?;
        list[n] = .{ .id = n, .offset = try std.fmt.parseFloat(f64, c[0..colon]), .distance = try std.fmt.parseFloat(f64, c[colon + 1 ..]), .jitter = 1e-6, .stratum = 1 };
    }
    if (zntp.select.select(list[0..n], need)) |s| try w.print("{d} {d}\n", .{ s.offset, s.truechimers }) else try w.print("none\n", .{});
}

fn establish(w: *std.Io.Writer, hex: []const u8) !void {
    var buf: [256 * 1024]u8 = undefined;
    const r = nts.parseResponse(try std.fmt.hexToBytes(&buf, hex)) catch |e| return w.print("{t}\n", .{e});
    try w.print("ok port={d} server={s}", .{ r.port orelse 0, r.server orelse "-" });
    for (r.cookies[0..r.cookie_count]) |c| try w.print(" {x}", .{c.slice()});
    try w.print("\n", .{});
}

/// Fewer than half of the servers are wrong, in any way; whatever they do, the clock must end up
/// as close to the truth as the honest ones' paths allow, and stay there.
fn network(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const s_ns = time.ns_per_s;
    const n = random.intRangeAtMost(usize, 3, 9);
    const bad = random.uintAtMost(usize, (n - 1) / 2);
    var servers: [9]sim.Server = undefined;
    var allowed: i64 = 0;
    for (servers[0..n], 0..) |*v, i| {
        // With paths much longer one way than the other the honest ones do not agree either.
        const one_way = random.intRangeAtMost(i64, 100_000, 80_000_000);
        v.* = .{
            .out = one_way + @divFloor(one_way * random.intRangeAtMost(i64, -20, 20), 100),
            .back = one_way,
            .noise = random.intRangeAtMost(u32, 0, 3_000_000),
            .loss = random.uintAtMost(u8, 15),
        };
        if (i < bad) {
            const size = std.math.pow(f64, 10, random.float(f64) * 14 + 4) * @as(f64, if (random.boolean()) 1 else -1);
            v.behaviour = switch (random.uintLessThan(u8, 8)) {
                0 => .silent,
                1 => .{ .kiss = &.{ 'D', 'E', 'N', 'Y' } },
                2 => .{ .kiss = &.{ 'R', 'A', 'T', 'E' } },
                3 => .unsynchronized,
                4 => .{ .honest_until = random.intRangeAtMost(i64, 0, 3600 * s_ns) },
                5 => .{ .ramp = random.floatNorm(f64) * 1e-4 },
                else => .{ .liar = @intFromFloat(size) },
            };
        } else allowed = @max(allowed, v.out + v.back + v.noise);
    }
    // Together, for liars that agree with each other.
    if (random.boolean()) for (servers[1..n]) |*v| if (v.behaviour == .liar and servers[0].behaviour == .liar) {
        v.behaviour = servers[0].behaviour;
    };
    random.shuffle(sim.Server, servers[0..n]);
    const truth = (time.default_floor + random.intRangeLessThan(i64, 0, 40 * 365) * 86_400) * s_ns;
    const wall = if (random.boolean()) random.intRangeAtMost(i64, 0, 1 << 62) else truth + random.intRangeAtMost(i64, -s_ns, s_ns);
    var s = try sim.Sim.init(servers[0..n], truth, wall, .{}, .{ .step_only = random.uintLessThan(u8, 4) == 0 }, seed);
    s.drift = random.floatNorm(f64) * 50e-6;
    errdefer for (servers[0..n], s.client.sources[0..n]) |v, c| {
        const e = c.filter.evaluate(s.raw, s.client.frequency, s.client.frequency_unsure, 1e-6) orelse continue;
        std.debug.print("  {any}: {d} samples, off by {d:.4}, dispersion {d:.4}, jitter {d:.4}, age {d:.0}, poll {d}\n", .{ v.behaviour, e.samples, time.toSeconds(e.server_minus_raw -| (s.truth() - s.raw)), e.dispersion, e.jitter, time.toSeconds(s.raw - e.at), c.poll });
    };
    errdefer std.debug.print("network {d}: {d} servers, {d} wrong, drift {d}, learnt {d}: off by {d} s, {d} steps, allowed {d} s\n{any}\n", .{ seed, n, bad, s.drift, s.client.frequency, time.toSeconds(s.wallError()), s.steps, time.toSeconds(allowed), servers[0..n] });
    s.run(120 * s_ns);
    if (s.steps == 0 and @abs(s.wallError()) > 2 * s_ns) return error.NotCorrected;
    // What is still being slewed or too small to step, and what the oscillator gains between two
    // polls while its error is not known.
    const gained = time.fromSeconds(@abs(s.drift) * 2.2 * 1024);
    for (1..25) |k| {
        s.run((120 + @as(i64, @intCast(k)) * 600) * s_ns);
        // Liars inside the first estimate's own bound of 1 s may shift the first step by that much;
        // it is slewed away at 500 ppm, less what the oscillator is off by.
        const first = @max(0, s_ns - @as(i64, @intCast(k)) * 600 * 300_000);
        const left = gained + first + @as(i64, if (k > 3 and !s.discipline.options.step_only) 20_000_000 else 150_000_000);
        if (@abs(s.wallError()) > allowed + left + time.fromSeconds(claimed(&s))) return error.ClockWrong;
        // On the way from nothing to the true one, give or take what noise does to a slope.
        const learnt = s.client.frequency;
        if (learnt < @min(0, s.drift) - 25e-6 or learnt > @max(0, s.drift) + 25e-6) return error.FrequencyWrong;
    }
    if (s.steps > 1 and !s.discipline.options.step_only) return error.SteppedAgain;
}

/// The largest part of an honest server's own error bound that comes from its samples' age and scatter.
fn claimed(s: *const sim.Sim) f64 {
    var most: f64 = 0;
    for (s.servers, s.client.sources[0..s.servers.len]) |v, c| if (v.behaviour == .honest) {
        const e = c.filter.evaluate(s.raw, s.client.frequency, s.client.frequency_unsure, 1e-6) orelse continue;
        most = @max(most, e.dispersion + e.jitter);
    };
    return @min(most, 1);
}

fn session(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var c2s: nts.Key = undefined;
    var s2c: nts.Key = undefined;
    random.bytes(&c2s);
    random.bytes(&s2c);
    var first: nts.Response = .{ .cookie_count = random.intRangeAtMost(usize, 1, nts.max_cookies) };
    const cookie_len = 4 * random.intRangeAtMost(u16, 3, nts.max_cookie_len / 4);
    for (first.cookies[0..first.cookie_count]) |*c| {
        c.len = cookie_len;
        random.bytes(c.bytes[0..cookie_len]);
    }
    var s: nts.Session = .init(c2s, s2c, &first);
    var held = first.cookie_count;
    var used: [64][nts.max_cookie_len]u8 = undefined;
    for (0..40) |round| {
        var header: [packet.header_len]u8 = undefined;
        packet.Header.request(random.int(u64) | 1).encode(&header);
        var buf: [packet.max_datagram]u8 = undefined;
        const request = s.protect(&header, random, &buf) catch return if (held == 0) {} else error.CookieLost;
        if (held == 0) return error.CookieFromNowhere;
        held -= 1;

        // The server's side: open the request as RFC 8915 section 5.7 says.
        var unique: ?[]const u8 = null;
        var asked: usize = 0;
        var cookie: []const u8 = "";
        var opened = false;
        var it: packet.Fields = .{ .bytes = request, .pos = packet.header_len };
        while (try it.next()) |f| switch (f.type) {
            0x0104 => unique = f.body,
            0x0204 => cookie = f.body,
            0x0304 => asked += 1,
            0x0404 => {
                try Siv.decrypt(&.{}, &.{}, f.body[20..36].*, request[0..f.start], f.body[4..20], c2s);
                opened = true;
            },
            else => return error.UnknownField,
        };
        if (!opened or unique.?.len < 32 or cookie.len != cookie_len) return error.BadRequest;
        for (used[0..round]) |u| if (std.mem.eql(u8, u[0..cookie_len], cookie)) return error.CookieTwice;
        @memcpy(used[round][0..cookie_len], cookie);

        for (0..random.uintLessThan(usize, 5)) |_| {
            var inner: [2048]u8 = undefined;
            var inner_len: usize = 0;
            var fresh: usize = 0;
            const send = random.uintAtMost(usize, asked + 1);
            for (0..send) |_| {
                if (inner_len + 4 + cookie_len > 900) break;
                var body: [nts.max_cookie_len]u8 = undefined;
                random.bytes(body[0..cookie_len]);
                const kind: u16 = if (random.uintLessThan(u8, 10) == 0) 0x0999 else 0x0204;
                inner_len = field(&inner, inner_len, kind, body[0..cookie_len]);
                fresh += @intFromBool(kind == 0x0204);
            }
            var answer: [packet.max_datagram + 800]u8 = undefined;
            random.bytes(answer[0..packet.header_len]);
            var len: usize = packet.header_len;
            // What makes the answer wrong, if anything.
            const flaw = random.uintLessThan(u8, 9);
            if (random.boolean()) len = field(&answer, len, 0x0777, &@as([24]u8, @splat(7)));
            var id: [32]u8 = unique.?[0..32].*;
            if (flaw == 1) id[random.uintLessThan(usize, 32)] ^= 1;
            if (flaw != 2) len = field(&answer, len, 0x0104, &id);
            if (flaw == 3) len = field(&answer, len, 0x0104, &id);
            var body: [1200]u8 = undefined;
            std.mem.writeInt(u16, body[0..2], 16, .big);
            std.mem.writeInt(u16, body[2..4], @intCast(16 + inner_len), .big);
            random.bytes(body[4..20]);
            var tag: [16]u8 = undefined;
            Siv.encrypt(body[36..][0..inner_len], &tag, inner[0..inner_len], answer[0..len], body[4..20], if (flaw == 4) c2s else s2c);
            body[20..36].* = tag;
            const sealed_from = len;
            if (flaw != 5) len = field(&answer, len, 0x0404, body[0 .. 36 + std.mem.alignForward(usize, inner_len, 4)]);
            if (flaw == 6) answer[random.uintLessThan(usize, sealed_from)] ^= @as(u8, 1) << random.int(u3);
            if (flaw == 7) len -= 4 * random.intRangeAtMost(usize, 1, 5);
            if (len > packet.max_datagram) continue;
            const kissing = answer[1] == 0;
            const want: nts.Verdict = switch (flaw) {
                0, 8 => .authentic,
                5 => if (kissing) .kiss else .bad,
                else => .bad,
            };
            const got = s.verify(answer[0..len]);
            errdefer std.debug.print("session {d}, round {d}, flaw {d}: {t}, not {t}\n", .{ seed, round, flaw, got, want });
            if (got != want) return error.WrongVerdict;
            if (got == .authentic) {
                held = @min(held + fresh, nts.max_cookies);
                if (s.verify(answer[0..len]) != .bad) return error.TakenTwice;
                break;
            }
            if (s.count != held) return error.CookiesChanged;
        }
        if (s.count != held) return error.CookiesMiscounted;
    }
}

fn field(out: []u8, at: usize, kind: u16, body: []const u8) usize {
    std.mem.writeInt(u16, out[at..][0..2], kind, .big);
    std.mem.writeInt(u16, out[at + 2 ..][0..2], @intCast(body.len + 4), .big);
    @memcpy(out[at + 4 ..][0..body.len], body);
    return at + 4 + body.len;
}
