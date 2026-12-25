//! CBOR (RFC 8949). `parse` checks a whole item once, without allocating: that it is well-formed,
//! that strings are UTF-8, that no map has a key twice, and, when asked, that it is in the
//! deterministic form of section 4.2.1. The `Item` it returns is a view into the input.
//! `Encoder` writes preferred serializations into a caller's buffer.

const std = @import("std");

pub const Error = error{
    /// The input ends inside an item.
    Truncated,
    /// Not CBOR (RFC 8949 appendix F).
    Malformed,
    /// Bytes after the item.
    TrailingData,
    /// Nested deeper than `Options.max_depth`.
    TooDeep,
    /// Looking for repeated keys would take too long. Maps with sorted keys never cause this.
    TooComplex,
    DuplicateKey,
    InvalidUtf8,
    /// Well-formed, but not in the deterministic form.
    NotDeterministic,
    TagNotAllowed,
};

/// The most levels `parse` can be asked for.
pub const max_nesting = 32;

pub const Options = struct {
    /// Core deterministic encoding, RFC 8949 section 4.2.1: shortest arguments and floats,
    /// definite lengths, map keys in bytewise order. The one NaN allowed is f97e00.
    deterministic: bool = false,
    /// With `deterministic`: take floats of any width as they are.
    any_float: bool = false,
    tags: bool = true,
    /// Arrays, maps, tags and strings in pieces each count as one level.
    max_depth: u8 = 16,

    /// The CTAP2 canonical CBOR encoding form (CTAP 2.1 section 8). Its key order is the
    /// bytewise order for every key that is not itself an array or a map, and CTAP has none.
    pub const ctap2: Options = .{ .deterministic = true, .any_float = true, .tags = false, .max_depth = 8 };
};

/// The one item that is all of `bytes`.
pub fn parse(bytes: []const u8, options: Options) Error!Item {
    const item = try parsePrefix(bytes, options);
    if (item.raw.len != bytes.len) return error.TrailingData;
    return item;
}

const Head = struct {
    major: u3,
    info: u5,
    arg: u64,
    len: u8,

    fn indefinite(h: Head) bool {
        return h.info == 31;
    }

    /// RFC 8949 section 4.1: the argument in the fewest bytes.
    fn shortest(h: Head) bool {
        return switch (h.info) {
            24 => h.arg >= 24,
            25 => h.arg > 0xff,
            26 => h.arg > 0xffff,
            27 => h.arg > 0xffff_ffff,
            else => true,
        };
    }
};

fn readHead(bytes: []const u8) Error!Head {
    if (bytes.len == 0) return error.Truncated;
    const major: u3 = @intCast(bytes[0] >> 5);
    const info: u5 = @truncate(bytes[0]);
    const extra: u8 = switch (info) {
        0...23 => return .{ .major = major, .info = info, .arg = info, .len = 1 },
        24 => 1,
        25 => 2,
        26 => 4,
        27 => 8,
        28...30 => return error.Malformed,
        31 => switch (major) {
            2...5 => return .{ .major = major, .info = info, .arg = 0, .len = 1 },
            // 0xff is dealt with where a break may stand.
            else => return error.Malformed,
        },
    };
    if (bytes.len < 1 + @as(usize, extra)) return error.Truncated;
    const arg = std.mem.readVarInt(u64, bytes[1..][0..extra], .big);
    // RFC 8949 section 3.3: simple values below 32 have one spelling only.
    if (major == 7 and info == 24 and arg < 32) return error.Malformed;
    return .{ .major = major, .info = info, .arg = arg, .len = 1 + extra };
}

const Frame = struct {
    kind: enum { array, map, tag, pieces },
    /// Items still to come; for a map, keys and values. Unused when `indefinite`.
    left: u64,
    indefinite: bool,
    start: usize,
    /// Where the contents begin.
    body: usize,
    /// Major type of the pieces of a string.
    major: u3 = 0,
    /// The next item of a map is a key.
    key: bool = true,
    previous: ?[]const u8 = null,
    /// The keys are not in order, or one is not in its shortest form: comparing neighbours does
    /// not find every repeated key.
    pairwise: bool = false,
};

