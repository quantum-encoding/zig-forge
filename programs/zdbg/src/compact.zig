//! Compact unwind information of Mach-O, __TEXT,__unwind_info: 32 bits that describe the
//! frame of a whole function. Its format is in <mach-o/compact_unwind_encoding.h>.

const std = @import("std");
const bytes = @import("bytes.zig");
const machine = @import("machine.zig");
const cfi = @import("cfi.zig");
const Cursor = bytes.Cursor;

pub const Error = bytes.Error || error{Unsupported};

pub const Entry = struct {
    encoding: u32,
    /// The function's first address, from the start of the image.
    start: u32,
};

/// The entry for an address, given from the start of the image. Null when the table has none
/// or says that the function has no unwind information.
pub fn find(data: []const u8, offset: u32) bytes.Error!?Entry {
    var c: Cursor = .{ .b = data };
    if (try c.int(u32) != 1) return error.Malformed;
    const common = try table(data, try c.int(u32), try c.int(u32), 4);
    try c.skip(8);
    // Of the index: function offset, second level page, LSDA index. The last one ends it.
    const index = try table(data, try c.int(u32), try c.int(u32), 12);
    const i = last(index, 12, offset, 0xffffffff) orelse return null;
    if (i + 1 >= index.len / 12) return null;
    const base = word(index, i * 12);
    const page_at = word(index, i * 12 + 4);
    if (page_at == 0) return null;
    var p = try Cursor.from(data, page_at);
    const kind = try p.int(u32);
    const entries_at = @as(u64, page_at) + try p.int(u16);
    const count = try p.int(u16);
    switch (kind) {
        2 => { // regular: offsets and encodings in full
            const list = try table(data, entries_at, count, 8);
            const n = last(list, 8, offset, 0xffffffff) orelse return null;
            return entry(word(list, n * 8 + 4), word(list, n * 8));
        },
        3 => { // compressed: 24 bits of offset, 8 bits of encoding index
            const own = try table(data, @as(u64, page_at) + try p.int(u16), try p.int(u16), 4);
            const list = try table(data, entries_at, count, 4);
            if (offset < base) return null;
            const n = last(list, 4, offset - base, 0xffffff) orelse return null;
            const x = word(list, n * 4);
            const which: usize = x >> 24;
            const shared = common.len / 4;
            const encoding = if (which < shared) word(common, which * 4) else e: {
                if (which - shared >= own.len / 4) return error.Malformed;
                break :e word(own, (which - shared) * 4);
            };
            return entry(encoding, base +% (x & 0xffffff));
        },
        else => return error.Malformed,
    }
}

fn entry(encoding: u32, start: u32) ?Entry {
    return if (encoding & 0x0f000000 == 0 and encoding & 0x00ffffff == 0) null else .{ .encoding = encoding, .start = start };
}

fn table(data: []const u8, at: u64, count: u64, size: u64) bytes.Error![]const u8 {
    var c = try Cursor.from(data, at);
    return c.take(count * size);
}

fn word(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

/// The last entry whose offset is not above `offset`.
fn last(b: []const u8, size: usize, offset: u32, mask: u32) ?usize {
    var low: usize = 0;
    var high = b.len / size;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (word(b, mid * size) & mask <= offset) low = mid + 1 else high = mid;
    }
    return if (low == 0) null else low - 1;
}

/// What an encoding means.
pub const Meaning = union(enum) {
    row: cfi.Row,
    /// The FDE at this offset of __eh_frame has it.
    dwarf: u32,
};

/// Turns an encoding into rules. They hold after the prologue, so also at every call, but
/// not at an arbitrary instruction. `instructions` are the function's bytes, which one x86_64
/// encoding refers to.
pub fn decode(arch: machine.Arch, e: Entry, instructions: []const u8) Error!Meaning {
    return switch (arch) {
        .aarch64 => arm64(e.encoding),
        .x86_64 => x86(e.encoding, instructions),
        .other => error.Unsupported,
    };
}

fn arm64(x: u32) Error!Meaning {
    var r: cfi.Row = .{ .return_column = 30 };
    var at: i64 = undefined;
    switch (x >> 24 & 0xf) {
        2 => { // frameless: the return address is still in x30
            const size: i64 = 16 * @as(i64, x >> 12 & 0xfff);
            r.cfa = .{ .kind = .offset, .n = size };
            r.cfa_register = 31;
            at = -8;
        },
        3 => return .{ .dwarf = x & 0xffffff },
        4 => {
            r.cfa = .{ .kind = .offset, .n = 16 };
            r.cfa_register = 29;
            r.rules[29] = .{ .kind = .offset, .n = -16 };
            r.rules[30] = .{ .kind = .offset, .n = -8 };
            at = -24;
        },
        else => return error.Unsupported,
    }
    // Pairs lie one below the other: x19 and x20 to x27 and x28; the vector registers follow.
    for (0..5) |i| if (x >> @intCast(i) & 1 == 1) {
        r.rules[19 + 2 * i] = .{ .kind = .offset, .n = at };
        r.rules[20 + 2 * i] = .{ .kind = .offset, .n = at - 8 };
        at -= 16;
    };
    return .{ .row = r };
}

