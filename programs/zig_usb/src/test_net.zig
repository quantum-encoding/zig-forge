//! Ethernet over USB: the formats, against bytes written out by hand and against hostile ones.

const std = @import("std");
const usb = @import("root.zig");
const sim = @import("testing/sim.zig");
const Bench = @import("testing/bench.zig").Bench;
const net = usb.net_frames;
const rndis = net.rndis;
const testing = std.testing;

fn le(comptime words: []const u32) [words.len * 4]u8 {
    return leOf(words.len, words[0..words.len].*);
}

fn leOf(comptime n: usize, words: [n]u32) [n * 4]u8 {
    var b: [n * 4]u8 = undefined;
    for (words, 0..) |w, i| std.mem.writeInt(u32, b[4 * i ..][0..4], w, .little);
    return b;
}

test "address: of one card, from text and from bytes" {
    try testing.expectEqual([6]u8{ 0x40, 0x54, 0, 0x12, 0x34, 0xab }, net.addressFromText("4054001234aB").?);
    for ([_][]const u8{ "", "4054001234a", "4054001234abc", "40:54:00:12:", "4054001234ag", "4054001234 b", "+054001234ab", "010000000001", "ffffffffffff", "000000000000" }) |t|
        try testing.expectEqual(null, net.addressFromText(t));
    try testing.expectEqual(null, net.cardAddress(&.{ 2, 0, 0, 0, 0 }));
    try testing.expectEqual(null, net.cardAddress(&.{ 2, 0, 0, 0, 0, 1, 0 }));
    try testing.expect(net.cardAddress(&.{ 2, 0, 0, 0, 0, 1 }) != null);
}

test "a transfer that fills its last packet needs an empty one" {
    try testing.expect(net.needsEmptyPacket(1024, 512));
    try testing.expect(!net.needsEmptyPacket(1023, 512));
    try testing.expect(!net.needsEmptyPacket(1514, 64));
    try testing.expect(net.needsEmptyPacket(1024, 1024));
    try testing.expect(!net.needsEmptyPacket(1024, 0));
}

const cdc_header = [_]u8{ 5, 0x24, 0, 0x10, 1 };
const cdc_union = [_]u8{ 5, 0x24, 6, 2, 3 };
const cdc_ether = [_]u8{ 13, 0x24, 15, 7, 0, 0, 0, 0, 0xea, 5, 0, 0, 0 };

fn function(body: []const u8) ?net.ecm.Function {
    const s: usb.descriptor.Setting = .{
        .interface = .{ .number = 2, .alternate = 0, .endpoint_count = 1, .class = 2, .subclass = 6, .protocol = 0, .string = 0 },
        .body = body,
    };
    return net.ecm.Function.parse(&s);
}

test "ecm: the class descriptors" {
    const want: net.ecm.Function = .{ .data_interface = 3, .address_string = 7 };
    try testing.expectEqual(want, function(&(cdc_header ++ cdc_union ++ cdc_ether)).?);
    // Another order, an endpoint and a descriptor nobody knows between them.
    try testing.expectEqual(want, function(&(cdc_ether ++ [_]u8{ 7, 5, 0x81, 3, 16, 0, 9 } ++ [_]u8{ 2, 0x24 } ++ [_]u8{ 4, 0x24, 0x77, 0 } ++ cdc_union)).?);
    try testing.expectEqual(null, function(&cdc_union));
    try testing.expectEqual(null, function(&cdc_ether));
    try testing.expectEqual(null, function(&(cdc_union ++ cdc_union ++ cdc_ether)));
    try testing.expectEqual(null, function(&(cdc_union ++ cdc_ether ++ cdc_ether)));
    try testing.expectEqual(null, function(&(cdc_union ++ cdc_ether ++ [_]u8{9})));
    const Case = struct { usize, u8 };
    for ([_]Case{
        .{ 0, 4 }, // the union is too short, and what follows is out of step
        .{ 3, 1 }, // another interface's union
        .{ 4, 2 }, // data and control are one
        .{ 5 + 3, 0 }, // no address
        .{ 5 + 8, 0xe9 }, // 1513 bytes
        .{ 5 + 9, 0 },
    }) |c| {
        var b = cdc_union ++ cdc_ether;
        b[c[0]] = c[1];
        try testing.expectEqual(null, function(&b));
    }
    try testing.expectEqual(null, function(&([_]u8{ 4, 0x24, 6, 2 } ++ cdc_ether)));
    try testing.expectEqual(null, function(&(cdc_union ++ [_]u8{ 12, 0x24, 15, 7, 0, 0, 0, 0, 0xea, 5, 0, 0 })));
}

test "ecm: a transfer is a frame" {
    const b: [2000]u8 = @splat(0);
    for ([_]usize{ 14, 60, 1514, 1518 }) |n| try testing.expectEqual(n, net.ecm.frame(b[0..n]).?.len);
    for ([_]usize{ 0, 1, 13, 1519, 2000 }) |n| try testing.expectEqual(null, net.ecm.frame(b[0..n]));
}

test "ecm: link and speed" {
    try testing.expectEqual(net.ecm.News{ .link = true }, net.ecm.news(&.{ 0xa1, 0, 1, 0, 2, 0, 0, 0 }, 2).?);
    try testing.expectEqual(net.ecm.News{ .link = false }, net.ecm.news(&.{ 0xa1, 0, 0, 0, 2, 0, 0, 0 }, 2).?);
    const speed = [_]u8{ 0xa1, 0x2a, 0, 0, 2, 0, 8, 0, 0, 0xca, 0x9a, 0x3b, 0, 0xe1, 0xf5, 5 };
    try testing.expectEqual(net.ecm.News{ .speed = .{ .down = 1_000_000_000, .up = 100_000_000 } }, net.ecm.news(&speed, 2).?);
    try testing.expectEqual(null, net.ecm.news(speed[0..15], 2));
    try testing.expectEqual(null, net.ecm.news(&speed, 3));
    try testing.expectEqual(null, net.ecm.news(&.{ 0xa1, 0, 1, 0, 2, 1, 0, 0 }, 2));
    try testing.expectEqual(null, net.ecm.news(&.{ 0xa1, 0, 1, 0, 2, 0, 0 }, 2));
    try testing.expectEqual(null, net.ecm.news(&.{ 0x21, 0, 1, 0, 2, 0, 0, 0 }, 2));
    try testing.expectEqual(null, net.ecm.news(&.{ 0xa1, 0x20, 1, 0, 2, 0, 0, 0 }, 2));
    var short = speed;
    short[6] = 4;
    try testing.expectEqual(null, net.ecm.news(&short, 2));
}

test "rndis: the questions, word for word" {
    var b: [rndis.max_question]u8 = @splat(0xee);
    try testing.expectEqualSlices(u8, &le(&.{ 2, 24, 9, 1, 0, 16384 }), rndis.initialize(&b, 9, 16384));
    try testing.expectEqualSlices(u8, &le(&.{ 4, 28, 10, 0x0101_0102, 0, 0, 0 }), rndis.query(&b, 10, rndis.Oid.current_address));
    try testing.expectEqualSlices(u8, &le(&.{ 5, 32, 11, 0x0001_010e, 4, 20, 0, 13 }), rndis.set(&b, 11, rndis.Oid.packet_filter, rndis.Filter.directed | rndis.Filter.all_multicast | rndis.Filter.broadcast));
    try testing.expectEqualSlices(u8, &le(&.{ 8, 12, 12 }), rndis.keepalive(&b, 12));
    try testing.expectEqualSlices(u8, &le(&.{ 0x8000_0008, 16, 13, 0 }), rndis.keepaliveAnswer(&b, 13));
    try testing.expectEqualSlices(u8, &le(&.{ 3, 12, 14 }), rndis.halt(&b, 14));
}

const init_done = [_]u32{ 0x8000_0002, 52, 9, 0, 1, 0, 1, 0, 1, 1580, 0, 0, 0 };
const address_done = [_]u32{ 0x8000_0004, 30, 10, 0, 6, 16, 0x1200_5440, 0xab34 };

