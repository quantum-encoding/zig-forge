//! Input nobody would send. Each target runs in two forms: seeded loops on every
//! `zig build test`, and `std.testing.fuzz` for `zig build test --fuzz`. Nothing may crash,
//! leak, or be accepted; safety checks are on.

const std = @import("std");
const builtin = @import("builtin");
const ssh = @import("zig_ssh");
const helpers = @import("testing.zig");
const recordings = @import("recordings_test.zig");

/// Debug builds do a tenth of the work.
pub const share = if (builtin.mode == std.builtin.OptimizeMode.Debug) 10 else 1;

/// Between one and four edits: flip, overwrite, delete, repeat, or enlarge a length.
pub fn mutate(random: std.Random, buf: []u8, original: []const u8) []u8 {
    @memcpy(buf[0..original.len], original);
    var len = original.len;
    for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
        if (len == 0) break;
        const at = random.uintLessThan(usize, len);
        switch (random.uintLessThan(u8, 5)) {
            0 => buf[at] ^= @as(u8, 1) << random.int(u3),
            1 => buf[at] = random.int(u8),
            2 => {
                const n = @min(len - at, random.intRangeAtMost(usize, 1, 40));
                std.mem.copyForwards(u8, buf[at .. len - n], buf[at + n .. len]);
                len -= n;
            },
            3 => {
                const n = @min(len - at, buf.len - len, random.intRangeAtMost(usize, 1, 40));
                std.mem.copyBackwards(u8, buf[at + n .. len + n], buf[at..len]);
                len += n;
            },
            else => if (len - at >= 4) std.mem.writeInt(u32, buf[at..][0..4], random.int(u32) >> random.int(u5), .big),
        }
    }
    return buf[0..len];
}

test "damaged recordings" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var buf: [8192]u8 = undefined;
    for (0..4000 / share) |i| {
        const rec = recordings.all[i % recordings.all.len];
        const bytes = mutate(random, &buf, rec.bytes);
        _ = recordings.replay(rec, bytes, random.intRangeAtMost(usize, 1, 4096)) catch continue;
    }
}

/// Past the keys, where only a peer with keys can come: any payload at all.
fn payloads(p: *Ends, random: std.Random) !void {
    var buf: [600]u8 = undefined;
    for (0..12) |_| {
        const n = random.intRangeAtMost(usize, 1, buf.len);
        random.bytes(buf[0..n]);
        buf[0] = switch (random.uintLessThan(u8, 4)) {
            0 => random.intRangeAtMost(u8, 1, 7),
            1 => random.intRangeAtMost(u8, 20, 31),
            2 => 192,
            else => buf[0],
        };
        if (n >= 5) std.mem.writeInt(u32, buf[1..5], random.uintLessThan(u32, 700), .big);
        p.client.send(buf[0..n]) catch return;
        _ = helpers.move(&p.client, &p.server, 1 << 20);
        while (p.server.next() catch return) |_| {}
        _ = helpers.move(&p.server, &p.client, 1 << 20);
        while (p.client.next() catch return) |_| {}
    }
}

const Ends = struct {
    client: ssh.Transport,
    server: ssh.Transport,

    fn run(seed: u64) !void {
        var a: helpers.Prng = .{ .seed = 1 };
        const host: ssh.keys.PrivateKey = try .fromSeed(@splat(7));
        var p: Ends = undefined;
        p.client = try .init(std.testing.allocator, .client, .{ .entropy = a.entropy(), .methods = &.{.curve25519_sha256} });
        defer p.client.deinit();
        p.server = try .init(std.testing.allocator, .server, .{ .entropy = a.entropy(), .host_key = host.signer() });
        defer p.server.deinit();
        for (0..6) |_| {
            _ = helpers.move(&p.client, &p.server, 1 << 20);
            _ = helpers.move(&p.server, &p.client, 1 << 20);
            while (try p.client.next()) |e| if (e == .host_key) try p.client.acceptHostKey();
            while (try p.server.next()) |_| {}
        }
        if (seed & 1 == 0) {
            p.client.setAuthenticated();
            p.server.setAuthenticated();
        }
        var prng: std.Random.DefaultPrng = .init(seed);
        try payloads(&p, prng.random());
    }
};

test "arbitrary messages under the right keys" {
    for (0..1000 / share) |seed| try Ends.run(seed);
}

fn fuzzStart(_: void, smith: *std.testing.Smith) anyerror!void {
    const rec = recordings.all[smith.valueRangeAtMost(u8, 0, recordings.all.len - 1)];
    var buf: [4096]u8 = undefined;
    @memcpy(buf[0..rec.bytes.len], rec.bytes);
    for (0..smith.valueRangeAtMost(u8, 1, 16)) |_| buf[smith.valueRangeLessThan(u16, 0, @intCast(rec.bytes.len))] = smith.value(u8);
    _ = recordings.replay(rec, buf[0..rec.bytes.len], 1 << 20) catch {};
}

test "fuzz: the start of a connection" {
    try std.testing.fuzz({}, fuzzStart, .{});
}
