//! Bencoding (BEP 3), strictly: one value has one encoding, and everything else is refused.
//! Integers and lengths have no leading zeros, there is no "-0", dictionary keys are in
//! ascending byte order without repeats. Integers must fit in 64 bits.

const std = @import("std");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The input ends inside a value.
    Truncated,
    InvalidBencoding,
    IntegerTooLarge,
    /// Dictionary keys out of order or repeated.
    KeyOrder,
    TooDeep,
    TooManyValues,
    /// Bytes after the value.
    TrailingData,
    OutOfMemory,
};

pub const Entry = struct { key: []const u8, value: Value };

pub const Dict = struct {
    /// In ascending key order.
    entries: []const Entry,
    /// The encoded bytes, for hashing.
    raw: []const u8,

    pub fn get(d: Dict, key: []const u8) ?Value {
        var low: usize = 0;
        var high = d.entries.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            switch (std.mem.order(u8, d.entries[mid].key, key)) {
                .eq => return d.entries[mid].value,
                .lt => low = mid + 1,
                .gt => high = mid,
            }
        }
        return null;
    }

    /// Null when absent or of another type; the same for the three below.
    pub fn getInt(d: Dict, key: []const u8) ?i64 {
        const v = d.get(key) orelse return null;
        return if (v == .int) v.int else null;
    }
    pub fn getString(d: Dict, key: []const u8) ?[]const u8 {
        const v = d.get(key) orelse return null;
        return if (v == .string) v.string else null;
    }
    pub fn getList(d: Dict, key: []const u8) ?[]const Value {
        const v = d.get(key) orelse return null;
        return if (v == .list) v.list else null;
    }
    pub fn getDict(d: Dict, key: []const u8) ?Dict {
        const v = d.get(key) orelse return null;
        return if (v == .dict) v.dict else null;
    }
};

pub const Value = union(enum) {
    int: i64,
    /// Part of the input.
    string: []const u8,
    list: []const Value,
    dict: Dict,
};

pub const Options = struct {
    max_depth: usize = limits.max_depth,
    max_values: usize = limits.max_values,
};

/// The one value `input` consists of. Strings point into `input`; lists and dictionaries are
/// in `arena`, which the caller frees as a whole, after an error too.
pub fn parse(arena: Allocator, input: []const u8, options: Options) Error!Value {
    const p = try parsePrefix(arena, input, options);
    if (p.len != input.len) return error.TrailingData;
    return p.value;
}

/// The value at the start of `input`, and how many bytes it takes.
pub fn parsePrefix(arena: Allocator, input: []const u8, options: Options) Error!struct { value: Value, len: usize } {
    var p: Parser = .{ .arena = arena, .input = input, .values_left = options.max_values, .sizes = try sizesOf(arena, input, options) };
    const value = try p.value(options.max_depth);
    return .{ .value = value, .len = p.pos };
}

/// How many values each list and dictionary holds, in the order they begin. Only used to take
/// memory once and not again and again as they grow, so whatever is wrong just ends it early.
fn sizesOf(arena: Allocator, input: []const u8, options: Options) error{OutOfMemory}![]const u32 {
    var sizes: std.ArrayList(u32) = .empty;
    var open: [limits.max_depth]u32 = undefined;
    var depth: usize = 0;
    var pos: usize = 0;
    var values: usize = 0;
    while (pos < input.len) {
        const c = input[pos];
        if (c == 'e') {
            if (depth == 0) break;
            depth -= 1;
            pos += 1;
        } else {
            // Keys are counted too: a dictionary has two of these for each entry.
            if (depth > 0) sizes.items[open[depth - 1]] += 1;
            values += 1;
            if (values > 2 * options.max_values) break;
            switch (c) {
                'i' => pos = 1 + (std.mem.indexOfScalarPos(u8, input, pos, 'e') orelse break),
                '0'...'9' => {
                    var n: usize = 0;
                    while (pos < input.len and input[pos] >= '0' and input[pos] <= '9') : (pos += 1) n = n *| 10 +| (input[pos] - '0');
                    if (pos == input.len or n > input.len - pos - 1) break;
                    pos += 1 + n;
                },
                'l', 'd' => {
                    if (depth == @min(open.len, options.max_depth)) break;
                    open[depth] = @intCast(sizes.items.len);
                    depth += 1;
                    try sizes.append(arena, 0);
                    pos += 1;
                },
                else => break,
            }
        }
        if (depth == 0) break;
    }
    return sizes.items;
}

