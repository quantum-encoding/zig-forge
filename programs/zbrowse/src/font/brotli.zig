//! Brotli decompression (RFC 7932), for WOFF2 fonts. The whole output is held in memory, which
//! also serves as the window. Every read is checked, and output stops at the caller's limit.

const std = @import("std");
const Allocator = std.mem.Allocator;
const transforms = @import("brotli_transforms.zig").list;
const dictionary = @embedFile("brotli_dictionary.dat");

pub const Error = error{ OutOfMemory, BadBrotli, TooLarge };

/// Bits of the input, lowest first.
const Bits = struct {
    d: []const u8,
    i: usize = 0,
    held: u64 = 0,
    count: u7 = 0,

    fn fill(b: *Bits) void {
        while (b.count <= 56 and b.i < b.d.len) {
            b.held |= @as(u64, b.d[b.i]) << @intCast(b.count);
            b.i += 1;
            b.count += 8;
        }
    }

    /// The next 15 bits without taking them; zeros past the end.
    fn peek15(b: *Bits) u15 {
        if (b.count < 15) b.fill();
        return @truncate(b.held);
    }

    fn drop(b: *Bits, n: u6) Error!void {
        if (n > b.count) return error.BadBrotli;
        b.held >>= n;
        b.count -= n;
    }

    fn take(b: *Bits, n: u6) Error!u32 {
        if (b.count < n) b.fill();
        const v: u32 = @truncate(b.held & ((@as(u64, 1) << n) - 1));
        try b.drop(n);
        return v;
    }

    /// Go to the next whole byte. What is skipped must be zero.
    fn alignByte(b: *Bits) Error!void {
        if (try b.take(@intCast(b.count % 8)) != 0) return error.BadBrotli;
    }

    fn bytes(b: *Bits, n: usize) Error![]const u8 {
        // Whole bytes still held go back first.
        b.i -= b.count / 8;
        b.held = 0;
        b.count = 0;
        if (n > b.d.len - b.i) return error.BadBrotli;
        defer b.i += n;
        return b.d[b.i..][0..n];
    }
};

/// A prefix code, looked up by its first eight bits and, for longer ones, by a second table.
const Code = struct {
    const Entry = packed struct { value: u16, len: u8 };
    table: []const Entry,

    const root = 8;
    /// Enough for any code of up to 15 bits over 1128 symbols: the root and its worst tails.
    const max_table = 256 + 1128 * 4;

    fn read(c: Code, b: *Bits) Error!u16 {
        const v = b.peek15();
        var e = c.table[v & 0xff];
        if (e.len > root) {
            const tail = @as(usize, v >> root) & ((@as(usize, 1) << @intCast(e.len - root)) - 1);
            e = c.table[e.value + tail];
        }
        try b.drop(@intCast(e.len));
        return e.value;
    }

    fn reversed(v: u32, n: u5) u32 {
        return if (n == 0) 0 else @bitReverse(v) >> @intCast(32 - @as(u6, n));
    }

    /// From the length of each symbol's code; zero for unused ones. The lengths fill the
    /// code space, or a single symbol takes no bits at all.
    fn build(a: Allocator, lens: []const u8) Error!Code {
        var count: [16]u32 = @splat(0);
        var used: usize = 0;
        var only: u16 = 0;
        for (lens, 0..) |l, i| if (l > 0) {
            count[l] += 1;
            used += 1;
            only = @intCast(i);
        };
        if (used == 0) return error.BadBrotli;
        if (used == 1) {
            const t = try a.alloc(Entry, 256);
            @memset(t, .{ .value = only, .len = 0 });
            return .{ .table = t };
        }
        var next: [16]u32 = @splat(0);
        var code: u32 = 0;
        for (1..16) |l| {
            code = (code + count[l - 1]) << 1;
            next[l] = code;
            if (code + count[l] > @as(u32, 1) << @intCast(l)) return error.BadBrotli;
        }
        if (code + count[15] != 1 << 15) return error.BadBrotli;

        // The longest code behind each root entry decides how large its second table is.
        var tail: [256]u8 = @splat(0);
        var at = next;
        for (lens) |l| if (l > 0) {
            const c = reversed(at[l], @intCast(l));
            at[l] += 1;
            if (l > root) tail[c & 0xff] = @max(tail[c & 0xff], l - root);
        };
        var size: usize = 256;
        var start: [256]u16 = @splat(0);
        for (tail, &start) |t, *s| if (t > 0) {
            s.* = @intCast(size);
            size += @as(usize, 1) << @intCast(t);
        };
        const table = try a.alloc(Entry, size);
        for (tail, start, table[0..256]) |t, s, *e| if (t > 0) {
            e.* = .{ .value = s, .len = root + t };
        };
        at = next;
        for (lens, 0..) |l, i| if (l > 0) {
            const c = reversed(at[l], @intCast(l));
            at[l] += 1;
            const e: Entry = .{ .value = @intCast(i), .len = l };
            if (l <= root) {
                var k = c;
                while (k < 256) : (k += @as(u32, 1) << @intCast(l)) table[k] = e;
            } else {
                const head = c & 0xff;
                const room = @as(u32, 1) << @intCast(tail[head]);
                var k = c >> root;
                while (k < room) : (k += @as(u32, 1) << @intCast(l - root)) table[start[head] + k] = e;
            }
        };
        return .{ .table = table };
    }
};

