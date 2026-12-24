//! One test per decoder rule, each showing the rejection, plus hand-laid wire vectors.

const std = @import("std");
const p = @import("protocol.zig");
const wire = @import("wire.zig");
const codec = @import("codec.zig");
const v = @import("validate.zig");

const testing = std.testing;

/// A datagram with a hand-built header; `length` overrides the true length.
fn raw(buf: []u8, opcode: u16, fd_count: u16, object_id: u32, payload: []const u8, length: ?u32) []u8 {
    const n = wire.header_size + payload.len;
    const h: wire.Header = .{
        .length = length orelse @intCast(n),
        .opcode = opcode,
        .fd_count = fd_count,
        .object_id = object_id,
        .serial = 1,
    };
    h.write(buf[0..wire.header_size]);
    @memcpy(buf[wire.header_size..n], payload);
    return buf[0..n];
}

fn zeros(comptime n: usize) [n]u8 {
    return @splat(0);
}

fn le32(x: u32) [4]u8 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, x, .little);
    return b;
}

fn decodeReq(datagram: []const u8, fds: usize) !p.Request {
    var s: codec.Scratch = .{};
    return (try codec.decodeRequest(datagram, fds, &s)).body;
}

fn encReq(buf: []u8, req: p.Request) ![]u8 {
    return codec.encodeRequest(buf, 0, 1, req);
}

const commit_op = @intFromEnum(p.RequestOp.commit);

// ---- wire vectors: the layout spelled out byte by byte ----

test "wire: commit is a bare 16-byte header, little-endian" {
    var buf: [64]u8 = undefined;
    const got = try codec.encodeRequest(&buf, 7, 9, .commit);
    try testing.expectEqualSlices(u8, &.{
        0x10, 0x00, 0x00, 0x00, 0x0B, 0x00, 0x00, 0x00,
        0x07, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00,
    }, got);
}

test "wire: hello is version, string length, bytes, zero padding to 8" {
    var buf: [64]u8 = undefined;
    const got = try codec.encodeRequest(&buf, 0, 1, .{ .hello = .{ .protocol_version = 1, .client_name = "zt" } });
    try testing.expectEqualSlices(u8, &.{
        0x20, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
        'z',  't',  0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    }, got);
}

test "wire: buffer_create puts the u64 offset at an 8-aligned position and counts its fd" {
    var buf: [64]u8 = undefined;
    const got = try codec.encodeRequest(&buf, 0, 2, .{ .buffer_create = .{
        .new_id = 3,
        .format = .argb8888,
        .offset = 0x1_0000_0000,
        .width = 2,
        .height = 1,
        .stride = 8,
    } });
    try testing.expectEqualSlices(u8, &.{
        0x30, 0x00, 0x00, 0x00, 0x07, 0x00, 0x01, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x03, 0x00, 0x00, 0x00, 'A',  'R',  '2',  '4',
        0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    }, got);
}

test "wire: damage is a count then x, y, width, height per rectangle" {
    var buf: [64]u8 = undefined;
    const rects = [_]p.Rect{.{ .x = -1, .y = 2, .width = 3, .height = 4 }};
    const got = try codec.encodeRequest(&buf, 5, 1, .{ .damage = .{ .rects = &rects } });
    try testing.expectEqualSlices(u8, &.{
        0x28, 0x00, 0x00, 0x00, 0x0A, 0x00, 0x00, 0x00,
        0x05, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF,
        0x02, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
        0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    }, got);
}

test "wire: key event is five u32 fields then the UTF-8 string" {
    var buf: [64]u8 = undefined;
    const got = try codec.encodeEvent(&buf, 4, 1, .{ .key = .{
        .serial = 10,
        .keycode = 30,
        .state = .pressed,
        .keysym = 0x61,
        .modifiers = .{ .shift = true },
        .utf8 = "A",
    } });
    try testing.expectEqualSlices(u8, &.{
        0x30, 0x00, 0x00, 0x00, 0x07, 0x80, 0x00, 0x00,
        0x04, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x0A, 0x00, 0x00, 0x00, 0x1E, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x61, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        'A',  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    }, got);
}