test "rndis: the answers" {
    try testing.expectEqual(rndis.Answer{ .initialized = .{ .id = 9, .max_transfer = 1580 } }, rndis.answer(&le(&init_done)).?);
    const a = le(&address_done);
    const v = rndis.answer(&a).?.value;
    try testing.expectEqual(10, v.id);
    try testing.expectEqualSlices(u8, &.{ 0x40, 0x54, 0, 0x12, 0x34, 0xab }, v.value);
    try testing.expectEqual(rndis.Answer{ .set = .{ .id = 11 } }, rndis.answer(&le(&.{ 0x8000_0005, 16, 11, 0 })).?);
    try testing.expectEqual(rndis.Answer{ .alive = .{ .id = 12 } }, rndis.answer(&le(&.{ 0x8000_0008, 16, 12, 0 })).?);
    try testing.expectEqual(rndis.Answer{ .asks_alive = .{ .id = 5 } }, rndis.answer(&le(&.{ 8, 12, 5 })).?);
    try testing.expectEqual(rndis.Answer{ .link = true }, rndis.answer(&le(&.{ 7, 20, 0x4001_000b, 0, 0 })).?);
    try testing.expectEqual(rndis.Answer{ .link = false }, rndis.answer(&le(&.{ 7, 20, 0x4001_000c, 0, 0 })).?);
    try testing.expectEqual(rndis.Answer.other, rndis.answer(&le(&.{ 7, 20, 0x4001_0013, 0, 0 })).?);
    try testing.expectEqual(rndis.Answer.other, rndis.answer(&le(&.{ 0x8000_0006, 16, 0, 0 })).?);
    // A no is a no, however short what follows it.
    for ([_]u32{ 2, 4, 5, 8 }) |k| {
        var b = le(&.{ 0x8000_0000, 16, 3, 0xc000_00bb });
        b[0] = @intCast(k);
        try testing.expectEqual(rndis.Answer{ .refused = .{ .id = 3, .status = 0xc000_00bb } }, rndis.answer(&b).?);
    }
    // No value at all is an answer, wherever its offset points.
    try testing.expectEqual(0, rndis.answer(&le(&.{ 0x8000_0004, 24, 1, 0, 0, 0xffff_ffff })).?.value.value.len);
}

/// `words` with one of them changed.
fn with(comptime words: []const u32, at: usize, v: u32) [words.len * 4]u8 {
    var b = le(words);
    std.mem.writeInt(u32, b[4 * at ..][0..4], v, .little);
    return b;
}

test "rndis: answers that do not hold together" {
    const Case = struct { usize, u32 };
    for ([_]Case{ .{ 1, 53 }, .{ 1, 40 }, .{ 1, 11 }, .{ 1, 0 }, .{ 1, 0xffff_ffff }, .{ 4, 2 }, .{ 7, 1 }, .{ 9, 1557 } }) |c|
        try testing.expectEqual(null, rndis.answer(&with(&init_done, c[0], c[1])));
    try testing.expect(rndis.answer(&with(&init_done, 9, 1558)) != null);
    try testing.expect(rndis.answer(&with(&init_done, 1, 44)) != null);
    // The value: before the end of the fixed part, past the message (though not past the bytes), past everything, round the corner.
    for ([_]Case{ .{ 5, 15 }, .{ 5, 0 }, .{ 5, 17 }, .{ 4, 7 }, .{ 4, 0xffff_ffff }, .{ 5, 0xffff_fff8 }, .{ 5, 0xffff_fffe }, .{ 1, 23 }, .{ 1, 29 } }) |c|
        try testing.expectEqual(null, rndis.answer(&with(&address_done, c[0], c[1])));
    const b = le(&.{ 0x8000_0005, 15, 11, 0 });
    try testing.expectEqual(null, rndis.answer(&b));
    for (0..12) |n| try testing.expectEqual(null, rndis.answer(b[0..n]));
}

/// A message with `frame` in it, `gap` bytes after the header and `tail` bytes behind.
fn packet(out: *std.ArrayList(u8), frame: []const u8, gap: u32, tail: u32) !void {
    var h = rndis.header(@intCast(frame.len));
    std.mem.writeInt(u32, h[4..8], @intCast(44 + gap + frame.len + tail), .little);
    std.mem.writeInt(u32, h[8..12], 36 + gap, .little);
    try out.appendSlice(gpa, &h);
    try out.appendNTimes(gpa, 0xaa, gap);
    try out.appendSlice(gpa, frame);
    try out.appendNTimes(gpa, 0xbb, tail);
}

test "the control requests" {
    const Setup = usb.hcd.Setup;
    try testing.expectEqual(Setup{ .request_type = 0x21, .request = 0, .value = 0, .index = 2, .length = 24 }, usb.request.sendEncapsulated(2, 24));
    try testing.expectEqual(Setup{ .request_type = 0xa1, .request = 1, .value = 0, .index = 2, .length = 1025 }, usb.request.getEncapsulated(2, 1025));
    try testing.expectEqual(Setup{ .request_type = 0x21, .request = 0x43, .value = 14, .index = 2, .length = 0 }, usb.request.setPacketFilter(2, net.ecm.Filter.directed | net.ecm.Filter.all_multicast | net.ecm.Filter.broadcast));
}

test "rndis: the header before a frame" {
    try testing.expectEqualSlices(u8, &le(&.{ 1, 104, 36, 60, 0, 0, 0, 0, 0, 0, 0 }), &rndis.header(60));
}

test "rndis: the frames of a transfer" {
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(testing.allocator);
    const one: [60]u8 = @splat(1);
    const two: [1518]u8 = @splat(2);
    const three: [14]u8 = @splat(3);
    try packet(&b, &one, 0, 0);
    try packet(&b, &two, 20, 2);
    try packet(&b, &three, 0, 6);
    try b.append(testing.allocator, 0);
    var f: rndis.Frames = .{ .rest = b.items };
    try testing.expectEqualSlices(u8, &one, f.next().?);
    try testing.expectEqualSlices(u8, &two, f.next().?);
    try testing.expectEqualSlices(u8, &three, f.next().?);
    try testing.expectEqual(null, f.next());
    try testing.expectEqual(null, f.next());
    try testing.expectEqual(0, f.refused);
}

test "rndis: a bad frame is left out, a bad message ends the transfer" {
    const good: [60]u8 = @splat(7);
    const Case = struct { usize, u32, u32 };
    // Which word of the middle message is changed, to what, and how many frames still come.
    for ([_]Case{
        .{ 2, 35, 2 },          .{ 2, 37, 2 }, .{ 2, 0, 2 },  .{ 2, 0xffff_ffff, 2 }, .{ 2, 0xffff_fff8, 2 },
        .{ 3, 61, 2 },          .{ 3, 13, 2 }, .{ 3, 0, 2 },  .{ 3, 0xffff_ffff, 2 }, .{ 3, 0xffff_ffdc, 2 },
        .{ 0, 2, 1 },           .{ 0, 0, 1 },  .{ 1, 43, 1 }, .{ 1, 0, 1 },           .{ 1, 209, 1 },
        .{ 1, 0xffff_ffff, 1 },
    }) |c| {
        errdefer std.debug.print("word {d} = {x}\n", .{ c[0], c[1] });
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(testing.allocator);
        for (0..3) |_| try packet(&b, &good, 0, 0);
        std.mem.writeInt(u32, b.items[104 + 4 * c[0] ..][0..4], c[1], .little);
        var f: rndis.Frames = .{ .rest = b.items };
        var n: u32 = 0;
        while (f.next()) |x| : (n += 1) try testing.expectEqualSlices(u8, &good, x);
        try testing.expectEqual(c[2], n);
        try testing.expectEqual(1, f.refused);
    }
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    const over: [1519]u8 = @splat(0);
    try packet(&long, &over, 0, 0);
    var f: rndis.Frames = .{ .rest = long.items };
    try testing.expectEqual(null, f.next());
    try testing.expectEqual(1, f.refused);
}

fn inside(part: []const u8, whole: []const u8) bool {
    const a = @intFromPtr(part.ptr);
    const b = @intFromPtr(whole.ptr);
    return a >= b and a + part.len <= b + whole.len;
}

