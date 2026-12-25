//! Noise itself is tested in zig_noise, against published vectors and other implementations.
//! Here: whom the channel lets in, and what it makes of damaged input.

const std = @import("std");
const channel = @import("channel.zig");
const Channel = channel.Channel;
const KeyPair = channel.KeyPair;
const testing = std.testing;
const gpa = testing.allocator;

fn pair(n: u8) KeyPair {
    return .fromSecret(@splat(n));
}

const Two = struct {
    a: Channel,
    b: Channel,
    from_a: std.ArrayList(u8) = .empty,
    from_b: std.ArrayList(u8) = .empty,

    fn init(trust_a: []const channel.Key, trust_b: []const channel.Key) !Two {
        var a: Channel = try .init(gpa, .initiator, pair(1), trust_a, @splat(11));
        errdefer a.deinit(gpa);
        return .{ .a = a, .b = try .init(gpa, .responder, pair(2), trust_b, @splat(12)) };
    }
    fn deinit(t: *Two) void {
        t.a.deinit(gpa);
        t.b.deinit(gpa);
        t.from_a.deinit(gpa);
        t.from_b.deinit(gpa);
    }
    /// Carry everything over, `step` bytes at a time.
    fn carry(t: *Two, step: usize) channel.Error!void {
        while (t.a.out.items.len + t.b.out.items.len != 0) {
            try one(&t.a, &t.b, &t.from_a, step);
            try one(&t.b, &t.a, &t.from_b, step);
        }
    }
    fn carryOnce(t: *Two) channel.Error!void {
        try one(&t.a, &t.b, &t.from_a, 100_000);
        try one(&t.b, &t.a, &t.from_b, 100_000);
    }
    fn one(x: *Channel, y: *Channel, data: *std.ArrayList(u8), step: usize) channel.Error!void {
        const n = @min(step, x.out.items.len);
        if (n == 0) return;
        try y.receive(gpa, x.out.items[0..n], data);
        x.out.replaceRangeAssumeCapacity(0, n, &.{});
    }
};

test "two that trust each other, in pieces of any size" {
    for ([_]usize{ 1, 7, 100, 100_000 }) |step| {
        var t: Two = try .init(&.{ pair(9).public, pair(2).public }, &.{pair(1).public});
        defer t.deinit();
        try t.carry(step);
        try testing.expect(t.a.open() and t.b.open());
        const big = try gpa.alloc(u8, channel.max_data);
        defer gpa.free(big);
        @memset(big, 'x');
        try t.a.send(gpa, "hello");
        try t.a.send(gpa, big);
        try t.b.send(gpa, "");
        try t.b.send(gpa, "there");
        try testing.expect(std.mem.indexOf(u8, t.a.out.items, "hello") == null);
        try t.carry(step);
        try testing.expectEqualStrings("hello", t.from_a.items[0..5]);
        try testing.expectEqualSlices(u8, big, t.from_a.items[5..]);
        try testing.expectEqualStrings("there", t.from_b.items);
    }
}

test "a stranger is refused, and does not learn who asked" {
    var t: Two = try .init(&.{pair(9).public}, &.{pair(1).public});
    defer t.deinit();
    try testing.expectError(error.UntrustedKey, t.carry(1000));
    try testing.expect(!t.a.open() and !t.b.open());
    try testing.expectEqual(0, t.a.out.items.len);
    try testing.expect(t.b.hs.remoteStatic() == null);

    var u: Two = try .init(&.{pair(2).public}, &.{pair(9).public});
    defer u.deinit();
    try testing.expectError(error.UntrustedKey, u.carry(1000));
    try testing.expect(!u.b.open());
}

test "a message that is too long is not waited for" {
    var t: Two = try .init(&.{pair(2).public}, &.{pair(1).public});
    defer t.deinit();
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    try testing.expectError(error.ChannelFailed, t.b.receive(gpa, "\xff\xff", &data));
    var u: Two = try .init(&.{pair(2).public}, &.{pair(1).public});
    defer u.deinit();
    try u.carry(1000);
    // The longest that there can be is waited for.
    try u.b.receive(gpa, "\x80\x10", &data);
    var v: Two = try .init(&.{pair(2).public}, &.{pair(1).public});
    defer v.deinit();
    try v.carry(1000);
    try testing.expectError(error.ChannelFailed, v.b.receive(gpa, "\x80\x11", &data));
}

test "damage anywhere ends the connection" {
    var at: usize = 0;
    var ended: usize = 0;
    while (true) : (at += 1) {
        var t: Two = try .init(&.{pair(2).public}, &.{pair(1).public});
        defer t.deinit();
        // Everything that goes from a to b, with one bit of it changed.
        var passed: usize = 0;
        var said = false;
        const broke = while (true) {
            if (t.a.open() and !said) {
                said = true;
                try t.a.send(gpa, "data");
            }
            const n = t.a.out.items.len;
            if (at >= passed and at < passed + n) t.a.out.items[at - passed] ^= 0x10;
            passed += n;
            if (n + t.b.out.items.len == 0) break false;
            t.carryOnce() catch break true;
        };
        if (at >= passed) break;
        // A length made longer waits for bytes that never come.
        try testing.expect(broke or t.from_a.items.len == 0);
        ended += @intFromBool(broke);
    }
    try testing.expect(at > 100 and ended > at * 9 / 10);
}