test "wire: a decoded message keeps its header fields" {
    var buf: [64]u8 = undefined;
    const bytes = try codec.encodeRequest(&buf, 77, 1234, .{ .ack_configure = .{ .serial = 5 } });
    var s: codec.Scratch = .{};
    const d = try codec.decodeRequest(bytes, 0, &s);
    try testing.expectEqual(@as(u32, 77), d.header.object_id);
    try testing.expectEqual(@as(u32, 1234), d.header.serial);
    try testing.expectEqual(@as(u32, 5), d.body.ack_configure.serial);
}

// ---- framing ----

test "reject: datagram shorter than a header" {
    var buf: [16]u8 = undefined;
    const d = raw(&buf, commit_op, 0, 1, "", null);
    try testing.expectError(error.TooShort, decodeReq(d[0..15], 0));
    try testing.expectError(error.TooShort, decodeReq(d[0..0], 0));
}

test "reject: header length disagrees with the datagram" {
    var buf: [32]u8 = undefined;
    try testing.expectError(error.LengthMismatch, decodeReq(raw(&buf, commit_op, 0, 1, &zeros(8), 16), 0));
    try testing.expectError(error.LengthMismatch, decodeReq(raw(&buf, commit_op, 0, 1, "", 24), 0));
}

test "reject: length not a multiple of 8" {
    var buf: [32]u8 = undefined;
    try testing.expectError(error.LengthUnaligned, decodeReq(raw(&buf, commit_op, 0, 1, &zeros(4), null), 0));
}

test "reject: length over the maximum message size" {
    var buf: [wire.max_message_size + 8]u8 = undefined;
    const payload = zeros(wire.max_message_size + 8 - wire.header_size);
    try testing.expectError(error.TooLong, decodeReq(raw(&buf, commit_op, 0, 1, &payload, null), 0));
}

test "reject: fd count disagrees with the descriptors received" {
    var buf: [64]u8 = undefined;
    try testing.expectError(error.FdCountMismatch, decodeReq(raw(&buf, commit_op, 0, 1, "", null), 1));
    const bc = try encReq(&buf, .{ .buffer_create = .{ .new_id = 3, .format = .argb8888, .offset = 0, .width = 1, .height = 1, .stride = 4 } });
    try testing.expectEqual(@as(u16, 1), wire.Header.read(bc[0..16]).fd_count);
    try testing.expectError(error.FdCountMismatch, decodeReq(bc, 0));
    try testing.expectError(error.FdCountMismatch, decodeReq(bc, 2));
}

test "reject: fd count that is not the opcode's" {
    var buf: [64]u8 = undefined;
    try testing.expectError(error.FdArity, decodeReq(raw(&buf, commit_op, 1, 1, "", null), 1));
    const bc = try encReq(&buf, .{ .buffer_create = .{ .new_id = 3, .format = .argb8888, .offset = 0, .width = 1, .height = 1, .stride = 4 } });
    std.mem.writeInt(u16, bc[6..8], 0, .little);
    try testing.expectError(error.FdArity, decodeReq(bc, 0));
}

test "reject: unknown opcode, and an event opcode sent as a request" {
    var buf: [64]u8 = undefined;
    try testing.expectError(error.UnknownOpcode, decodeReq(raw(&buf, 0x0000, 0, 0, "", null), 0));
    try testing.expectError(error.UnknownOpcode, decodeReq(raw(&buf, 0x0015, 0, 0, "", null), 0));
    try testing.expectError(error.UnknownOpcode, decodeReq(raw(&buf, @intFromEnum(p.EventOp.focus_in), 0, 1, "", null), 0));
    var s: codec.Scratch = .{};
    try testing.expectError(error.UnknownOpcode, codec.decodeEvent(raw(&buf, commit_op, 0, 1, "", null), 0, &s));
}

// ---- payload ----