/// Numbers that hurt more often than chance would bring them.
fn number(r: std.Random, near: u32) u32 {
    return switch (r.uintLessThan(u8, 5)) {
        0 => r.int(u32),
        1 => @as(u32, 0) -% r.uintLessThan(u32, 64),
        2 => r.uintLessThan(u32, 64),
        3 => near +% r.uintLessThan(u32, 9) -% 4,
        else => near,
    };
}

test "hostile: whatever comes, a frame and a value lie in what came, and it ends" {
    var prng: std.Random.DefaultPrng = .init(0x75736e65);
    const r = prng.random();
    var store: [4096]u8 = undefined;
    var frames: usize = 0;
    var values: usize = 0;
    for (0..200_000) |_| {
        const b = store[0..r.uintAtMost(usize, store.len / 8)];
        r.bytes(b);
        var at: usize = 0;
        while (at + 44 <= b.len) {
            const len = 44 + r.uintLessThan(u32, 120);
            for ([_]u32{ 1, len, 36, len - 44 }, 0..) |v, i| std.mem.writeInt(u32, b[at + 4 * i ..][0..4], if (r.uintLessThan(u8, 8) == 0) number(r, v) else v, .little);
            at += len;
        }
        var f: rndis.Frames = .{ .rest = b };
        var steps: usize = 0;
        var end = @intFromPtr(b.ptr);
        while (f.next()) |x| {
            steps += 1;
            try testing.expect(inside(x, b) and x.len >= net.min_frame and x.len <= net.max_frame);
            try testing.expect(@intFromPtr(x.ptr) >= end + rndis.header_len);
            end = @intFromPtr(x.ptr) + x.len;
        }
        try testing.expect(steps + f.refused <= b.len / rndis.header_len);
        frames += steps;

        if (b.len >= 24) {
            const kinds = [_]u32{ 0x8000_0002, 0x8000_0004, 0x8000_0005, 0x8000_0008, 7, 8 };
            const len: u32 = @intCast(b.len);
            for ([_]u32{ kinds[r.uintLessThan(usize, kinds.len)], len, 1, 0, len - 24, 16 }, 0..) |v, i|
                std.mem.writeInt(u32, b[4 * i ..][0..4], if (r.uintLessThan(u8, 6) == 0) number(r, v) else v, .little);
        }
        if (rndis.answer(b)) |a| switch (a) {
            .value => |v| if (v.value.len > 0) {
                try testing.expect(inside(v.value, b[24..]));
                values += 1;
            },
            else => {},
        };
        _ = net.ecm.news(b, 1);
        _ = function(b);
    }
    // The test would be worth nothing if nearly all were refused at the door.
    try testing.expect(frames > 100_000 and values > 5_000);
}

// An adapter as they are sold: a configuration of the maker's own, then ECM, whose data interface has
// its endpoints in setting 1.
const card_device = blk: {
    var d = sim.deviceDescriptor(0x210, 0, 64, 0x1234, 0x5678, 0);
    d[17] = 2;
    break :blk d;
};
const maker_config = [_]u8{ 9, 2, 32, 0, 1, 1, 0, 0x80, 50, 9, 4, 0, 0, 2, 0xff, 0xff, 0, 0, 7, 5, 0x81, 2, 0, 2, 0, 7, 5, 2, 2, 0, 2, 0 };
const control_if = [_]u8{ 9, 4, 2, 0, 1, 2, 6, 0, 0 } ++ cdc_header ++ cdc_union ++ cdc_ether;
const notify_ep = [_]u8{ 7, 5, 0x83, 3, 16, 0, 8 };
const data_0 = [_]u8{ 9, 4, 3, 0, 0, 10, 0, 0, 0 };
const data_1 = [_]u8{ 9, 4, 3, 1, 2, 10, 0, 0, 0, 7, 5, 0x81, 2, 0, 2, 0, 7, 5, 2, 2, 0, 2, 0 };

/// `body`: a pointer to an array.
fn config(interfaces: u8, body: anytype) [9 + body.len]u8 {
    return [_]u8{ 9, 2, 9 + body.len, 0, interfaces, 2, 0, 0x80, 50 } ++ body.*;
}

const ecm_config = config(2, &(control_if ++ notify_ep ++ data_0 ++ data_1));

fn planned(bytes: []const u8, out: *[usb.enumeration.max_binds]usb.enumeration.Bind) ![]usb.enumeration.Bind {
    return usb.enumeration.plan(try usb.descriptor.Configuration.parse(bytes), .high, true, out);
}

test "plan: a network card, its two interfaces and the setting that has the endpoints" {
    var out: [usb.enumeration.max_binds]usb.enumeration.Bind = undefined;
    // The data interface before the control interface, too.
    for ([_][]const u8{ &ecm_config, &config(2, &(data_0 ++ data_1 ++ control_if ++ notify_ep)) }) |c| {
        const p = try planned(c, &out);
        try testing.expectEqual(1, p.len);
        try testing.expectEqual(.network, p[0].kind);
        try testing.expectEqual(2, p[0].interface.number);
        try testing.expectEqual(3, p[0].data.?.interface);
        try testing.expectEqual(1, p[0].data.?.alternate);
        try testing.expectEqual([3]u8{ 0x81, 2, 0x83 }, [3]u8{ p[0].in.address, p[0].out.?.address, p[0].notify.?.address });
        try testing.expectEqual(7, p[0].address_string);
    }
    // Nobody asked for network cards.
    try testing.expectEqual(0, usb.enumeration.plan(try usb.descriptor.Configuration.parse(&ecm_config), .high, false, &out).len);
}

test "plan: a card without a way to tell of its link is one, a card without endpoints is none" {
    var out: [usb.enumeration.max_binds]usb.enumeration.Bind = undefined;
    var quiet = control_if;
    quiet[4] = 0;
    try testing.expectEqual(null, (try planned(&config(2, &(quiet ++ data_0 ++ data_1)), &out))[0].notify);
    // Its endpoint has no packet size: it is not listened to.
    var zero = notify_ep;
    zero[4] = 0;
    try testing.expectEqual(null, (try planned(&config(2, &(control_if ++ zero ++ data_0 ++ data_1)), &out))[0].notify);

    try testing.expectEqual(0, (try planned(&config(2, &(control_if ++ notify_ep ++ data_0)), &out)).len);
    try testing.expectEqual(0, (try planned(&config(1, &(control_if ++ notify_ep)), &out)).len);
    const Case = struct { usize, u8 };
    for ([_]Case{
        .{ 5, 0xff }, // no data class
        .{ 16 + 2, 0x82 }, // two ways in
        .{ 9 + 4, 1 }, // a size no pipe has at this speed
        .{ 16 + 4, 1 },
        .{ 9 + 2, 0x83 }, // the endpoint that tells of the link, once more
    }) |c| {
        var d = data_1;
        d[c[0]] = c[1];
        errdefer std.debug.print("byte {d} = {x}\n", .{ c[0], c[1] });
        try testing.expectEqual(0, (try planned(&config(2, &(control_if ++ notify_ep ++ data_0 ++ d)), &out)).len);
    }
    // Not Ethernet: a modem.
    var modem = control_if;
    modem[6] = 2;
    try testing.expectEqual(0, (try planned(&config(2, &(modem ++ notify_ep ++ data_0 ++ data_1)), &out)).len);
}

test "plan: one data interface has one card, and one card no interface of another driver" {
    var out: [usb.enumeration.max_binds]usb.enumeration.Bind = undefined;
    var second = control_if;
    second[2] = 4;
    second[9 + 5 + 3] = 4;
    var other = notify_ep;
    other[2] = 0x84;
    const p = try planned(&config(3, &(control_if ++ notify_ep ++ data_0 ++ data_1 ++ second ++ other)), &out);
    try testing.expectEqual(1, p.len);
    try testing.expectEqual(2, p[0].interface.number);

    // Interface 3 is a disk in setting 0 and calls itself a card's data in setting 1.
    const disk = [_]u8{ 9, 4, 3, 0, 2, 8, 6, 0x50, 0, 7, 5, 0x85, 2, 0, 2, 0, 7, 5, 6, 2, 0, 2, 0 };
    const q = try planned(&config(2, &(disk ++ data_1 ++ control_if ++ notify_ep)), &out);
    try testing.expectEqual(1, q.len);
    try testing.expectEqual(.storage, q[0].kind);
    // The other way round: the card is first, and the disk has nothing.
    const t = try planned(&config(2, &(control_if ++ notify_ep ++ disk ++ data_1)), &out);
    try testing.expectEqual(1, t.len);
    try testing.expectEqual(.network, t[0].kind);
}