const Parser = struct {
    arena: Allocator,
    sizes: []const u32,
    next_size: usize = 0,
    input: []const u8,
    pos: usize = 0,
    values_left: usize,

    fn size(p: *Parser) usize {
        defer p.next_size += 1;
        return if (p.next_size < p.sizes.len) p.sizes[p.next_size] else 0;
    }

    fn peek(p: *Parser) Error!u8 {
        if (p.pos >= p.input.len) return error.Truncated;
        return p.input[p.pos];
    }

    fn value(p: *Parser, depth_left: usize) Error!Value {
        if (p.values_left == 0) return error.TooManyValues;
        p.values_left -= 1;
        const start = p.pos;
        switch (try p.peek()) {
            '0'...'9' => return .{ .string = try p.string() },
            'i' => {
                p.pos += 1;
                return .{ .int = try p.integer() };
            },
            'l' => {
                if (depth_left == 0) return error.TooDeep;
                p.pos += 1;
                var items: std.ArrayList(Value) = try .initCapacity(p.arena, p.size());
                while (try p.peek() != 'e') try items.append(p.arena, try p.value(depth_left - 1));
                p.pos += 1;
                return .{ .list = items.items };
            },
            'd' => {
                if (depth_left == 0) return error.TooDeep;
                p.pos += 1;
                var entries: std.ArrayList(Entry) = try .initCapacity(p.arena, p.size() / 2);
                while (try p.peek() != 'e') {
                    const key = try p.string();
                    if (entries.items.len != 0) {
                        const last = entries.items[entries.items.len - 1].key;
                        if (std.mem.order(u8, last, key) != .lt) return error.KeyOrder;
                    }
                    try entries.append(p.arena, .{ .key = key, .value = try p.value(depth_left - 1) });
                }
                p.pos += 1;
                return .{ .dict = .{ .entries = entries.items, .raw = p.input[start..p.pos] } };
            },
            else => return error.InvalidBencoding,
        }
    }

    /// Digits up to `end`, which is consumed.
    fn digits(p: *Parser, end: u8) Error!u64 {
        const start = p.pos;
        var n: u64 = 0;
        while (true) : (p.pos += 1) {
            const c = try p.peek();
            if (c == end) break;
            if (c < '0' or c > '9') return error.InvalidBencoding;
            if (p.pos != start and p.input[start] == '0') return error.InvalidBencoding;
            n = std.math.mul(u64, n, 10) catch return error.IntegerTooLarge;
            n = std.math.add(u64, n, c - '0') catch return error.IntegerTooLarge;
        }
        if (p.pos == start) return error.InvalidBencoding;
        p.pos += 1;
        return n;
    }

    fn string(p: *Parser) Error![]const u8 {
        const len = try p.digits(':');
        if (len > p.input.len - p.pos) return error.Truncated;
        defer p.pos += @intCast(len);
        return p.input[p.pos..][0..@intCast(len)];
    }

    fn integer(p: *Parser) Error!i64 {
        const negative = try p.peek() == '-';
        if (negative) p.pos += 1;
        const n = try p.digits('e');
        if (!negative) return std.math.cast(i64, n) orelse error.IntegerTooLarge;
        if (n == 0) return error.InvalidBencoding;
        if (n > 1 << 63) return error.IntegerTooLarge;
        return @intCast(-@as(i128, n));
    }
};

/// Writes bencoding. The caller gives keys in ascending order; nothing here sorts them.
pub const Encoder = struct {
    w: *std.Io.Writer,

    const E = std.Io.Writer.Error;

    pub fn int(e: Encoder, n: i64) E!void {
        try e.w.print("i{d}e", .{n});
    }
    pub fn string(e: Encoder, s: []const u8) E!void {
        try e.stringHeader(s.len);
        try e.w.writeAll(s);
    }
    /// For a string whose bytes the caller writes next.
    pub fn stringHeader(e: Encoder, len: usize) E!void {
        try e.w.print("{d}:", .{len});
    }
    pub fn beginDict(e: Encoder) E!void {
        try e.w.writeByte('d');
    }
    pub fn beginList(e: Encoder) E!void {
        try e.w.writeByte('l');
    }
    pub fn end(e: Encoder) E!void {
        try e.w.writeByte('e');
    }
    pub fn keyInt(e: Encoder, key: []const u8, n: i64) E!void {
        try e.string(key);
        try e.int(n);
    }
    pub fn keyString(e: Encoder, key: []const u8, s: []const u8) E!void {
        try e.string(key);
        try e.string(s);
    }
    pub fn value(e: Encoder, v: Value) E!void {
        switch (v) {
            .int => |n| try e.int(n),
            .string => |s| try e.string(s),
            .list => |items| {
                try e.beginList();
                for (items) |item| try e.value(item);
                try e.end();
            },
            .dict => |d| {
                try e.beginDict();
                for (d.entries) |entry| {
                    try e.string(entry.key);
                    try e.value(entry.value);
                }
                try e.end();
            },
        }
    }
};