test "reject: payload longer or shorter than the message's fields" {
    var buf: [64]u8 = undefined;
    try testing.expectError(error.PayloadSize, decodeReq(raw(&buf, commit_op, 0, 1, &zeros(8), null), 0));
    const min = @intFromEnum(p.RequestOp.set_min_size);
    try testing.expectError(error.PayloadSize, decodeReq(raw(&buf, min, 0, 1, "", null), 0));
    try testing.expectError(error.PayloadSize, decodeReq(raw(&buf, min, 0, 1, &zeros(16), null), 0));
}

test "reject: string length running past the end, including a u32 that would wrap" {
    var buf: [64]u8 = undefined;
    const hello = @intFromEnum(p.RequestOp.hello);
    var payload: [16]u8 = @splat(0);
    payload[0..4].* = le32(1);
    payload[4..8].* = le32(9); // 9 bytes claimed, 8 present
    try testing.expectError(error.PayloadSize, decodeReq(raw(&buf, hello, 0, 0, &payload, null), 0));
    payload[4..8].* = le32(0xFFFF_FFFF);
    try testing.expectError(error.StringTooLong, decodeReq(raw(&buf, hello, 0, 0, &payload, null), 0));
}

test "reject: non-zero padding after a string or at the end" {
    var buf: [64]u8 = undefined;
    const good = try encReq(&buf, .{ .hello = .{ .protocol_version = 1, .client_name = "zt" } });
    _ = try decodeReq(good, 0);
    good[30] = 1;
    try testing.expectError(error.BadPadding, decodeReq(good, 0));
    var buf2: [64]u8 = undefined;
    const r = try encReq(&buf2, .{ .damage = .{ .rects = &.{.{ .x = 0, .y = 0, .width = 1, .height = 1 }} } });
    r[r.len - 1] = 0x80;
    try testing.expectError(error.BadPadding, decodeReq(r, 0));
}

// ---- title ----

test "title: at most 256 bytes" {
    var buf: [512]u8 = undefined;
    const ok_title: [256]u8 = @splat('a');
    const d = try decodeReq(try encReq(&buf, .{ .set_title = .{ .title = &ok_title } }), 0);
    try testing.expectEqual(@as(usize, 256), d.set_title.title.len);
    const long: [257]u8 = @splat('a');
    try testing.expectError(error.StringTooLong, encReq(&buf, .{ .set_title = .{ .title = &long } }));
    const st = @intFromEnum(p.RequestOp.set_title);
    var payload: [272]u8 = @splat('a');
    payload[0..4].* = le32(257);
    @memset(payload[261..], 0);
    try testing.expectError(error.StringTooLong, decodeReq(raw(&buf, st, 0, 1, &payload, null), 0));
}

test "title: invalid UTF-8 is refused" {
    var buf: [64]u8 = undefined;
    try testing.expectError(error.BadUtf8, encReq(&buf, .{ .set_title = .{ .title = "a\xffb" } }));
    const st = @intFromEnum(p.RequestOp.set_title);
    var payload: [8]u8 = .{ 3, 0, 0, 0, 'a', 0xC3, 'b', 0 };
    try testing.expectError(error.BadUtf8, decodeReq(raw(&buf, st, 0, 1, &payload, null), 0));
    payload = .{ 3, 0, 0, 0, 0xED, 0xA0, 0x80, 0 }; // a UTF-16 surrogate
    try testing.expectError(error.BadUtf8, decodeReq(raw(&buf, st, 0, 1, &payload, null), 0));
}

test "title: C0, DEL and C1 controls are stripped; other text is kept" {
    var buf: [128]u8 = undefined;
    const sent = "a\x00b\x1bc\x7fd\u{85}e\u{9f}f\u{a0}\u{e9}\u{1F600}\t";
    const d = try decodeReq(try encReq(&buf, .{ .set_title = .{ .title = sent } }), 0);
    try testing.expectEqualStrings("abcdef\u{a0}\u{e9}\u{1F600}", d.set_title.title);
    var out: [p.max_title_bytes]u8 = undefined;
    try testing.expectEqualStrings("ok", v.sanitizeTitle("\x01o\x02k\x03", &out));
}