test "plan: of two data interfaces a card has the one that it names" {
    var out: [usb.enumeration.max_binds]usb.enumeration.Bind = undefined;
    const foreign = [_]u8{ 9, 4, 5, 0, 2, 10, 0, 0, 0, 7, 5, 0x86, 2, 0, 2, 0, 7, 5, 7, 2, 0, 2, 0 };
    const p = try planned(&config(3, &(foreign ++ control_if ++ notify_ep ++ data_0 ++ data_1)), &out);
    try testing.expectEqual(1, p.len);
    try testing.expectEqual(0x81, p[0].in.address);
}

const gpa = testing.allocator;
const card_text = "02500000ab01";
const card_strings = [_][]const u8{ &.{ 4, 3, 9, 4 }, "", "", "", "", "", "", card_text };

/// An adapter: what is put into `wire` comes in, what is sent arrives in `got`. Lists hold each
/// frame with its length before it.
const Card = struct {
    std_: sim.Standard = .{ .device = &card_device, .configurations = &.{ &maker_config, &ecm_config }, .strings = &card_strings },
    /// The first so many of SET_INTERFACE are not taken.
    refuse: usize = 0,
    alternate: ?u16 = null,
    filter: ?u16 = null,
    knows_filter: bool = true,
    wire: std.ArrayList(u8) = .empty,
    at: usize = 0,
    /// What is left of the frame that is coming in, and whether an empty packet has to end it.
    left: usize = 0,
    empty: bool = false,
    got: std.ArrayList(u8) = .empty,
    part: std.ArrayList(u8) = .empty,
    got_count: usize = 0,
    /// Takes nothing.
    holds: bool = false,
    /// Takes frames, and not the empty packet after one.
    holds_empty: bool = false,
    stall_in: usize = 0,
    stall_out: usize = 0,
    /// Transfers lost on the wire.
    lose_in: usize = 0,
    lose_out: usize = 0,
    news: std.ArrayList(u8) = .empty,
    news_len: usize = 8,
    news_fail: usize = 0,
    phone: ?Phone = null,

    const vtable: sim.Device.VTable = .{ .control = control, .in = in, .out = out };

    fn device(self: *Card) sim.Device {
        return .{ .ctx = self, .vtable = &vtable, .speed = .high };
    }

    fn deinit(self: *Card) void {
        for ([_]*std.ArrayList(u8){ &self.wire, &self.got, &self.part, &self.news }) |l| l.deinit(gpa);
        if (self.phone) |*p| p.questions.deinit(gpa);
    }

    fn send(self: *Card, bytes: []const u8) !void {
        try self.wire.appendSlice(gpa, &std.mem.toBytes(@as(u32, @intCast(bytes.len))));
        try self.wire.appendSlice(gpa, bytes);
    }

    fn control(ctx: *anyopaque, s: usb.hcd.Setup, data: []u8) sim.Reply {
        const self: *Card = @ptrCast(@alignCast(ctx));
        if (self.phone) |*p| if (p.control(s, data)) |x| return x;
        if (s.request == usb.request.set_interface) {
            if (self.refuse > 0) {
                self.refuse -= 1;
                return .stall;
            }
            std.debug.assert(self.std_.configured == 2 and s.index == 3);
            self.alternate = s.value;
        }
        if (s.request_type == 0x21 and s.request == usb.request.cdc_set_packet_filter) {
            if (!self.knows_filter) return .stall;
            self.filter = s.value;
            return .{ .ok = 0 };
        }
        return self.std_.control(s, data) orelse .stall;
    }

    fn halted(self: *Card, endpoint: u8, stalls: *usize) bool {
        if (stalls.* > 0 and self.std_.halted & sim.Standard.halt(endpoint) == 0) {
            stalls.* -= 1;
            self.std_.halted |= sim.Standard.halt(endpoint);
        }
        return self.std_.halted & sim.Standard.halt(endpoint) != 0;
    }

    fn in(ctx: *anyopaque, endpoint: u8, data: []u8) sim.Reply {
        const self: *Card = @ptrCast(@alignCast(ctx));
        if (endpoint == 0x83) {
            if (self.news_fail > 0) {
                self.news_fail -= 1;
                return .err;
            }
            if (self.news.items.len == 0) return .nak;
            const n = @min(self.news_len, self.news.items.len);
            defer self.news.replaceRangeAssumeCapacity(0, n, &.{});
            return sim.send(self.news.items[0..n], data);
        }
        if (self.halted(endpoint, &self.stall_in)) return .stall;
        if (self.lose_in > 0) {
            self.lose_in -= 1;
            return .err;
        }
        if (self.left == 0 and !self.empty) {
            if (self.at == self.wire.items.len) return .nak;
            self.left = std.mem.readInt(u32, self.wire.items[self.at..][0..4], .little);
            self.at += 4;
        }
        const n = @min(self.left, data.len);
        @memcpy(data[0..n], self.wire.items[self.at..][0..n]);
        self.at += n;
        self.left -= n;
        self.empty = self.left == 0 and n == data.len;
        return .{ .ok = n };
    }

    fn out(ctx: *anyopaque, endpoint: u8, data: []const u8) sim.Reply {
        const self: *Card = @ptrCast(@alignCast(ctx));
        if (self.halted(endpoint, &self.stall_out)) return .stall;
        if (self.lose_out > 0) {
            self.lose_out -= 1;
            return .err;
        }
        if (self.holds or (self.holds_empty and data.len == 0)) return .nak;
        self.part.appendSlice(gpa, data) catch @panic("oom");
        if (data.len == 0 or data.len % 512 != 0) {
            self.got.appendSlice(gpa, &std.mem.toBytes(@as(u32, @intCast(self.part.items.len)))) catch @panic("oom");
            self.got.appendSlice(gpa, self.part.items) catch @panic("oom");
            self.part.clearRetainingCapacity();
            self.got_count += 1;
        }
        return .{ .ok = data.len };
    }
};

const came = "+ 1234:5678 port 1 route 0 high\ncard 0 " ++ card_text ++ "\n";

/// A host with one card, plugged in and running.
const Desk = struct {
    b: Bench,
    card: Card,

    fn init(d: *Desk, card: Card) !void {
        d.card = card;
        try d.b.init(.{ .max_networks = 1 });
        d.b.hc.plug(1, d.card.device());
        d.b.run(300);
    }

    fn deinit(d: *Desk) void {
        d.b.deinit();
        d.card.deinit();
    }

    fn net(d: *Desk) *usb.net.Net {
        return &d.b.host.networks[0];
    }
};

/// Frames of every kind of length, no two alike.
fn someFrame(buf: *[4096]u8, len: usize, seed: u8) []u8 {
    for (buf[0..len], 0..) |*x, i| x.* = @truncate(i *% 7 +% seed);
    return buf[0..len];
}

test "a card in its second configuration is configured, and then its setting chosen" {
    var b: Bench = undefined;
    try b.init(.{ .max_networks = 1 });
    defer b.deinit();
    var card: Card = .{};
    b.hc.plug(1, card.device());
    b.run(300);
    try b.log.expect(came);
    try testing.expectEqual(1, card.alternate.?);
    const log = b.hc.log.items;
    try testing.expectEqual(usb.request.setConfiguration(2), log[log.len - 4]);
    try testing.expectEqual(usb.request.setInterface(3, 1), log[log.len - 3]);
    try testing.expectEqual(usb.request.getDescriptor(3, 7, 0x0409, 255), log[log.len - 2]);
    try testing.expectEqual(usb.request.setPacketFilter(2, 14), log[log.len - 1]);
    const halt = sim.Standard.halt;
    try testing.expectEqual(halt(0x81) | halt(2) | halt(0x83), b.hc.slots[0].endpoints);
}