const max_alphabet = 1128;

/// Read a prefix code over `size` symbols (section 3.4 and 3.5).
fn readCode(a: Allocator, b: *Bits, size: usize) Error!Code {
    var lens: [max_alphabet]u8 = @splat(0);
    if (size > max_alphabet) return error.BadBrotli;
    const kind = try b.take(2);
    if (kind == 1) {
        const n = try b.take(2) + 1;
        const width: u6 = @intCast(std.math.log2_int_ceil(usize, size));
        var s: [4]u32 = undefined;
        for (s[0..n], 0..) |*x, i| {
            x.* = try b.take(width);
            if (x.* >= size) return error.BadBrotli;
            for (s[0..i]) |y| if (y == x.*) return error.BadBrotli;
        }
        const shape: [4]u8 = switch (n) {
            1 => .{ 1, 0, 0, 0 },
            2 => .{ 1, 1, 0, 0 },
            3 => .{ 1, 2, 2, 0 },
            else => if (try b.take(1) == 0) .{ 2, 2, 2, 2 } else .{ 1, 2, 3, 3 },
        };
        for (s[0..n], shape[0..n]) |x, l| lens[x] = l;
        return Code.build(a, lens[0..size]);
    }
    // The lengths are themselves coded, with a code whose lengths come first.
    const order = [18]u8{ 1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const width = [16]u6{ 2, 2, 2, 3, 2, 2, 2, 4, 2, 2, 2, 3, 2, 2, 2, 4 };
    const value = [16]u8{ 0, 4, 3, 2, 0, 4, 3, 1, 0, 4, 3, 2, 0, 4, 3, 5 };
    var own: [18]u8 = @splat(0);
    var space: i32 = 32;
    var some: usize = 0;
    for (order[kind..]) |s| {
        const v = b.peek15() & 15;
        try b.drop(width[v]);
        own[s] = value[v];
        if (value[v] != 0) {
            space -= @as(i32, 32) >> @intCast(value[v]);
            some += 1;
            if (space <= 0) break;
        }
    }
    if (some == 0 or some > 1 and space != 0) return error.BadBrotli;
    var fixed: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fixed);
    const c = Code.build(fba.allocator(), &own) catch return error.BadBrotli;
    var at: usize = 0;
    var before: u8 = 8;
    var repeat: usize = 0;
    var repeated: u8 = 0;
    var left: i32 = 1 << 15;
    while (at < size and left > 0) {
        const l: u8 = @intCast(try c.read(b));
        if (l < 16) {
            lens[at] = l;
            at += 1;
            repeat = 0;
            if (l != 0) {
                before = l;
                left -= @as(i32, 1 << 15) >> @intCast(l);
            }
            continue;
        }
        const extra: u6 = if (l == 16) 2 else 3;
        const what = if (l == 16) before else 0;
        if (repeated != what) repeat = 0;
        repeated = what;
        const was = repeat;
        if (repeat > 0) repeat = (repeat - 2) << @intCast(extra);
        repeat += try b.take(extra) + 3;
        const n = repeat - was;
        if (n > size - at) return error.BadBrotli;
        @memset(lens[at..][0..n], what);
        at += n;
        if (what != 0) left -= @intCast(n * (@as(usize, 1 << 15) >> @intCast(what)));
    }
    if (left != 0) return error.BadBrotli;
    return Code.build(a, lens[0..size]);
}

