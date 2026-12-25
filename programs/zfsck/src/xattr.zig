//! Extended attribute hashes and the validity rules for an attribute area.

const std = @import("std");
const f = @import("format.zig");
const bytes = @import("bytes.zig");
const reader = @import("fs.zig");
const rd = bytes.rd;

/// The hash of one entry: its name, then its value in little-endian words padded with zero.
/// `signed` reproduces kernels that hashed names as signed characters.
pub fn entryHash(name: []const u8, value: []const u8, signed: bool) u32 {
    var h: u32 = 0;
    for (name) |c| {
        const x: u32 = if (signed) @bitCast(@as(i32, @as(i8, @bitCast(c)))) else c;
        h = std.math.rotl(u32, h, 5) ^ x;
    }
    var i: usize = 0;
    while (i < value.len) : (i += 4) {
        var word: [4]u8 = @splat(0);
        const n = @min(4, value.len - i);
        @memcpy(word[0..n], value[i..][0..n]);
        h = std.math.rotl(u32, h, 16) ^ std.mem.readInt(u32, &word, .little);
    }
    return h;
}

/// The hash of a whole attribute block, which the kernel uses to find identical blocks to
/// share. Zero means "do not share".
pub fn blockHash(block: []const u8) u32 {
    var it: reader.AttrIterator = .{ .area = block, .pos = 32 };
    var h: u32 = 0;
    while (it.next() catch return 0) |a| {
        if (a.hash == 0) return 0;
        h = std.math.rotl(u32, h, 16) ^ a.hash;
    }
    return h;
}

/// Claim [start, end) of an area; false if any of it is taken or outside.
fn take(map: *std.DynamicBitSetUnmanaged, start: usize, end: usize) bool {
    if (end > map.bit_length) return false;
    for (start..end) |i| if (map.isSet(i)) return false;
    map.setRangeValue(.{ .start = start, .end = end }, true);
    return true;
}

pub const AreaKind = enum { inode, block };

/// Whether every entry of an attribute area is well formed: names and values inside it, no
/// overlaps, hashes right. Entries whose value lives in another inode are reported through
/// `refs` for the caller to judge. Cost is linear in the area: each byte is claimed once.
pub fn validArea(
    gpa: std.mem.Allocator,
    it0: reader.AttrIterator,
    kind: AreaKind,
    refs: *std.ArrayList(reader.Attr),
) error{OutOfMemory}!bool {
    var it = it0;
    var map: std.DynamicBitSetUnmanaged = try .initEmpty(gpa, it.area.len);
    defer map.deinit(gpa);
    map.setRangeValue(.{ .start = 0, .end = it.pos }, true);
    while (true) {
        const at = it.pos;
        // The list ends with a zero word; one that runs to the very end has none.
        if (at + 4 > it.area.len) return false;
        const a = (it.next() catch return false) orelse break;
        if (!take(&map, at, it.pos)) return false;
        if (a.index == 0 and kind == .block) return false;
        if (a.value_ino != 0) {
            try refs.append(gpa, a);
            continue;
        }
        const v = it.value(a) catch return false;
        if (a.value_size != 0) {
            const padded = (@as(usize, a.value_size) + 3) & ~@as(usize, 3);
            if (!take(&map, a.value_off, @as(usize, a.value_off) + padded)) return false;
        }
        if (a.hash == 0 and kind == .inode) continue;
        if (a.hash != entryHash(a.name, v, false) and a.hash != entryHash(a.name, v, true)) return false;
    }
    return take(&map, it.pos, it.pos + 4);
}
