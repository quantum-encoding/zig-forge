//! What a window shows, in words: the memory that a program writes when it is asked, and that whoever asked reads. It
//! needs nothing but std, so that a reader need not have the toolkit. Numbers are in the machine's byte order: the
//! memory never leaves it.

const std = @import("std");

/// Of the memory, which whoever asks makes, all zero.
pub const size = 256 << 10;
pub const max_elements = 2048;
pub const max_name = 256;
pub const max_value = 1024;

pub const State = enum(u32) { asked = 0, done = 1, _ };

pub const Role = enum(u16) { text = 1, button, field, list, row, menu, menu_item, dialog, tab, table, terminal, line, _ };

pub const Flags = packed struct(u16) {
    focused: bool = false,
    disabled: bool = false,
    /// The row, tab or entry that is chosen.
    chosen: bool = false,
    /// There is something in it that is not told, not even how long it is, or whether it is empty.
    secret: bool = false,
    name_cut: bool = false,
    /// The value, or the part of it that is on the screen, is longer than what is here.
    value_cut: bool = false,
    _reserved: u10 = 0,
};

pub const Header = extern struct {
    /// Written last.
    state: State = .asked,
    count: u32 = 0,
    /// Elements for which there was no room.
    left_out: u32 = 0,
    text_len: u32 = 0,
};

/// Its place is what of it can be seen, in pixels from the window's top left corner, without the frame.
const Raw = extern struct {
    role: u16,
    flags: u16,
    /// 0, or one more than the index of the element that it is in.
    parent: u32,
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    name_at: u32,
    value_at: u32,
    name_len: u16,
    value_len: u16,
};
const raw_at = std.mem.alignForward(usize, @sizeOf(Header), 16);
const text_at = raw_at + max_elements * @sizeOf(Raw);
const text_room = size - text_at;

pub const Place = struct { x: u32 = 0, y: u32 = 0, w: u32 = 0, h: u32 = 0 };

pub const Element = struct {
    role: Role,
    flags: Flags = .{},
    parent: ?u32 = null,
    place: Place,
    name: []const u8 = "",
    value: []const u8 = "",
};

/// At most `most` bytes, and no part of a character at the end.
pub fn head(text: []const u8, most: usize) []const u8 {
    if (text.len <= most) return text;
    var n = most;
    while (n > 0 and most - n < 3 and text[n] & 0xc0 == 0x80) n -= 1;
    return text[0..n];
}

pub const Writer = struct {
    bytes: *align(8) [size]u8,
    header: Header = .{},

    /// Its index, or null if there was no room.
    pub fn add(w: *Writer, e: Element) ?u32 {
        const name = head(e.name, max_name);
        // This is the one way out of the program, so what is secret ends here, whatever the caller gave.
        const value = if (e.flags.secret) "" else head(e.value, max_value);
        const i = w.header.count;
        if (i == max_elements or w.header.text_len + name.len + value.len > text_room) {
            w.header.left_out +|= 1;
            return null;
        }
        var flags = e.flags;
        flags.name_cut = flags.name_cut or name.len < e.name.len;
        flags.value_cut = !flags.secret and (flags.value_cut or value.len < e.value.len);
        const name_at = w.text(name);
        const value_at = w.text(value);
        const raw: Raw = .{
            .role = @intFromEnum(e.role),
            .flags = @bitCast(flags),
            .parent = if (e.parent) |p| p + 1 else 0,
            .x = e.place.x,
            .y = e.place.y,
            .w = e.place.w,
            .h = e.place.h,
            .name_at = name_at,
            .value_at = value_at,
            .name_len = @intCast(name.len),
            .value_len = @intCast(value.len),
        };
        @memcpy(w.bytes[raw_at + i * @sizeOf(Raw) ..][0..@sizeOf(Raw)], std.mem.asBytes(&raw));
        w.header.count = i + 1;
        return i;
    }

    fn text(w: *Writer, t: []const u8) u32 {
        const at = w.header.text_len;
        @memcpy(w.bytes[text_at + at ..][0..t.len], t);
        w.header.text_len = at + @as(u32, @intCast(t.len));
        return at;
    }

    /// Nothing may be added after it.
    pub fn done(w: *Writer) void {
        const h: *Header = @ptrCast(w.bytes);
        h.count = w.header.count;
        h.left_out = w.header.left_out;
        h.text_len = w.header.text_len;
        @atomicStore(State, &h.state, .done, .release);
    }
};

pub const Reader = struct {
    bytes: *align(8) const [size]u8,
    count: u32,
    left_out: u32,
    text_len: u32,

    /// `bytes` is a copy that the program cannot write any more: every number in it is its own and is checked.
    pub fn init(bytes: *align(8) const [size]u8) error{Wrong}!Reader {
        const h: *const Header = @ptrCast(bytes);
        if (h.state != .done or h.count > max_elements or h.text_len > text_room) return error.Wrong;
        return .{ .bytes = bytes, .count = h.count, .left_out = h.left_out, .text_len = h.text_len };
    }

    /// Of a window of `width` by `height`. The texts are any bytes.
    pub fn get(r: *const Reader, i: u32, width: u32, height: u32) error{Wrong}!Element {
        if (i >= r.count) return error.Wrong;
        var raw: Raw = undefined;
        @memcpy(std.mem.asBytes(&raw), r.bytes[raw_at + i * @sizeOf(Raw) ..][0..@sizeOf(Raw)]);
        const flags: Flags = @bitCast(raw.flags);
        const role: Role = @enumFromInt(raw.role);
        if (std.enums.tagName(Role, role) == null or flags._reserved != 0 or raw.parent > i) return error.Wrong;
        if (raw.w == 0 or raw.h == 0 or raw.x >= width or raw.y >= height or raw.w > width - raw.x or raw.h > height - raw.y) return error.Wrong;
        if (raw.name_len > max_name or raw.value_len > max_value or (flags.secret and raw.value_len != 0)) return error.Wrong;
        return .{
            .role = role,
            .flags = flags,
            .parent = if (raw.parent == 0) null else raw.parent - 1,
            .place = .{ .x = raw.x, .y = raw.y, .w = raw.w, .h = raw.h },
            .name = try r.text(raw.name_at, raw.name_len),
            .value = try r.text(raw.value_at, raw.value_len),
        };
    }

    fn text(r: *const Reader, at: u32, len: u16) error{Wrong}![]const u8 {
        if (at > r.text_len or len > r.text_len - at) return error.Wrong;
        return r.bytes[text_at + at ..][0..len];
    }
};