test "a card nobody wants is left unconfigured" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var card: Card = .{};
    b.hc.plug(1, card.device());
    b.run(300);
    try b.log.expect("+ 1234:5678 port 1 route 0 high (no driver)\n");
    try testing.expectEqual(0, card.std_.configured);
    try testing.expectEqual(null, card.alternate);
}

test "a setting that is refused is asked for again, and a device that never takes it is given up" {
    for ([_]usize{ 2, 1000 }) |n| {
        var b: Bench = undefined;
        try b.init(.{ .max_networks = 1 });
        defer b.deinit();
        var card: Card = .{ .refuse = n };
        b.hc.plug(1, card.device());
        b.run(if (n == 2) 500 else 5000);
        if (n == 2) {
            try b.log.expect(came);
            try testing.expectEqual(1, card.alternate.?);
        } else {
            try testing.expect(std.mem.startsWith(u8, b.log.text.items, "refused port 1 route 0: no_response\n"));
            try testing.expect(std.mem.indexOfScalar(u8, b.log.text.items, '+') == null);
            const asked = 1000 - card.refuse;
            b.run(5000);
            try testing.expectEqual(asked, 1000 - card.refuse); // no more
        }
    }
}

test "frames come in whole, in order, of every length" {
    var d: Desk = undefined;
    try d.init(.{ .knows_filter = false });
    defer d.deinit();
    try d.b.log.expect(came);
    var buf: [4096]u8 = undefined;
    for (0..3) |round| for ([_]usize{ 14, 60, 511, 512, 513, 1024, 1514, 1518 }, 0..) |n, i|
        try d.card.send(someFrame(&buf, n, @intCast(round * 8 + i)));
    d.b.run(40);
    try testing.expectEqualSlices(u8, d.card.wire.items, d.b.log.frames.items);
    try testing.expectEqual(24, d.net().received);
    try testing.expectEqual(0, d.net().refused);
}

test "what is no frame is left out whole, and the next one is right" {
    for ([_]usize{ 0, 1, 13, 1519, 2047, 2048, 2049, 4096, 2048 + 60, 3500 }) |bad| {
        errdefer std.debug.print("{d} bytes\n", .{bad});
        var d: Desk = undefined;
        try d.init(.{});
        defer d.deinit();
        var buf: [4096]u8 = undefined;
        try d.card.send(someFrame(&buf, bad, 1));
        const first = d.card.wire.items.len;
        try d.card.send(someFrame(&buf, 60, 2));
        try d.card.send(someFrame(&buf, 1514, 3));
        d.b.run(20);
        try testing.expectEqualSlices(u8, d.card.wire.items[first..], d.b.log.frames.items);
        try testing.expectEqual(@intFromBool(bad != 0), d.net().refused);
    }
}

test "frames go out whole, in order, and an empty packet ends the full ones" {
    var d: Desk = undefined;
    try d.init(.{});
    defer d.deinit();
    var want: Card = .{};
    defer want.deinit();
    var buf: [4096]u8 = undefined;
    for ([_]usize{ 14, 60, 511, 512, 513, 1024, 1514, 1518, 1024, 512 }, 0..) |n, i| {
        const f = someFrame(&buf, n, @intCast(i));
        try d.b.host.sendFrame(0, f);
        try want.send(f);
        @memset(f, 0xee); // it was copied
        d.b.run(2);
    }
    try testing.expectEqualSlices(u8, want.wire.items, d.card.got.items);
    try testing.expectEqual(10, d.net().sent);
    try testing.expectError(error.BadLength, d.b.host.sendFrame(0, buf[0..13]));
    try testing.expectError(error.BadLength, d.b.host.sendFrame(0, buf[0..1519]));
    try testing.expectError(error.NoCard, d.b.host.sendFrame(1, buf[0..60]));
    try testing.expectError(error.NoCard, d.b.host.sendFrame(255, buf[0..60]));
}

test "a card that takes nothing: sending never waits, and room is told of once" {
    var d: Desk = undefined;
    try d.init(.{ .holds = true });
    defer d.deinit();
    try d.b.log.expect(came);
    var want: Card = .{};
    defer want.deinit();
    var buf: [4096]u8 = undefined;
    for (0..usb.net.tx_count) |i| {
        const f = someFrame(&buf, if (i % 2 == 0) 512 else 100, @intCast(i));
        try d.b.host.sendFrame(0, f);
        try want.send(f);
    }
    for (0..3) |_| try testing.expectError(error.Busy, d.b.host.sendFrame(0, buf[0..60]));
    d.b.run(100);
    try d.b.log.expect("");
    d.card.holds = false;
    d.b.run(5);
    try d.b.log.expect("room\n");
    try testing.expectEqualSlices(u8, want.wire.items, d.card.got.items);
    try d.b.host.sendFrame(0, buf[0..60]);
    d.b.run(5);
    try d.b.log.expect("");
}

test "a buffer is taken again only when its empty packet is through as well" {
    var d: Desk = undefined;
    try d.init(.{ .holds_empty = true });
    defer d.deinit();
    var want: Card = .{};
    defer want.deinit();
    var buf: [4096]u8 = undefined;
    for (0..usb.net.tx_count) |i| {
        const f = someFrame(&buf, 512, @intCast(i));
        try d.b.host.sendFrame(0, f);
        try want.send(f);
        d.b.run(2);
    }
    try testing.expectEqual(1, d.net().sent);
    try testing.expectError(error.Busy, d.b.host.sendFrame(0, buf[0..512]));
    d.card.holds_empty = false;
    d.b.run(20);
    try testing.expectEqualSlices(u8, want.wire.items, d.card.got.items);
    try testing.expectEqual(0, d.net().failed);
}

test "a card that takes nothing for long: the frames are given up, and it goes on" {
    var d: Desk = undefined;
    try d.init(.{ .holds = true });
    defer d.deinit();
    try d.b.log.expect(came);
    var buf: [4096]u8 = undefined;
    for (0..usb.net.tx_count) |_| try d.b.host.sendFrame(0, someFrame(&buf, 60, 1));
    try testing.expectError(error.Busy, d.b.host.sendFrame(0, buf[0..60]));
    d.b.run(5010);
    d.card.holds = false;
    d.b.run(100);
    try d.b.log.expect("room\n");
    try testing.expectEqual(0, d.card.got_count);
    try testing.expectEqual(1, d.card.std_.clears);
    try d.b.host.sendFrame(0, someFrame(&buf, 60, 2));
    d.b.run(5);
    try testing.expectEqual(1, d.card.got_count);
}

test "a stalled pipe is cleared, and the frames go on" {
    var d: Desk = undefined;
    try d.init(.{});
    defer d.deinit();
    try d.b.log.expect(came);
    var buf: [4096]u8 = undefined;
    // More often than the errors in a row that end a card: what gets through in between counts.
    for (0..20) |i| {
        d.card.stall_in = 1;
        d.card.stall_out = 1;
        d.b.host.sendFrame(0, someFrame(&buf, 60, 1)) catch {};
        d.b.run(200);
        try d.card.send(someFrame(&buf, 700, @intCast(i)));
        try d.b.host.sendFrame(0, someFrame(&buf, 60, 1));
        d.b.run(5);
        try testing.expectEqual(i + 1, d.b.log.frame_count);
        try testing.expectEqual(i + 1, d.card.got_count);
    }
    try d.b.log.expect("");
    try testing.expectEqual(40, d.card.std_.clears);
    try testing.expectEqual(40, d.b.hc.restarts);
}