/// The item at the front of `bytes`; `Item.raw` says how long it is.
pub fn parsePrefix(bytes: []const u8, options: Options) Error!Item {
    var stack: [max_nesting]Frame = undefined;
    var depth: usize = 0;
    const max_depth = @min(options.max_depth, max_nesting);
    var budget: usize = duplicate_budget;
    var at: usize = 0;
    // Set by any head that is not in its shortest form; read and cleared at map keys.
    var loose = false;

    while (true) {
        var start = at;
        var complete = true;
        if (depth > 0 and stack[depth - 1].indefinite and at < bytes.len and bytes[at] == 0xff) {
            const top = &stack[depth - 1];
            if (top.kind == .map and !top.key) return error.Malformed;
            at += 1;
            start = top.start;
            if (top.kind == .map and top.pairwise) try findDuplicate(bytes[top.body .. at - 1], &budget);
            loose = true;
            depth -= 1;
        } else {
            const h = try readHead(bytes[at..]);
            if (depth > 0 and stack[depth - 1].kind == .pieces and
                (h.major != stack[depth - 1].major or h.indefinite())) return error.Malformed;
            at += h.len;
            const rest = bytes.len - at;
            if (h.major != 7 and (h.indefinite() or !h.shortest())) {
                if (options.deterministic) return error.NotDeterministic;
                loose = true;
            }
            switch (h.major) {
                0, 1 => {},
                2, 3 => if (h.indefinite()) {
                    complete = false;
                } else {
                    if (h.arg > rest) return error.Truncated;
                    const len: usize = @intCast(h.arg);
                    if (h.major == 3 and !std.unicode.utf8ValidateSlice(bytes[at..][0..len])) return error.InvalidUtf8;
                    at += len;
                },
                4 => {
                    if (h.arg > rest) return error.Truncated;
                    complete = !h.indefinite() and h.arg == 0;
                },
                5 => {
                    if (h.arg > rest / 2) return error.Truncated;
                    complete = !h.indefinite() and h.arg == 0;
                },
                6 => {
                    if (!options.tags) return error.TagNotAllowed;
                    complete = false;
                },
                7 => if (options.deterministic and !options.any_float and !shortestFloat(h)) return error.NotDeterministic,
            }
            if (!complete) {
                if (depth == max_depth) return error.TooDeep;
                stack[depth] = .{
                    .kind = switch (h.major) {
                        2, 3 => .pieces,
                        4 => .array,
                        5 => .map,
                        else => .tag,
                    },
                    .left = switch (h.major) {
                        5 => h.arg * 2,
                        6 => 1,
                        else => h.arg,
                    },
                    .indefinite = h.indefinite(),
                    .start = start,
                    .body = at,
                    .major = h.major,
                };
                depth += 1;
                loose = false;
                continue;
            }
        }

        // bytes[start..at] is a complete item; it may complete those around it.
        while (true) {
            if (depth == 0) return .{ .raw = bytes[0..at] };
            const top = &stack[depth - 1];
            if (top.kind == .map) {
                if (top.key) {
                    const key = bytes[start..at];
                    if (loose) top.pairwise = true;
                    if (top.previous) |p| switch (std.mem.order(u8, p, key)) {
                        .lt => {},
                        .eq => return error.DuplicateKey,
                        .gt => {
                            if (options.deterministic) return error.NotDeterministic;
                            top.pairwise = true;
                        },
                    };
                    top.previous = key;
                }
                top.key = !top.key;
            }
            loose = false;
            if (top.indefinite) break;
            top.left -= 1;
            if (top.left != 0) break;
            if (top.kind == .map and top.pairwise) try findDuplicate(bytes[top.body..at], &budget);
            // A map or an array that is itself a key.
            loose = top.pairwise;
            start = top.start;
            depth -= 1;
        }
    }
}

fn shortestFloat(h: Head) bool {
    switch (h.info) {
        25 => {
            const v: f16 = @bitCast(@as(u16, @intCast(h.arg)));
            return !std.math.isNan(v) or h.arg == 0x7e00;
        },
        26 => {
            const v: f32 = @bitCast(@as(u32, @intCast(h.arg)));
            return !std.math.isNan(v) and @as(f32, @as(f16, @floatCast(v))) != v;
        },
        27 => {
            const v: f64 = @bitCast(h.arg);
            return !std.math.isNan(v) and @as(f64, @as(f32, @floatCast(v))) != v;
        },
        else => return true,
    }
}