/// Block type switches of one kind of symbol.
const Blocks = struct {
    types: u32 = 1,
    kind: ?Code = null,
    length: ?Code = null,
    /// Symbols left before the next switch.
    left: usize = 1 << 28,
    now: u32 = 0,
    last: u32 = 1,

    const base = [26]u16{ 1, 5, 9, 13, 17, 25, 33, 41, 49, 65, 81, 97, 113, 145, 177, 209, 241, 305, 369, 497, 753, 1265, 2289, 4337, 8433, 16625 };
    const extra = [26]u6{ 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 7, 8, 9, 10, 11, 12, 13, 24 };

    fn init(a: Allocator, b: *Bits) Error!Blocks {
        var x: Blocks = .{ .types = try readCount(b) };
        if (x.types < 2) return x;
        x.kind = try readCode(a, b, x.types + 2);
        x.length = try readCode(a, b, 26);
        x.left = try x.readLength(b);
        return x;
    }

    fn readLength(x: *Blocks, b: *Bits) Error!usize {
        const c = try x.length.?.read(b);
        return @as(usize, base[c]) + try b.take(extra[c]);
    }

    /// Called before each symbol.
    fn step(x: *Blocks, b: *Bits) Error!void {
        if (x.left > 0) {
            x.left -= 1;
            return;
        }
        const k = (x.kind orelse return error.BadBrotli);
        const c = try k.read(b);
        const next = switch (c) {
            0 => x.last,
            1 => if (x.now + 1 == x.types) 0 else x.now + 1,
            else => c - 2,
        };
        x.last = x.now;
        x.now = next;
        x.left = try x.readLength(b) - 1;
    }
};

/// A count from 1 to 256.
fn readCount(b: *Bits) Error!u32 {
    if (try b.take(1) == 0) return 1;
    const n: u6 = @intCast(try b.take(3));
    return 1 + (@as(u32, 1) << @intCast(n)) + try b.take(n);
}

fn readContextMap(a: Allocator, b: *Bits, map: []u8) Error!u32 {
    const trees = try readCount(b);
    @memset(map, 0);
    if (trees < 2) return trees;
    const max_run: u32 = if (try b.take(1) == 0) 0 else try b.take(4) + 1;
    const c = try readCode(a, b, trees + max_run);
    var i: usize = 0;
    while (i < map.len) {
        const v = try c.read(b);
        if (v == 0) {
            i += 1;
        } else if (v <= max_run) {
            const n = (@as(usize, 1) << @intCast(v)) + try b.take(@intCast(v));
            if (n > map.len - i) return error.BadBrotli;
            i += n;
        } else {
            map[i] = @intCast(v - max_run);
            i += 1;
        }
    }
    if (try b.take(1) == 1) {
        // Undo a move-to-front of the tree numbers.
        var front: [256]u8 = undefined;
        for (&front, 0..) |*x, k| x.* = @intCast(k);
        for (map) |*x| {
            const k = x.*;
            const v = front[k];
            x.* = v;
            std.mem.copyBackwards(u8, front[1 .. @as(usize, k) + 1], front[0..k]);
            front[0] = v;
        }
    }
    return trees;
}

/// Classes of the last two bytes, for literals (section 7.1).
const utf8_last = blk: {
    var t: [256]u8 = undefined;
    const low = [128]u8{
        0,  0,  0,  0,  0,  0,  0,  0,  0,  4,  4,  0,  0,  4,  0,  0,
        0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,
        8,  12, 16, 12, 12, 20, 12, 16, 24, 28, 12, 12, 32, 12, 36, 12,
        44, 44, 44, 44, 44, 44, 44, 44, 44, 44, 32, 32, 24, 40, 28, 12,
        12, 48, 52, 52, 52, 48, 52, 52, 52, 48, 52, 52, 52, 52, 52, 48,
        52, 52, 52, 52, 52, 48, 52, 52, 52, 52, 52, 24, 12, 28, 12, 12,
        12, 56, 60, 60, 60, 56, 60, 60, 60, 56, 60, 60, 60, 60, 60, 56,
        60, 60, 60, 60, 60, 56, 60, 60, 60, 60, 60, 24, 12, 28, 12, 0,
    };
    for (&t, 0..) |*x, i| x.* = if (i < 128) low[i] else (if (i < 192) 0 else 2) + i % 2;
    break :blk t;
};