// ---- names and MIME types ----

test "reject: client name empty, too long, with a control character, or not UTF-8" {
    var buf: [256]u8 = undefined;
    try testing.expectError(error.BadString, encReq(&buf, .{ .hello = .{ .protocol_version = 1, .client_name = "" } }));
    try testing.expectError(error.BadString, encReq(&buf, .{ .hello = .{ .protocol_version = 1, .client_name = "a\nb" } }));
    try testing.expectError(error.BadUtf8, encReq(&buf, .{ .hello = .{ .protocol_version = 1, .client_name = "a\xc0" } }));
    const long: [65]u8 = @splat('n');
    try testing.expectError(error.StringTooLong, encReq(&buf, .{ .hello = .{ .protocol_version = 1, .client_name = &long } }));
    _ = try decodeReq(try encReq(&buf, .{ .hello = .{ .protocol_version = 1, .client_name = "zterm-gui \u{e9}" } }), 0);
}

test "reject: keymap name that is not printable ASCII" {
    var buf: [64]u8 = undefined;
    try testing.expectError(error.BadString, codec.encodeEvent(&buf, 0, 1, .{ .welcome = .{ .version = 1, .scale = 1, .keymap_name = "us\u{e9}" } }));
    try testing.expectError(error.BadString, codec.encodeEvent(&buf, 0, 1, .{ .welcome = .{ .version = 1, .scale = 1, .keymap_name = "" } }));
}

test "reject: MIME type without a slash, with a space, empty or too long" {
    var buf: [512]u8 = undefined;
    const bad = [_][]const u8{ "textplain", "text/ plain", "", "text/\"x\"", "text\\/x" };
    for (bad) |m| {
        try testing.expectError(error.BadString, encReq(&buf, .{ .clipboard_request = .{ .serial = 1, .mime = m } }));
    }
    const long = "text/" ++ @as([123]u8, @splat('x'));
    try testing.expectError(error.StringTooLong, encReq(&buf, .{ .clipboard_request = .{ .serial = 1, .mime = long } }));
    _ = try decodeReq(try encReq(&buf, .{ .clipboard_request = .{ .serial = 1, .mime = "text/plain;charset=utf-8" } }), 1);
}

test "reject: more MIME types than allowed" {
    var buf: [1024]u8 = undefined;
    const many: [p.max_mime_types + 1][]const u8 = @splat("text/plain");
    try testing.expectError(error.TooManyItems, encReq(&buf, .{ .clipboard_offer = .{ .serial = 1, .mime_types = &many } }));
    const ok = try encReq(&buf, .{ .clipboard_offer = .{ .serial = 1, .mime_types = many[0..p.max_mime_types] } });
    std.mem.writeInt(u32, ok[20..24], p.max_mime_types + 1, .little);
    try testing.expectError(error.TooManyItems, decodeReq(ok, 0));
}

// ---- damage ----

test "reject: more damage rectangles than allowed" {
    var buf: [2048]u8 = undefined;
    const r: p.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    const many: [p.max_damage_rects + 1]p.Rect = @splat(r);
    try testing.expectError(error.TooManyItems, encReq(&buf, .{ .damage = .{ .rects = &many } }));
    const ok = try encReq(&buf, .{ .damage = .{ .rects = many[0..p.max_damage_rects] } });
    std.mem.writeInt(u32, ok[16..20], p.max_damage_rects + 1, .little);
    try testing.expectError(error.TooManyItems, decodeReq(ok, 0));
}

