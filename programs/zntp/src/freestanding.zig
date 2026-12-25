//! Root of the freestanding compile check: calls the whole core from exported functions.

const zntp = @import("root.zig");
const std = @import("std");

export fn zntp_check(bytes: [*]const u8, len: usize, now: i64, seed: u64) i64 {
    var prng = std.Random.DefaultPrng.init(seed);
    var c = zntp.Client.init(.{}) catch return 0;
    _ = c.add(now, false) catch return 0;
    _ = c.next(now, prng.random());
    c.sent(0, now);
    _ = c.expired(now);
    _ = c.receive(0, bytes[0..len], now, false);
    c.setPoll(8);
    const e = c.estimate(now) orelse return 0;
    var d = zntp.Discipline.init(.{});
    _ = c.learnFrequency(e.survivors);
    _ = d.update(e.unix_minus_raw, e.jitter);
    const r = zntp.nts.parseResponse(bytes[0..len]) catch return 0;
    var session = zntp.nts.Session.init(@splat(1), @splat(2), &r);
    var out: [zntp.packet.max_datagram]u8 = undefined;
    var header: [48]u8 = undefined;
    zntp.packet.Header.request(seed).encode(&header);
    _ = session.protect(&header, prng.random(), &out) catch return 0;
    _ = session.verify(bytes[0..len]);
    return c.nextWake() orelse 0;
}