/// Heads that may be read, over a whole input, to compare the keys of unsorted maps with each
/// other. An unsorted map of 100 pairs takes some 20,000.
const duplicate_budget = 1 << 18;

/// Keys that are integers or strings are compared by value, others by their bytes.
fn findDuplicate(pairs: []const u8, budget: *usize) Error!void {
    var i: usize = 0;
    while (i < pairs.len) {
        const key: Item = .{ .raw = pairs[i..][0 .. extent(pairs[i..], budget) orelse return error.TooComplex] };
        i += key.raw.len;
        i += extent(pairs[i..], budget) orelse return error.TooComplex;
        var j = i;
        while (j < pairs.len) {
            const other: Item = .{ .raw = pairs[j..][0 .. extent(pairs[j..], budget) orelse return error.TooComplex] };
            if (sameKey(key, other)) return error.DuplicateKey;
            j += other.raw.len;
            j += extent(pairs[j..], budget) orelse return error.TooComplex;
        }
    }
}

fn sameKey(a: Item, b: Item) bool {
    if (std.mem.eql(u8, a.raw, b.raw)) return true;
    const ha = readHead(a.raw) catch return false;
    const hb = readHead(b.raw) catch return false;
    if (ha.major != hb.major) return false;
    switch (ha.major) {
        0, 1 => return ha.arg == hb.arg,
        2, 3 => {
            // Byte by byte, because the pieces need not line up.
            var pa = a.pieces().?;
            var pb = b.pieces().?;
            var sa: []const u8 = "";
            var sb: []const u8 = "";
            while (true) {
                while (sa.len == 0) sa = pa.next() orelse break;
                while (sb.len == 0) sb = pb.next() orelse break;
                const n = @min(sa.len, sb.len);
                if (n == 0) return sa.len == sb.len;
                if (!std.mem.eql(u8, sa[0..n], sb[0..n])) return false;
                sa = sa[n..];
                sb = sb[n..];
            }
        },
        else => return false,
    }
}

/// The length of the item at the front of `bytes`, which `parsePrefix` has accepted. Null when
/// the budget runs out, or for bytes it has not accepted.
fn extent(bytes: []const u8, budget: ?*usize) ?usize {
    const endless = std.math.maxInt(u64);
    var left: [max_nesting + 1]u64 = undefined;
    left[0] = 1;
    var depth: usize = 0;
    var at: usize = 0;
    while (true) {
        while (left[depth] == 0) {
            if (depth == 0) return at;
            depth -= 1;
        }
        if (budget) |b| {
            if (b.* == 0) return null;
            b.* -= 1;
        }
        if (left[depth] == endless) {
            if (at < bytes.len and bytes[at] == 0xff) {
                at += 1;
                left[depth] = 0;
                continue;
            }
        } else left[depth] -= 1;
        const h = readHead(bytes[@min(at, bytes.len)..]) catch return null;
        at += h.len;
        const inside: u64 = switch (h.major) {
            0, 1, 7 => 0,
            2, 3 => if (h.indefinite()) endless else {
                if (h.arg > bytes.len - at) return null;
                at += @intCast(h.arg);
                continue;
            },
            4 => if (h.indefinite()) endless else h.arg,
            5 => if (h.indefinite()) endless else std.math.mul(u64, h.arg, 2) catch return null,
            6 => 1,
        };
        if (inside == 0) continue;
        if (depth == max_nesting) return null;
        depth += 1;
        left[depth] = inside;
    }
}