test "a pipe that never works again takes the card down, and its port starts over" {
    for ([_]bool{ false, true }) |sending| {
        var d: Desk = undefined;
        try d.init(.{});
        defer d.deinit();
        try d.b.log.expect(came);
        if (sending) d.card.stall_out = 6 else d.card.stall_in = 6;
        var buf: [4096]u8 = undefined;
        for (0..2000) |_| {
            if (sending) d.b.host.sendFrame(0, someFrame(&buf, 60, 1)) catch {};
            d.b.run(1);
        }
        // Six stalls end it; the card that comes back then works.
        try testing.expect(std.mem.startsWith(u8, d.b.log.text.items, if (sending) "room\n" else "card 0 gone\n-\n"));
        try testing.expect(std.mem.indexOf(u8, d.b.log.text.items, "card 0 gone\n-\n" ++ came) != null);
        d.b.log.text.clearRetainingCapacity();
        try d.card.send(someFrame(&buf, 60, 9));
        d.b.run(300);
        try testing.expectEqual(1, d.b.log.frame_count);
    }
}

test "the pause before a pipe is cleared grows each time" {
    var d: Desk = undefined;
    try d.init(.{});
    defer d.deinit();
    try d.b.log.expect(came);
    d.card.stall_in = 6;
    // 20, 40, 80, 160 and 320 ms.
    for ([_]u32{ 15, 34, 69, 159, 319 }, 0..) |ms, clears| {
        d.b.run(ms);
        try testing.expectEqual(clears, d.card.std_.clears);
        d.b.run(1);
    }
    try d.b.log.expect("");
    d.b.run(50);
    try testing.expect(std.mem.startsWith(u8, d.b.log.text.items, "card 0 gone\n"));
}

test "an error on the wire costs a frame, and only a sending pipe is cleared" {
    var d: Desk = undefined;
    try d.init(.{});
    defer d.deinit();
    try d.b.log.expect(came);
    var buf: [4096]u8 = undefined;
    for (0..10) |i| {
        // More than there are buffers: those behind the first one fail too.
        d.card.lose_in = 5;
        d.b.run(100);
        try d.card.send(someFrame(&buf, 60, 1));
        d.b.run(5);
        try testing.expectEqual(i + 1, d.b.log.frame_count);
    }
    try testing.expectEqual(0, d.card.std_.clears);
    try testing.expectEqual(0, d.b.hc.restarts);
    for (0..10) |i| {
        d.card.lose_out = 1;
        for (0..3) |_| try d.b.host.sendFrame(0, someFrame(&buf, 60, 1));
        d.b.run(100);
        try testing.expectEqual(2 * (i + 1), d.card.got_count);
        try testing.expectEqual(i + 1, d.b.hc.restarts);
    }
    try testing.expectEqual(10, d.card.std_.clears);
    try d.b.log.expect("");
}

test "a sending pipe is cleared only when the frames behind the lost one are through" {
    var d: Desk = undefined;
    try d.init(.{ .lose_out = 1, .holds = true });
    defer d.deinit();
    var buf: [4096]u8 = undefined;
    for (0..3) |_| try d.b.host.sendFrame(0, someFrame(&buf, 60, 1));
    d.b.run(100);
    try testing.expectError(error.Busy, d.b.host.sendFrame(0, buf[0..60]));
    try testing.expectEqual(0, d.card.std_.clears);
    d.card.holds = false;
    d.b.run(20);
    try testing.expectEqual(2, d.card.got_count);
    try testing.expectEqual(1, d.card.std_.clears);
    try testing.expectEqual(1, d.b.hc.restarts);
}

test "a pipe is started over although the controller has no time at first" {
    var d: Desk = undefined;
    try d.init(.{});
    defer d.deinit();
    d.card.stall_in = 1;
    d.b.hc.busy_restarts = 5;
    d.b.run(200);
    try testing.expectEqual(1, d.b.hc.restarts);
    try testing.expectEqual(1, d.card.std_.clears);
    var buf: [4096]u8 = undefined;
    try d.card.send(someFrame(&buf, 60, 1));
    d.b.run(5);
    try testing.expectEqual(1, d.b.log.frame_count);
}

fn linkNews(up: bool) [8]u8 {
    return .{ 0xa1, 0, @intFromBool(up), 0, 2, 0, 0, 0 };
}

test "the link: up until the card says otherwise, and told only when it changes" {
    var d: Desk = undefined;
    try d.init(.{});
    defer d.deinit();
    try testing.expect(d.net().link.up);
    try d.b.log.expect(came);
    const speed = [_]u8{ 0xa1, 0x2a, 0, 0, 2, 0, 8, 0, 0, 0xca, 0x9a, 0x3b, 0, 0xe1, 0xf5, 5 };
    try d.card.news.appendSlice(gpa, &(linkNews(true) ++ linkNews(false) ++ linkNews(false) ++ linkNews(true)));
    d.b.run(10);
    try d.b.log.expect("link down 0 0\nlink up 0 0\n");
    // Two in one transfer, and one of 16 bytes.
    d.card.news_len = 16;
    try d.card.news.appendSlice(gpa, &(linkNews(true) ++ linkNews(false) ++ speed));
    d.b.run(10);
    try d.b.log.expect("link down 0 0\nlink down 1000000000 100000000\n");
    // Lengths that lead nowhere, and too little.
    var far = linkNews(true);
    far[1] = 0x77;
    far[6] = 0xff;
    far[7] = 0xff;
    try d.card.news.appendSlice(gpa, &(far ++ linkNews(true)));
    d.b.run(10);
    try d.b.log.expect("");
    try d.card.news.appendSlice(gpa, linkNews(true)[0..7]);
    d.b.run(10);
    try d.b.log.expect("");
}

test "a card that cannot tell of its link still carries frames" {
    var d: Desk = undefined;
    try d.init(.{ .news_fail = 1000 });
    defer d.deinit();
    d.b.run(100);
    try d.b.log.expect(came);
    try testing.expectEqual(994, d.card.news_fail);
    var buf: [4096]u8 = undefined;
    try d.card.send(someFrame(&buf, 60, 1));
    d.b.run(5);
    try testing.expectEqual(1, d.b.log.frame_count);
}

test "a card without an address of its own is not used" {
    for ([_][]const u8{ "", "02500000ab0", "ffffffffffff", "000000000000", "not an address" }) |text| {
        var strings = card_strings;
        strings[7] = text;
        var d: Desk = undefined;
        try d.init(.{ .std_ = .{ .device = &card_device, .configurations = &.{ &maker_config, &ecm_config }, .strings = &strings } });
        defer d.deinit();
        try d.b.log.expect("+ 1234:5678 port 1 route 0 high\n");
        try testing.expectError(error.NoCard, d.b.host.sendFrame(0, &@as([60]u8, @splat(0))));
        try testing.expectEqual(null, d.card.filter);
        try testing.expectEqual(0, d.b.hc.queue.items.len);
    }
    // It has none to give: asked three times.
    var d: Desk = undefined;
    try d.init(.{ .std_ = .{ .device = &card_device, .configurations = &.{ &maker_config, &ecm_config } } });
    defer d.deinit();
    try d.b.log.expect("+ 1234:5678 port 1 route 0 high\n");
    var asked: usize = 0;
    for (d.b.hc.log.items) |s| asked += @intFromBool(s.value == 0x0307);
    try testing.expectEqual(3, asked);
}

test "pulled out at every moment, with frames on their way: all memory comes back, and it works again" {
    var buf: [4096]u8 = undefined;
    var ms: usize = 90;
    while (ms < 330) : (ms += 1) {
        errdefer std.debug.print("after {d} ms\n", .{ms});
        var b: Bench = undefined;
        try b.init(.{ .max_networks = 1 });
        defer b.deinit();
        var card: Card = .{ .holds = ms % 2 == 0 };
        defer card.deinit();
        for (0..200) |i| try card.send(someFrame(&buf, 60 + i, 1));
        b.hc.plug(1, card.device());
        for (0..ms) |i| {
            b.run(1);
            if (i % 3 == 0) b.host.sendFrame(0, buf[0..512]) catch {};
        }
        b.hc.plug(1, null);
        b.run(10);
        try testing.expectError(error.NoCard, b.host.sendFrame(0, buf[0..60]));
        try testing.expectEqual(1, b.platform.blocks.items.len); // only the enumeration buffer
        const text = b.log.text.items;
        try testing.expectEqual(std.mem.count(u8, text, "card 0 0"), std.mem.count(u8, text, "card 0 gone"));
        b.log.text.clearRetainingCapacity();
        card.std_.halted = 0;
        b.hc.plug(1, card.device());
        b.run(400);
        try testing.expect(std.mem.indexOf(u8, b.log.text.items, came) != null);
    }
}

