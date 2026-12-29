//! Ethernet over USB: the formats, against bytes written out by hand and against hostile ones.

const std = @import("std");
const usb = @import("root.zig");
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
