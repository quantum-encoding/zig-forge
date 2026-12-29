//! Ethernet over USB: the formats, against bytes written out by hand and against hostile ones.

const std = @import("std");
const usb = @import("root.zig");
const sim = @import("testing/sim.zig");
const Bench = @import("testing/bench.zig").Bench;
const net = usb.net_frames;
const rndis = net.rndis;
const testing = std.testing;

fn le(comptime words: []const u32) [words.len * 4]u8 {
    var b: [words.len * 4]u8 = undefined;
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
    const gpa = testing.allocator;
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

/// Answers the standard requests; the first `refuse` of SET_INTERFACE it does not take.
const Card = struct {
    std_: sim.Standard = .{ .device = &card_device, .configurations = &.{ &maker_config, &ecm_config } },
    refuse: usize = 0,
    alternate: ?u16 = null,

    const vtable: sim.Device.VTable = .{ .control = control, .in = in, .out = out };

    fn device(self: *Card) sim.Device {
        return .{ .ctx = self, .vtable = &vtable, .speed = .high };
    }

    fn control(ctx: *anyopaque, s: usb.hcd.Setup, data: []u8) sim.Reply {
        const self: *Card = @ptrCast(@alignCast(ctx));
        if (s.request == usb.request.set_interface) {
            if (self.refuse > 0) {
                self.refuse -= 1;
                return .stall;
            }
            std.debug.assert(self.std_.configured == 2 and s.index == 3);
            self.alternate = s.value;
        }
        return self.std_.control(s, data) orelse .stall;
    }

    fn in(_: *anyopaque, _: u8, _: []u8) sim.Reply {
        return .nak;
    }

    fn out(_: *anyopaque, _: u8, _: []const u8) sim.Reply {
        return .stall;
    }
};

test "a card in its second configuration is configured, and then its setting chosen" {
    var b: Bench = undefined;
    try b.init(.{ .max_networks = 1 });
    defer b.deinit();
    var card: Card = .{};
    b.hc.plug(1, card.device());
    b.run(300);
    try b.log.expect("+ 1234:5678 port 1 route 0 high\n");
    try testing.expectEqual(1, card.alternate.?);
    const log = b.hc.log.items;
    try testing.expectEqual(usb.request.setConfiguration(2), log[log.len - 2]);
    try testing.expectEqual(usb.request.setInterface(3, 1), log[log.len - 1]);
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
            try b.log.expect("+ 1234:5678 port 1 route 0 high\n");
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