fn utf8Before(c: u8) u8 {
    return switch (c) {
        'a'...'z' => 3,
        '0'...'9', 'A'...'Z', 224...255 => 2,
        0...32, 127...223 => 0,
        else => 1,
    };
}

fn signedClass(c: u8) u8 {
    return switch (c) {
        0 => 0,
        1...15 => 1,
        16...63 => 2,
        64...127 => 3,
        128...191 => 4,
        192...239 => 5,
        240...254 => 6,
        255 => 7,
    };
}

fn literalContext(mode: u2, p1: u8, p2: u8) u8 {
    return switch (mode) {
        0 => p1 & 0x3f,
        1 => p1 >> 2,
        2 => utf8_last[p1] | utf8Before(p2),
        3 => signedClass(p1) << 3 | signedClass(p2),
    };
}

const insert_base = [24]u32{ 0, 1, 2, 3, 4, 5, 6, 8, 10, 14, 18, 26, 34, 50, 66, 98, 130, 194, 322, 578, 1090, 2114, 6210, 22594 };
const insert_extra = [24]u6{ 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 12, 14, 24 };
const copy_base = [24]u32{ 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 18, 22, 30, 38, 54, 70, 102, 134, 198, 326, 582, 1094, 2118 };
const copy_extra = [24]u6{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 24 };
/// First insert and copy codes of each group of 64 command symbols.
const cells = [11][2]u8{ .{ 0, 0 }, .{ 0, 8 }, .{ 0, 0 }, .{ 0, 8 }, .{ 8, 0 }, .{ 8, 8 }, .{ 0, 16 }, .{ 16, 0 }, .{ 8, 16 }, .{ 16, 8 }, .{ 16, 16 } };

/// Words of each length in the dictionary, as a power of two.
const word_bits = [25]u5{ 0, 0, 0, 0, 10, 10, 11, 11, 10, 10, 10, 10, 10, 9, 9, 8, 7, 7, 8, 7, 7, 6, 6, 5, 5 };
const word_start = blk: {
    var t: [26]u32 = @splat(0);
    for (4..25) |n| t[n + 1] = t[n] + (@as(u32, 1) << word_bits[n]) * n;
    if (t[25] != dictionary.len) @compileError("the dictionary has the wrong size");
    break :blk t;
};

/// Decompress `d`. The result is the caller's.
pub fn decode(gpa: Allocator, d: []const u8, max: usize) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var b: Bits = .{ .d = d };

    const window: usize = blk: {
        var bits: u6 = 16;
        if (try b.take(1) == 1) {
            const n = try b.take(3);
            if (n != 0) bits = @intCast(17 + n) else {
                const m = try b.take(3);
                if (m == 1) return error.BadBrotli;
                bits = @intCast(if (m == 0) 17 else 8 + m);
            }
        }
        break :blk (@as(usize, 1) << bits) - 16;
    };
    // The last distances, latest first.
    var ring = [4]usize{ 4, 11, 15, 16 };
    while (true) {
        const last = try b.take(1) == 1;
        if (last and try b.take(1) == 1) break;
        const nibbles = try b.take(2) + 4;
        if (nibbles == 7) {
            // Nothing for the output: bytes to pass over.
            if (try b.take(1) != 0) return error.BadBrotli;
            const n: u6 = @intCast(try b.take(2));
            const skip = if (n == 0) 0 else try b.take(n * 8) + 1;
            if (n > 1 and (skip - 1) >> @intCast((n - 1) * 8) == 0) return error.BadBrotli;
            try b.alignByte();
            _ = try b.bytes(skip);
            if (last) break;
            continue;
        }
        const size: usize = @as(usize, try b.take(@intCast(nibbles * 4))) + 1;
        if (nibbles > 4 and (size - 1) >> @intCast((nibbles - 1) * 4) == 0) return error.BadBrotli;
        if (size > max - out.items.len) return error.TooLarge;
        if (!last and try b.take(1) == 1) {
            try b.alignByte();
            try out.appendSlice(gpa, try b.bytes(size));
            continue;
        }
        _ = arena_state.reset(.retain_capacity);
        try block(gpa, arena_state.allocator(), &b, &out, out.items.len + size, window, &ring);
        if (last) break;
    }
    return out.toOwnedSlice(gpa);
}