// ---- tests ----------------------------------------------------------------------------

const testing = std.testing;
var room: [size]u8 align(8) = undefined;

test "elements: what is written is read" {
    @memset(&room, 0);
    var w: Writer = .{ .bytes = &room };
    const place: Place = .{ .x = 1, .y = 2, .w = 30, .h = 4 };
    try testing.expectError(error.Wrong, Reader.init(&room));
    const list = w.add(.{ .role = .list, .place = place }).?;
    _ = w.add(.{ .role = .row, .parent = list, .place = place, .name = "a", .value = "bc", .flags = .{ .chosen = true } }).?;
    w.done();
    const r = try Reader.init(&room);
    try testing.expectEqual(2, r.count);
    const e = try r.get(1, 31, 6);
    try testing.expectEqualStrings("a", e.name);
    try testing.expectEqualStrings("bc", e.value);
    try testing.expect(e.role == .row and e.parent.? == list and e.flags.chosen and !e.flags.value_cut);
    try testing.expectEqual(place, e.place);
    // It ends outside of a window one pixel smaller.
    try testing.expectError(error.Wrong, r.get(1, 30, 6));
    try testing.expectError(error.Wrong, r.get(1, 31, 5));
    try testing.expectError(error.Wrong, r.get(2, 31, 6));
}

test "elements: a secret is not in the memory, whatever the caller gave" {
    @memset(&room, 0);
    var w: Writer = .{ .bytes = &room };
    _ = w.add(.{ .role = .field, .place = .{ .w = 1, .h = 1 }, .name = "Key", .value = "xyzzy-31", .flags = .{ .secret = true, .value_cut = true } });
    w.done();
    try testing.expect(std.mem.indexOf(u8, &room, "xyzzy") == null);
    const e = try (try Reader.init(&room)).get(0, 1, 1);
    try testing.expect(e.flags.secret and !e.flags.value_cut and e.value.len == 0);
}

test "elements: long texts end at a whole character, and too many elements are counted" {
    try testing.expectEqualStrings("ab", head("ab\u{2022}", 4));
    try testing.expectEqualStrings("ab\u{2022}", head("ab\u{2022}c", 5));
    try testing.expectEqual(3, head("\x80\x80\x80\x80\x80\x80\x80\x80", 6).len);
    @memset(&room, 0);
    var w: Writer = .{ .bytes = &room };
    const xs: [max_value - 1]u8 = @splat('x');
    const long = xs ++ "\u{2022}".*;
    _ = w.add(.{ .role = .field, .place = .{ .w = 1, .h = 1 }, .value = &long }).?;
    var n: u32 = 1;
    while (w.add(.{ .role = .text, .place = .{ .w = 1, .h = 1 }, .value = long[0..max_value] })) |_| n += 1;
    _ = w.add(.{ .role = .text, .place = .{ .w = 1, .h = 1 }, .value = long[0..max_value] });
    w.done();
    const r = try Reader.init(&room);
    try testing.expect(r.count == n and r.left_out == 2);
    const e = try r.get(0, 1, 1);
    try testing.expect(e.flags.value_cut and e.value.len == max_value - 1);

    @memset(&room, 0);
    w = .{ .bytes = &room };
    for (0..max_elements) |_| try testing.expect(w.add(.{ .role = .text, .place = .{ .w = 1, .h = 1 } }) != null);
    try testing.expect(w.add(.{ .role = .text, .place = .{ .w = 1, .h = 1 } }) == null);
}

test "elements: any bytes are read or refused, and nothing beside them" {
    var prng = std.Random.DefaultPrng.init(0x656c_656d);
    const rng = prng.random();
    for (0..2000) |round| {
        rng.bytes(room[0..text_at]);
        const h: *Header = @ptrCast(&room);
        if (round % 4 != 0) h.* = .{ .state = .done, .count = rng.uintAtMost(u32, 8), .text_len = rng.uintAtMost(u32, 5000) };
        // Small numbers, so that many get through.
        const raws: [*]Raw = @ptrCast(@alignCast(room[raw_at..].ptr));
        if (round % 2 == 0) for (raws[0..8]) |*e| {
            inline for (.{ "parent", "x", "y", "w", "h", "name_at", "value_at" }) |f| @field(e, f) %= 6000;
            e.role %= 14;
            e.flags %= 64;
            e.name_len %= 300;
            e.value_len %= 1100;
        };
        const r = Reader.init(&room) catch continue;
        for (0..r.count) |i| {
            const e = r.get(@intCast(i), 8000, 8000) catch continue;
            for ([_][]const u8{ e.name, e.value }) |t| {
                const at = @intFromPtr(t.ptr) - @intFromPtr(&room);
                try testing.expect(at >= text_at and at + t.len <= text_at + r.text_len);
            }
            try testing.expect(e.place.x + e.place.w <= 8000 and e.place.y + e.place.h <= 8000);
        }
    }
}