test "reject: damage rectangle with a negative size or an edge past i32" {
    var buf: [64]u8 = undefined;
    const max = std.math.maxInt(i32);
    const bad = [_]p.Rect{
        .{ .x = 0, .y = 0, .width = -1, .height = 1 },
        .{ .x = 0, .y = 0, .width = 1, .height = -1 },
        .{ .x = max, .y = 0, .width = 1, .height = 1 },
        .{ .x = 0, .y = max - 1, .width = 1, .height = 2 },
    };
    for (bad) |r| {
        try testing.expectError(error.RectOverflow, v.checkRect(r));
        const dmg = @intFromEnum(p.RequestOp.damage);
        var payload: [24]u8 = @splat(0);
        payload[0..4].* = le32(1);
        std.mem.writeInt(i32, payload[4..8], r.x, .little);
        std.mem.writeInt(i32, payload[8..12], r.y, .little);
        std.mem.writeInt(i32, payload[12..16], r.width, .little);
        std.mem.writeInt(i32, payload[16..20], r.height, .little);
        try testing.expectError(error.RectOverflow, decodeReq(raw(&buf, dmg, 0, 1, &payload, null), 0));
    }
    try v.checkRect(.{ .x = max - 1, .y = std.math.minInt(i32), .width = 1, .height = max });
}

// ---- enumerations ----

test "reject: values outside their enumerations" {
    var buf: [64]u8 = undefined;
    var s: codec.Scratch = .{};
    // format 0
    const bc = try encReq(&buf, .{ .buffer_create = .{ .new_id = 3, .format = .xrgb8888, .offset = 0, .width = 1, .height = 1, .stride = 4 } });
    std.mem.writeInt(u32, bc[20..24], 0, .little);
    try testing.expectError(error.BadEnum, decodeReq(bc, 1));
    // key state 3, unknown modifier bit
    var kb: [64]u8 = undefined;
    const key = try codec.encodeEvent(&kb, 4, 1, .{ .key = .{ .serial = 1, .keycode = 1, .state = .pressed, .keysym = 1, .modifiers = .{}, .utf8 = "" } });
    std.mem.writeInt(u32, key[24..28], 3, .little);
    try testing.expectError(error.BadEnum, codec.decodeEvent(key, 0, &s));
    std.mem.writeInt(u32, key[24..28], 1, .little);
    std.mem.writeInt(u32, key[32..36], 1 << 31, .little);
    try testing.expectError(error.BadEnum, codec.decodeEvent(key, 0, &s));
    // button state 2, axis 2, configure state bit 31
    const btn = try codec.encodeEvent(&kb, 4, 1, .{ .pointer_button = .{ .serial = 1, .button = 0x110, .state = .pressed } });
    std.mem.writeInt(u32, btn[24..28], 2, .little);
    try testing.expectError(error.BadEnum, codec.decodeEvent(btn, 0, &s));
    const axis = try codec.encodeEvent(&kb, 4, 1, .{ .pointer_axis = .{ .axis = .horizontal, .value = 256 } });
    std.mem.writeInt(u32, axis[16..20], 2, .little);
    try testing.expectError(error.BadEnum, codec.decodeEvent(axis, 0, &s));
    const cfg = try codec.encodeEvent(&kb, 4, 1, .{ .configure = .{ .serial = 1, .width = 1, .height = 1, .states = .{} } });
    std.mem.writeInt(u32, cfg[28..32], 1 << 31, .little);
    try testing.expectError(error.BadEnum, codec.decodeEvent(cfg, 0, &s));
}

// ---- buffers ----

fn bufferCreate(width: u32, height: u32, stride: u32, offset: u64) p.BufferCreate {
    return .{ .new_id = 3, .format = .argb8888, .offset = offset, .width = width, .height = height, .stride = stride };
}