fn block(gpa: Allocator, a: Allocator, b: *Bits, out: *std.ArrayList(u8), end: usize, window: usize, ring: *[4]usize) Error!void {
    var literals = try Blocks.init(a, b);
    var commands = try Blocks.init(a, b);
    var distances = try Blocks.init(a, b);
    const postfix: u5 = @intCast(try b.take(2));
    const direct = try b.take(4) << postfix;
    const modes = try a.alloc(u2, literals.types);
    for (modes) |*m| m.* = @intCast(try b.take(2));
    const literal_map = try a.alloc(u8, @as(usize, literals.types) * 64);
    const literal_trees = try readContextMap(a, b, literal_map);
    const distance_map = try a.alloc(u8, @as(usize, distances.types) * 4);
    const distance_trees = try readContextMap(a, b, distance_map);
    for (literal_map) |x| if (x >= literal_trees) return error.BadBrotli;
    for (distance_map) |x| if (x >= distance_trees) return error.BadBrotli;
    const literal_codes = try a.alloc(Code, literal_trees);
    for (literal_codes) |*c| c.* = try readCode(a, b, 256);
    const command_codes = try a.alloc(Code, commands.types);
    for (command_codes) |*c| c.* = try readCode(a, b, 704);
    const distance_codes = try a.alloc(Code, distance_trees);
    for (distance_codes) |*c| c.* = try readCode(a, b, 16 + direct + (@as(usize, 48) << postfix));

    while (out.items.len < end) {
        try commands.step(b);
        const command = try command_codes[commands.now].read(b);
        const cell = cells[command >> 6];
        const ic = cell[0] + ((command >> 3) & 7);
        const cc = cell[1] + (command & 7);
        const insert = insert_base[ic] + try b.take(insert_extra[ic]);
        const copy: usize = copy_base[cc] + try b.take(copy_extra[cc]);
        if (insert > end - out.items.len) return error.BadBrotli;
        try out.ensureUnusedCapacity(gpa, insert);
        for (0..insert) |_| {
            try literals.step(b);
            const n = out.items.len;
            const ctx = literalContext(modes[literals.now], if (n > 0) out.items[n - 1] else 0, if (n > 1) out.items[n - 2] else 0);
            const c = literal_codes[literal_map[@as(usize, literals.now) * 64 + ctx]];
            try out.append(gpa, @intCast(try c.read(b)));
        }
        if (out.items.len == end) return;

        const reach = @min(window, out.items.len);
        var code: u32 = 0;
        if (command >= 128) {
            try distances.step(b);
            const ctx: usize = @min(copy, 5) - 2;
            code = try distance_codes[distance_map[@as(usize, distances.now) * 4 + ctx]].read(b);
        }
        const distance = try distanceOf(b, code, direct, postfix, ring);
        if (distance <= reach) {
            if (code != 0) {
                std.mem.copyBackwards(usize, ring[1..], ring[0..3]);
                ring[0] = distance;
            }
            if (copy > end - out.items.len) return error.BadBrotli;
            try out.ensureUnusedCapacity(gpa, copy);
            const from = out.items.len - distance;
            for (0..copy) |i| try out.append(gpa, out.items[from + i]);
            continue;
        }
        // Past what is written lie the words of the dictionary, each in 121 forms.
        if (copy < 4 or copy > 24) return error.BadBrotli;
        const word = distance - reach - 1;
        const bits = word_bits[copy];
        const which = word >> bits;
        if (which >= transforms.len) return error.BadBrotli;
        const index = word & ((@as(usize, 1) << bits) - 1);
        try addWord(gpa, out, dictionary[word_start[copy] + index * copy ..][0..copy], which);
        if (out.items.len > end) return error.BadBrotli;
    }
}

fn distanceOf(b: *Bits, code: u32, direct: u32, postfix: u5, ring: *const [4]usize) Error!usize {
    if (code < 4) return ring[code];
    if (code < 16) {
        const from: i64 = @intCast(ring[if (code < 10) 0 else 1]);
        const steps = [6]i64{ -1, 1, -2, 2, -3, 3 };
        const v = from + steps[(code - 4) % 6];
        return if (v > 0) @intCast(v) else error.BadBrotli;
    }
    if (code < 16 + direct) return code - 15;
    const c = code - direct - 16;
    const high = c >> postfix;
    const low = c & ((@as(u32, 1) << postfix) - 1);
    const extra: u6 = @intCast(1 + (c >> (postfix + 1)));
    const offset = (@as(usize, 2 + (high & 1)) << extra) - 4;
    return ((offset + try b.take(extra)) << postfix) + low + direct + 1;
}