test "a card that is going takes no frames, though its memory is still there" {
    var d: Desk = undefined;
    try d.init(.{});
    defer d.deinit();
    try d.b.log.expect(came);
    d.net().stop(&d.b.host);
    try testing.expectError(error.NoCard, d.b.host.sendFrame(0, &@as([60]u8, @splat(1))));
    d.b.run(5);
    try testing.expectEqual(0, d.card.got_count);
    d.net().stop(&d.b.host);
    try d.b.log.expect("card 0 gone\n");
}

test "no memory for a card, or no place: it is there without a driver" {
    var b: Bench = undefined;
    try b.init(.{ .max_networks = 1 });
    defer b.deinit();
    b.platform.limit = 1;
    var card: Card = .{};
    defer card.deinit();
    b.hc.plug(1, card.device());
    b.run(300);
    try b.log.expect("+ 1234:5678 port 1 route 0 high\n");
    b.platform.limit = 100;
    var first: Card = .{};
    defer first.deinit();
    var second: Card = .{};
    defer second.deinit();
    b.hc.plug(2, first.device());
    b.run(300);
    try b.log.expect(came[0..12] ++ "port 2" ++ came[18..]);
    b.hc.plug(3, second.device());
    b.run(300);
    try b.log.expect("+ 1234:5678 port 3 route 0 high\n");
}

// ---- RNDIS ----

const phone_device = sim.deviceDescriptor(0x200, 0, 64, 0x1234, 0x5678, 0);
const phone_control = [_]u8{ 9, 4, 0, 0, 1, 0xe0, 1, 3, 0 };
const phone_notify = [_]u8{ 7, 5, 0x83, 3, 8, 0, 9 };
const phone_data = [_]u8{ 9, 4, 1, 0, 2, 10, 0, 0, 0, 7, 5, 0x81, 2, 0, 2, 0, 7, 5, 2, 2, 0, 2, 0 };
const phone_config = config(2, &(phone_control ++ phone_notify ++ phone_data));

/// The control side of a phone that shares its connection.
const Phone = struct {
    address: [6]u8 = .{ 2, 0x50, 0, 0, 0xab, 1 },
    max_transfer: u32 = 1558,
    /// Says "nothing yet" so often before each answer.
    late: usize = 0,
    /// Says nothing at all to the question of this kind.
    deaf_to: u32 = 0,
    refuses: u32 = 0,
    /// Before each answer it asks whether anybody is there.
    asks: bool = false,
    /// Each answer is preceded by one to a question nobody asked.
    stale: bool = false,
    questions: std.ArrayList(u32) = .empty,
    alive: usize = 0,
    fetches: usize = 0,
    said: [4][64]u8 = undefined,
    lens: [4]usize = undefined,
    count: usize = 0,
    wait: usize = 0,

    fn say(p: *Phone, bytes: []const u8) void {
        @memcpy(p.said[p.count][0..bytes.len], bytes);
        p.lens[p.count] = bytes.len;
        p.count += 1;
    }

    fn control(p: *Phone, s: usb.hcd.Setup, data: []u8) ?sim.Reply {
        if (s.request_type == 0x21 and s.request == 0) {
            p.hear(data);
            return .{ .ok = data.len };
        }
        if (s.request_type != 0xa1 or s.request != 1) return null;
        std.debug.assert(s.index == 0 and s.length >= 1024);
        p.fetches += 1;
        if (p.count == 0 or p.wait > 0) {
            p.wait -|= 1;
            return sim.send(&.{0}, data);
        }
        defer {
            p.count -= 1;
            for (0..p.count) |i| {
                p.said[i] = p.said[i + 1];
                p.lens[i] = p.lens[i + 1];
            }
        }
        return sim.send(p.said[0][0..p.lens[0]], data);
    }

    fn hear(p: *Phone, m: []const u8) void {
        const kind = std.mem.readInt(u32, m[0..4], .little);
        const id = std.mem.readInt(u32, m[8..12], .little);
        std.debug.assert(std.mem.readInt(u32, m[4..8], .little) == m.len);
        if (kind == 0x8000_0008) {
            std.debug.assert(id == 77);
            p.alive += 1;
            return;
        }
        p.questions.append(gpa, kind) catch @panic("oom");
        if (kind == p.deaf_to) return;
        p.count = 0;
        p.wait = p.late;
        if (p.asks) p.say(&leOf(3, .{ 8, 12, 77 }));
        if (p.stale) p.say(&leOf(4, .{ 0x8000_0005, 16, id -% 1, 0 }));
        if (kind == p.refuses) return p.say(&leOf(4, .{ kind | 0x8000_0000, 16, id, 0xc000_00bb }));
        switch (kind) {
            2 => p.say(&leOf(13, .{ 0x8000_0002, 52, id, 0, 1, 0, 1, 0, 1, p.max_transfer, 0, 0, 0 })),
            4 => {
                std.debug.assert(std.mem.readInt(u32, m[12..16], .little) == rndis.Oid.permanent_address);
                p.say(&(leOf(6, .{ 0x8000_0004, 30, id, 0, 6, 16 }) ++ p.address));
            },
            5 => p.say(&leOf(4, .{ 0x8000_0005, 16, id, 0 })),
            else => unreachable,
        }
    }
};

fn phoneCard(p: Phone) Card {
    return .{ .std_ = .{ .device = &phone_device, .configurations = &.{&phone_config}, .strings = &card_strings }, .phone = p };
}

test "rndis plan: its three numbers, and the interface with the frames" {
    var out: [usb.enumeration.max_binds]usb.enumeration.Bind = undefined;
    for ([_][3]u8{ .{ 0xe0, 1, 3 }, .{ 2, 2, 0xff }, .{ 0xef, 4, 1 } }) |k| {
        var c = phone_control;
        c[5..8].* = k;
        const p = try planned(&config(2, &(c ++ phone_notify ++ phone_data)), &out);
        try testing.expectEqual(1, p.len);
        try testing.expect(p[0].kind == .network and p[0].rndis);
        try testing.expectEqual(1, p[0].data.?.interface);
        for (0..3) |i| {
            var x = c;
            x[5 + i] ^= 0x40;
            try testing.expectEqual(0, (try planned(&config(2, &(x ++ phone_notify ++ phone_data)), &out)).len);
        }
    }
    // It names another one than the next, or itself.
    var far = phone_data;
    far[2] = 5;
    try testing.expectEqual(0, (try planned(&config(2, &(phone_control ++ phone_notify ++ far)), &out)).len);
    try testing.expectEqual(5, (try planned(&config(2, &(phone_control ++ [_]u8{ 5, 0x24, 6, 0, 5 } ++ phone_notify ++ far)), &out))[0].data.?.interface);
    try testing.expectEqual(0, (try planned(&config(2, &(phone_control ++ [_]u8{ 5, 0x24, 6, 0, 0 } ++ phone_notify ++ phone_data)), &out)).len);
    // Itself, and it has a setting that looks right.
    var own = phone_data;
    own[2] = 0;
    own[3] = 1;
    try testing.expectEqual(0, (try planned(&config(1, &(phone_control ++ [_]u8{ 5, 0x24, 6, 0, 0 } ++ phone_notify ++ own)), &out)).len);
    var last = phone_control;
    last[2] = 255;
    try testing.expectEqual(0, (try planned(&config(2, &(last ++ phone_notify ++ phone_data)), &out)).len);
}