/// A view of one item. Only `parse` and `parsePrefix` make them; the accessors return null when
/// the item is of another type.
pub const Item = struct {
    raw: []const u8,

    pub const Kind = enum { unsigned, negative, bytes, text, array, map, tag, simple, float };

    fn head(item: Item) Head {
        return readHead(item.raw) catch .{ .major = 7, .info = 23, .arg = 23, .len = 1 };
    }

    pub fn kind(item: Item) Kind {
        const h = item.head();
        return switch (h.major) {
            0 => .unsigned,
            1 => .negative,
            2 => .bytes,
            3 => .text,
            4 => .array,
            5 => .map,
            6 => .tag,
            7 => if (h.info >= 25) .float else .simple,
        };
    }

    pub fn unsigned(item: Item) ?u64 {
        const h = item.head();
        return if (h.major == 0) h.arg else null;
    }

    /// Null also for integers outside i64.
    pub fn integer(item: Item) ?i64 {
        const h = item.head();
        const v = std.math.cast(i64, h.arg) orelse return null;
        return switch (h.major) {
            0 => v,
            1 => -1 - v,
            else => null,
        };
    }

    /// Null also for a string in pieces; see `pieces`.
    pub fn bytes(item: Item) ?[]const u8 {
        return item.string(2);
    }

    /// Null also for a string in pieces; see `pieces`.
    pub fn text(item: Item) ?[]const u8 {
        return item.string(3);
    }

    fn string(item: Item, major: u3) ?[]const u8 {
        const h = item.head();
        if (h.major != major or h.indefinite()) return null;
        return item.raw[h.len..];
    }

    /// The parts of a byte or text string, whichever way it was sent.
    pub fn pieces(item: Item) ?Pieces {
        const h = item.head();
        if (h.major != 2 and h.major != 3) return null;
        return .{ .rest = if (h.indefinite()) item.raw[1..] else item.raw };
    }

    pub fn boolean(item: Item) ?bool {
        return switch (item.simple() orelse return null) {
            20 => false,
            21 => true,
            else => null,
        };
    }

    pub fn isNull(item: Item) bool {
        return item.simple() == 22;
    }

    /// False is 20, true 21, null 22, undefined 23.
    pub fn simple(item: Item) ?u8 {
        const h = item.head();
        return if (h.major == 7 and h.info <= 24) @intCast(h.arg) else null;
    }

    pub fn float(item: Item) ?f64 {
        const h = item.head();
        if (h.major != 7) return null;
        return switch (h.info) {
            25 => @as(f16, @bitCast(@as(u16, @truncate(h.arg)))),
            26 => @as(f32, @bitCast(@as(u32, @truncate(h.arg)))),
            27 => @bitCast(h.arg),
            else => null,
        };
    }

    pub const Tagged = struct { number: u64, content: Item };

    pub fn tag(item: Item) ?Tagged {
        const h = item.head();
        if (h.major != 6) return null;
        return .{ .number = h.arg, .content = .{ .raw = item.raw[h.len..] } };
    }

    pub fn array(item: Item) ?Array {
        const h = item.head();
        if (h.major != 4) return null;
        return .{ .rest = item.raw[h.len..], .indefinite = h.indefinite() };
    }

    pub fn map(item: Item) ?Map {
        const h = item.head();
        if (h.major != 5) return null;
        return .{ .items = .{ .rest = item.raw[h.len..], .indefinite = h.indefinite() } };
    }
};

pub const Pieces = struct {
    rest: []const u8,

    pub fn next(p: *Pieces) ?[]const u8 {
        if (p.rest.len == 0 or p.rest[0] == 0xff) return null;
        const h = readHead(p.rest) catch return null;
        if (h.arg > p.rest.len - h.len) return null;
        const len: usize = @intCast(h.arg);
        defer p.rest = p.rest[h.len + len ..];
        return p.rest[h.len..][0..len];
    }
};

/// Iterates; copy it to start again.
pub const Array = struct {
    rest: []const u8,
    indefinite: bool,

    pub fn next(a: *Array) ?Item {
        if (a.rest.len == 0 or (a.indefinite and a.rest[0] == 0xff)) return null;
        const len = extent(a.rest, null) orelse return null;
        defer a.rest = a.rest[len..];
        return .{ .raw = a.rest[0..len] };
    }

    pub fn count(a: Array) usize {
        var copy = a;
        var n: usize = 0;
        while (copy.next()) |_| n += 1;
        return n;
    }
};