/// rbx, r12 to r15 and rbp, by their numbers in the encoding.
const x86_saved = [_]?u8{ null, 3, 12, 13, 14, 15, 6, null };

fn x86(x: u32, instructions: []const u8) Error!Meaning {
    var r: cfi.Row = .{ .return_column = 16 };
    r.rules[16] = .{ .kind = .offset, .n = -8 };
    switch (x >> 24 & 0xf) {
        1 => { // rbp frame
            r.cfa = .{ .kind = .offset, .n = 16 };
            r.cfa_register = 6;
            r.rules[6] = .{ .kind = .offset, .n = -16 };
            const offset: i64 = x >> 16 & 0xff;
            for (0..5) |i| {
                const n = x >> @intCast(3 * i) & 7;
                if (n == 0) continue;
                const reg = x86_saved[n] orelse return error.Malformed;
                r.rules[reg] = .{ .kind = .offset, .n = -16 - 8 * offset + 8 * @as(i64, @intCast(i)) };
            }
        },
        2, 3 => |mode| {
            var size: i64 = x >> 16 & 0xff;
            const count = x >> 10 & 7;
            if (count > 6) return error.Malformed;
            if (mode == 2) size *= 8 else {
                // The size is in the "sub rsp" of the prologue.
                var c = try Cursor.from(instructions, @intCast(size));
                size = @as(i64, try c.int(u32)) + 8 * @as(i64, x >> 13 & 7);
            }
            r.cfa = .{ .kind = .offset, .n = size };
            r.cfa_register = 7;
            var order: [6]u8 = undefined;
            try permutation(x & 0x3ff, order[0..count]);
            for (order[0..count], 0..) |n, i| {
                const reg = x86_saved[n] orelse return error.Malformed;
                r.rules[reg] = .{ .kind = .offset, .n = -8 - 8 * @as(i64, @intCast(count - i)) };
            }
        },
        4 => return .{ .dwarf = x & 0xffffff },
        else => return error.Unsupported,
    }
    return .{ .row = r };
}

/// Which registers were pushed in which order, as one number: each digit counts among the
/// registers that are still left, 1 to 6.
fn permutation(number: u32, out: []u8) Error!void {
    var digits: [6]u32 = undefined;
    var rest = number;
    var i: u32 = 0;
    while (i < out.len) : (i += 1) {
        var weight: u32 = 1;
        // The digit's base is the count of registers left after it.
        var k: u32 = 6 - @as(u32, @intCast(out.len));
        for (0..out.len - 1 - i) |_| {
            k += 1;
            weight *= k;
        }
        digits[i] = rest / weight;
        rest %= weight;
    }
    var used: u8 = 0;
    for (out, digits[0..out.len]) |*o, d| {
        var left = d;
        o.* = for (1..7) |n| {
            if (used >> @intCast(n) & 1 == 1) continue;
            if (left == 0) break @intCast(n);
            left -= 1;
        } else return error.Malformed;
        used |= @as(u8, 1) << @intCast(o.*);
    }
}

test "the order of pushed registers, for all of them" {
    // compact_unwind_encoding.h encodes the permutation 1..6 of n registers as a number whose
    // digits are counts of smaller registers left; written out from its comment for n = 6:
    // 120 * r0 + 24 * r1 + 6 * r2 + 2 * r3 + r4
    var out: [6]u8 = undefined;
    try permutation(0, &out);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6 }, &out);
    try permutation(120 * 5 + 24 * 4 + 6 * 3 + 2 * 2 + 1, &out);
    try std.testing.expectEqualSlices(u8, &.{ 6, 5, 4, 3, 2, 1 }, &out);
    // n = 2: 5 * r0 + r1
    try permutation(5 * 1 + 2, out[0..2]);
    try std.testing.expectEqualSlices(u8, &.{ 2, 4 }, out[0..2]);
    try permutation(4, out[0..1]);
    try std.testing.expectEqual(5, out[0]);
    try std.testing.expectError(error.Malformed, permutation(6, out[0..1]));
    try std.testing.expectError(error.Malformed, permutation(1023, &out));
}