test "reject: zero or oversized buffer dimensions" {
    var buf: [64]u8 = undefined;
    try testing.expectError(error.ZeroSize, encReq(&buf, .{ .buffer_create = bufferCreate(0, 1, 4, 0) }));
    try testing.expectError(error.ZeroSize, encReq(&buf, .{ .buffer_create = bufferCreate(1, 0, 4, 0) }));
    try testing.expectError(error.SizeTooLarge, encReq(&buf, .{ .buffer_create = bufferCreate(p.max_dimension + 1, 1, (p.max_dimension + 1) * 4, 0) }));
    try testing.expectError(error.SizeTooLarge, encReq(&buf, .{ .buffer_create = bufferCreate(1, p.max_dimension + 1, 4, 0) }));
    const ok = try encReq(&buf, .{ .buffer_create = bufferCreate(1, 1, 4, 0) });
    std.mem.writeInt(u32, ok[32..36], 0, .little); // width
    try testing.expectError(error.ZeroSize, decodeReq(ok, 1));
}

test "reject: stride below width * 4 or not a multiple of 4; offset not a multiple of 4" {
    var buf: [64]u8 = undefined;
    try testing.expectError(error.StrideTooSmall, encReq(&buf, .{ .buffer_create = bufferCreate(10, 1, 36, 0) }));
    try testing.expectError(error.StrideUnaligned, encReq(&buf, .{ .buffer_create = bufferCreate(10, 1, 42, 0) }));
    try testing.expectError(error.OffsetUnaligned, encReq(&buf, .{ .buffer_create = bufferCreate(10, 1, 40, 2) }));
    // width * 4 computed without wrapping: 16384 * 4 fits, so a stride of 0 must not pass.
    try testing.expectError(error.StrideTooSmall, v.checkBufferCreate(bufferCreate(p.max_dimension, 1, 0, 0)));
    const ok = try encReq(&buf, .{ .buffer_create = bufferCreate(10, 1, 40, 0) });
    std.mem.writeInt(u32, ok[40..44], 36, .little); // stride
    try testing.expectError(error.StrideTooSmall, decodeReq(ok, 1));
}

test "buffer layout: offset + stride * height must fit the memfd, in overflow-checked arithmetic" {
    try v.validateBufferLayout(bufferCreate(10, 10, 40, 0), 400);
    try v.validateBufferLayout(bufferCreate(10, 10, 40, 4), 404);
    try testing.expectError(error.BufferOutOfBounds, v.validateBufferLayout(bufferCreate(10, 10, 40, 4), 403));
    try testing.expectError(error.BufferOutOfBounds, v.validateBufferLayout(bufferCreate(10, 10, 40, 0), 0));
    // 0x4000_0000 * 4 wraps to 0 in u32 arithmetic and would fit any memfd.
    try testing.expectError(error.BufferOutOfBounds, v.validateBufferLayout(bufferCreate(4, 4, 0x4000_0000, 0), 4096));
    // offset + size wraps in u64.
    try testing.expectError(error.BufferOutOfBounds, v.validateBufferLayout(bufferCreate(1, 1, 4, std.math.maxInt(u64) - 3), std.math.maxInt(u64)));
    // The static rules apply here too.
    try testing.expectError(error.StrideTooSmall, v.validateBufferLayout(bufferCreate(10, 1, 4, 0), 4096));
}

test "reject: window size limit over the maximum" {
    var buf: [64]u8 = undefined;
    _ = try decodeReq(try encReq(&buf, .{ .set_min_size = .{ .width = 0, .height = p.max_dimension } }), 0);
    try testing.expectError(error.SizeTooLarge, encReq(&buf, .{ .set_max_size = .{ .width = p.max_dimension + 1, .height = 0 } }));
    const ok = try encReq(&buf, .{ .set_max_size = .{ .width = 1, .height = 1 } });
    std.mem.writeInt(u32, ok[20..24], 0xFFFF_FFFF, .little);
    try testing.expectError(error.SizeTooLarge, decodeReq(ok, 0));
}

test "encode: a buffer too small for the message is NoSpace, never a partial message" {
    var buf: [20]u8 = undefined;
    try testing.expectError(error.NoSpace, encReq(&buf, .{ .hello = .{ .protocol_version = 1, .client_name = "zterm" } }));
    var big: [8192]u8 = undefined;
    const title: [256]u8 = @splat('t');
    _ = try encReq(&big, .{ .set_title = .{ .title = &title } });
}