/// Iterates; copy it to start again.
pub const Map = struct {
    items: Array,

    pub const Pair = struct { key: Item, value: Item };

    pub fn next(m: *Map) ?Pair {
        const key = m.items.next() orelse return null;
        return .{ .key = key, .value = m.items.next() orelse return null };
    }

    pub fn count(m: Map) usize {
        return m.items.count() / 2;
    }

    pub fn get(m: Map, key: []const u8) ?Item {
        var copy = m;
        while (copy.next()) |p| if (p.key.text()) |t| if (std.mem.eql(u8, t, key)) return p.value;
        return null;
    }

    pub fn getInt(m: Map, key: i64) ?Item {
        var copy = m;
        while (copy.next()) |p| if (p.key.integer() == key) return p.value;
        return null;
    }
};

/// Writes items one after the other. Counts are given before their contents, and map keys must
/// be written in bytewise order of their encodings; `finish` checks both.
pub const Encoder = struct {
    buffer: []u8,
    end: usize = 0,

    pub const Error = error{NoSpaceLeft};
    const E = Encoder.Error;

    pub fn init(buffer: []u8) Encoder {
        return .{ .buffer = buffer };
    }

    /// What was written, if it is one item in deterministic form.
    pub fn finish(e: *const Encoder) cbor.Error![]const u8 {
        const out = e.buffer[0..e.end];
        _ = try parse(out, .{ .deterministic = true, .max_depth = max_nesting });
        return out;
    }

    /// Bytes that are already CBOR.
    pub fn raw(e: *Encoder, encoded: []const u8) E!void {
        if (encoded.len > e.buffer.len - e.end) return error.NoSpaceLeft;
        @memcpy(e.buffer[e.end..][0..encoded.len], encoded);
        e.end += encoded.len;
    }

    fn head(e: *Encoder, major: u3, arg: u64) E!void {
        var b: [9]u8 = undefined;
        const m = @as(u8, major) << 5;
        const n: usize = switch (arg) {
            0...23 => 0,
            24...0xff => 1,
            0x100...0xffff => 2,
            0x1_0000...0xffff_ffff => 4,
            else => 8,
        };
        b[0] = m | switch (n) {
            0 => @as(u8, @intCast(arg)),
            1 => 24,
            2 => 25,
            4 => 26,
            else => 27,
        };
        var full: [8]u8 = undefined;
        std.mem.writeInt(u64, &full, arg, .big);
        @memcpy(b[1..][0..n], full[8 - n ..]);
        return e.raw(b[0 .. 1 + n]);
    }

    pub fn unsigned(e: *Encoder, v: u64) E!void {
        return e.head(0, v);
    }

    pub fn integer(e: *Encoder, v: i64) E!void {
        return if (v >= 0) e.head(0, @intCast(v)) else e.head(1, @intCast(-1 - v));
    }

    pub fn bytes(e: *Encoder, v: []const u8) E!void {
        try e.head(2, v.len);
        return e.raw(v);
    }

    pub fn text(e: *Encoder, v: []const u8) E!void {
        try e.head(3, v.len);
        return e.raw(v);
    }

    pub fn array(e: *Encoder, count: u64) E!void {
        return e.head(4, count);
    }

    /// `count` pairs follow.
    pub fn map(e: *Encoder, count: u64) E!void {
        return e.head(5, count);
    }

    pub fn tag(e: *Encoder, number: u64) E!void {
        return e.head(6, number);
    }

    pub fn boolean(e: *Encoder, v: bool) E!void {
        return e.head(7, if (v) 21 else 20);
    }

    pub fn nil(e: *Encoder) E!void {
        return e.head(7, 22);
    }

    /// The shortest float with the same value (RFC 8949 section 4.2.2); every NaN is f97e00.
    pub fn float(e: *Encoder, v: f64) E!void {
        if (std.math.isNan(v)) return e.raw(&.{ 0xf9, 0x7e, 0x00 });
        var b: [9]u8 = undefined;
        const single: f32 = @floatCast(v);
        if (single != v) {
            b[0] = 0xfb;
            std.mem.writeInt(u64, b[1..9], @bitCast(v), .big);
            return e.raw(&b);
        }
        const half: f16 = @floatCast(single);
        if (half != single) {
            b[0] = 0xfa;
            std.mem.writeInt(u32, b[1..5], @bitCast(single), .big);
            return e.raw(b[0..5]);
        }
        b[0] = 0xf9;
        std.mem.writeInt(u16, b[1..3], @bitCast(half), .big);
        return e.raw(b[0..3]);
    }
};

const cbor = @This();