test "rndis: of two configurations the one with ECM, else back to the first" {
    const Case = struct { []const []const u8, u8 };
    const first = comptime blk: {
        var c = phone_config;
        c[5] = 1;
        break :blk c;
    };
    const other = comptime blk: {
        var c = maker_config;
        c[5] = 3;
        break :blk c;
    };
    const disk = config(1, &[_]u8{ 9, 4, 0, 0, 2, 8, 6, 0x50, 0, 7, 5, 0x81, 2, 0, 2, 0, 7, 5, 2, 2, 0, 2, 0 });
    const two = comptime blk: {
        var d = card_device;
        d[17] = 2;
        break :blk d;
    };
    for ([_]Case{ .{ &.{ &first, &ecm_config }, 2 }, .{ &.{ &first, &other }, 1 }, .{ &.{ &first, &disk }, 1 } }) |c| {
        var d: Desk = undefined;
        try d.init(.{ .std_ = .{ .device = &two, .configurations = c[0], .strings = &card_strings }, .phone = .{} });
        defer d.deinit();
        try testing.expectEqual(c[1], d.card.std_.configured);
        try testing.expectEqual(c[1] == 1, d.net().rndis);
        try testing.expectEqual(.running, d.net().state);
    }
    // Asked for the other way round.
    var card: Card = .{ .std_ = .{ .device = &two, .configurations = &.{ &first, &ecm_config }, .strings = &card_strings }, .phone = .{} };
    defer card.deinit();
    var b: Bench = undefined;
    try b.init(.{ .max_networks = 1, .rndis_first = true });
    defer b.deinit();
    b.hc.plug(1, card.device());
    b.run(300);
    try testing.expectEqual(1, card.std_.configured);
}

test "rndis: a phone is asked three things and is a card, however late its answers are" {
    for ([_]Phone{ .{}, .{ .late = 5 }, .{ .asks = true }, .{ .stale = true }, .{ .late = 3, .asks = true, .stale = true } }) |p| {
        var d: Desk = undefined;
        try d.init(phoneCard(p));
        defer d.deinit();
        d.b.run(1000);
        try d.b.log.expect(came);
        try testing.expectEqualSlices(u32, &.{ 2, 4, 5 }, d.card.phone.?.questions.items);
        try testing.expectEqual(@as(usize, if (p.asks) 3 else 0), d.card.phone.?.alive);
        // It was a card only when the last answer had come.
        try testing.expectEqual(0, d.card.phone.?.count);
    }
}

test "rndis: while an answer is late, the driver asks to be called again" {
    var d: Desk = undefined;
    d.card = phoneCard(.{ .late = 5 });
    try d.b.init(.{ .max_networks = 1 });
    defer d.deinit();
    d.b.hc.plug(1, d.card.device());
    for (0..300) |_| {
        d.b.run(1);
        if (d.net().look_at != null) break;
    }
    try testing.expect(d.net().look_at != null);
    try testing.expect(d.b.host.poll() != null);
    // Once it is going, nothing more is fetched, though its memory is still there.
    const fetches = d.card.phone.?.fetches;
    d.net().stop(&d.b.host);
    d.b.run(100);
    try testing.expectEqual(fetches, d.card.phone.?.fetches);
}

test "rndis: a phone that refuses, says nothing, or has no address is not used, and costs no more questions" {
    const Case = struct { Phone, usize };
    for ([_]Case{
        .{ .{ .refuses = 2 }, 1 },
        .{ .{ .refuses = 4 }, 2 },
        .{ .{ .refuses = 5 }, 3 },
        .{ .{ .deaf_to = 2 }, 3 },
        .{ .{ .deaf_to = 5 }, 5 },
        .{ .{ .address = .{ 1, 0, 0, 0, 0, 1 } }, 2 },
        .{ .{ .max_transfer = 1557 }, 3 },
    }) |c| {
        var d: Desk = undefined;
        try d.init(phoneCard(c[0]));
        defer d.deinit();
        d.b.run(12_000);
        try testing.expectEqual(.unused, d.net().state);
        try testing.expectEqual(c[1], d.card.phone.?.questions.items.len);
        try testing.expect(!d.b.host.networks[0].timed());
        try testing.expectError(error.NoCard, d.b.host.sendFrame(0, &@as([60]u8, @splat(0))));
    }
}

test "rndis: frames go out with a header, and none fills its last packet" {
    var d: Desk = undefined;
    try d.init(phoneCard(.{}));
    defer d.deinit();
    var buf: [4096]u8 = undefined;
    var at: usize = 0;
    for ([_]usize{ 14, 60, 467, 468, 469, 979, 980, 981, 1491, 1492, 1514 }, 0..) |n, i| {
        const f = someFrame(&buf, n, @truncate(i));
        try d.b.host.sendFrame(0, f);
        d.b.run(5);
        const got = d.card.got.items[at..];
        const len = std.mem.readInt(u32, got[0..4], .little);
        const pad: u32 = @intFromBool((44 + n) % 512 == 0);
        try testing.expectEqual(44 + n + pad, len);
        try testing.expectEqualSlices(u8, &leOf(11, .{ 1, len, 36, @intCast(n), 0, 0, 0, 0, 0, 0, 0 }), got[4..48]);
        try testing.expectEqualSlices(u8, f, got[48..][0..n]);
        at += 4 + len;
    }
    try testing.expectEqual(at, d.card.got.items.len);
    // It said 1558: a frame with a tag of a network is more than it takes.
    try testing.expectError(error.BadLength, d.b.host.sendFrame(0, buf[0..1515]));
}

test "rndis: several frames in one transfer, and what is none between them" {
    var d: Desk = undefined;
    try d.init(phoneCard(.{}));
    defer d.deinit();
    var buf: [4096]u8 = undefined;
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(gpa);
    for ([_]usize{ 60, 9, 700, 1000 }, 0..) |n, i| {
        try all.appendSlice(gpa, &rndis.header(@intCast(n)));
        try all.appendSlice(gpa, someFrame(&buf, n, @truncate(i)));
    }
    try d.card.send(all.items);
    d.b.run(5);
    try testing.expectEqual(3, d.net().received);
    try testing.expectEqual(1, d.net().refused);
    // One that fills the buffer has sent more than it may; the next is whole.
    try d.card.send(&@as([2048]u8, @splat(1)));
    try d.card.send(all.items[0..104]);
    d.b.run(5);
    try testing.expectEqual(4, d.net().received);
    try testing.expectEqual(2, d.net().refused);
}

test "rndis: the phone tells of its link when it is asked what is new, and is told that somebody is there" {
    var d: Desk = undefined;
    try d.init(phoneCard(.{}));
    defer d.deinit();
    const p = &d.card.phone.?;
    for ([_]u32{ 0x4001_000c, 0x4001_000c, 0x4001_000b }, [_]bool{ false, false, true }) |status, up| {
        p.say(&leOf(5, .{ 7, 20, status, 0, 0 }));
        try d.card.news.appendSlice(gpa, &.{ 1, 0, 0, 0, 0, 0, 0, 0 });
        d.b.run(50);
        try testing.expectEqual(up, d.net().link.up);
    }
    p.say(&leOf(3, .{ 8, 12, 77 }));
    try d.card.news.appendSlice(gpa, &.{ 1, 0, 0, 0, 0, 0, 0, 0 });
    d.b.run(50);
    try testing.expectEqual(1, p.alive);
    // News of which there is nothing to fetch.
    try d.card.news.appendSlice(gpa, &.{ 1, 0, 0, 0, 0, 0, 0, 0 });
    d.b.run(50);
    // Three questions, and five times news.
    try testing.expectEqual(8, p.fetches);
    try d.b.host.sendFrame(0, &@as([60]u8, @splat(0)));
    d.b.run(5);
    try testing.expectEqual(1, d.card.got_count);
    try testing.expectEqual(3, p.questions.items.len);
}

test "rndis: pulled out at every moment of its start, all memory comes back" {
    for (0..60) |n| {
        var d: Desk = undefined;
        d.card = phoneCard(.{ .late = 2, .asks = true });
        try d.b.init(.{ .max_networks = 1 });
        defer d.deinit();
        d.b.hc.plug(1, d.card.device());
        d.b.run(100 + n * 5);
        const fetches = d.card.phone.?.fetches;
        d.b.hc.plug(1, null);
        d.b.run(60);
        try testing.expectEqual(fetches, d.card.phone.?.fetches);
        d.b.run(300);
        try testing.expectEqual(.free, d.net().state);
    }
}