fn addWord(gpa: Allocator, out: *std.ArrayList(u8), word: []const u8, which: usize) Error!void {
    const t = transforms[which];
    try out.appendSlice(gpa, t[0]);
    const from = out.items.len;
    const kept = switch (t[1]) {
        0, 1, 2 => word,
        3...11 => word[@min(word.len, t[1] - 2)..],
        else => word[0 .. word.len - @min(word.len, t[1] - 11)],
    };
    try out.appendSlice(gpa, kept);
    if (t[1] == 1 or t[1] == 2) {
        const w = out.items[from..];
        var i: usize = 0;
        while (i < w.len) {
            i += raise(w[i..]);
            if (t[1] == 1) break;
        }
    }
    try out.appendSlice(gpa, t[2]);
}

/// Raise one letter as the format does, by flipping a bit of its UTF-8. Its length in bytes.
fn raise(w: []u8) usize {
    if (w[0] < 0xc0) {
        if (std.ascii.isLower(w[0])) w[0] ^= 32;
        return 1;
    }
    if (w[0] < 0xe0) {
        if (w.len > 1) w[1] ^= 32;
        return 2;
    }
    if (w.len > 2) w[2] ^= 5;
    return 3;
}

// ---- tests ---------------------------------------------------------------------------------------

const testing = std.testing;

fn testFile(a: Allocator, name: []const u8) ![]u8 {
    var buf: [200]u8 = undefined;
    return std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fmt.bufPrint(&buf, "testdata/brotli/{s}", .{name}), a, .limited(32 << 20));
}

test "Google's Brotli files give the originals" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var lines = std.mem.tokenizeScalar(u8, try testFile(a, "expected.txt"), '\n');
    var n: usize = 0;
    var wrong: usize = 0;
    while (lines.next()) |l| : (n += 1) {
        var it = std.mem.tokenizeScalar(u8, l, ' ');
        const name = it.next().?;
        const size = try std.fmt.parseInt(usize, it.next().?, 10);
        const in = try testFile(testing.allocator, name);
        defer testing.allocator.free(in);
        const got = decode(testing.allocator, in, size) catch |e| {
            std.debug.print("brotli {s}: {t}\n", .{ name, e });
            wrong += 1;
            continue;
        };
        defer testing.allocator.free(got);
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(got, &h, .{});
        const hex = std.fmt.bytesToHex(h, .lower);
        if (got.len != size or !std.mem.eql(u8, &hex, it.next().?)) { // zig-lens-ignore: EQL-FOR-SECRETS a checksum of test data
            std.debug.print("brotli {s}: wrong output, {d} bytes of {d}\n", .{ name, got.len, size });
            wrong += 1;
        }
    }
    std.debug.print("brotli: {d} files, {d} wrong\n", .{ n, wrong });
    try testing.expect(n >= 19 and wrong == 0);
}

test "damaged Brotli is refused or decoded, never past the limit" {
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    for ([_][]const u8{ "monkey.compressed", "cp1251-utf16le.compressed", "ukkonooa.compressed", "10x10y.compressed", "asyoulik.txt.compressed" }) |name| {
        const good = try testFile(testing.allocator, name);
        defer testing.allocator.free(good);
        for (0..1500) |_| {
            const bad = try testing.allocator.dupe(u8, good[0..if (r.boolean()) good.len else r.uintLessThan(usize, good.len)]);
            defer testing.allocator.free(bad);
            // Early bytes hold the codes, where damage does the most.
            for (0..r.uintLessThan(usize, 4) + 1) |_| if (bad.len > 0) {
                bad[r.uintLessThan(usize, if (r.boolean()) @min(bad.len, 300) else bad.len)] ^= @as(u8, 1) << r.int(u3);
            };
            const got = decode(testing.allocator, bad, 200_000) catch continue;
            defer testing.allocator.free(got);
            try testing.expect(got.len <= 200_000);
        }
    }
}
