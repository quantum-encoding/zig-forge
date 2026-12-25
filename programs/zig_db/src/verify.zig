//! A second reader of the file format, written from SPEC §3, §4 and §7 without the engine's
//! page code: every invariant of a whole database image, and its content as a hash.
//! Test support only.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const page_size = 4096;
const header = 32;

pub const Error = error{
    NoValidMeta,
    BadChecksum,
    BadIdentity,
    BadKind,
    /// Cells overlap, leave the page, or the fragment count is wrong.
    BadCells,
    /// Keys out of order, or outside the range the separators give their page.
    KeyOrder,
    /// Leaves at different depths, an empty branch, or an empty root.
    Shape,
    /// A child or overflow run newer than the page that names it.
    PointerFromTheFuture,
    OutOfBounds,
    /// A page reached twice, or both reachable and free.
    PageUsedTwice,
    /// A page neither reachable nor in the freelist.
    PageLost,
    WrongEntryCount,
    WrongFreeCount,
    OutOfMemory,
};

pub const Report = struct {
    txn: u64,
    pages: u64,
    free: u64,
    entries: u64,
    depth: usize,
    /// Over every key and value in order.
    hash: u64,
};

fn int(comptime T: type, b: []const u8, at: usize) T {
    return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}

/// Bit by bit, so that it shares nothing with crc32c.zig.
const crc_table = blk: {
    @setEvalBranchQuota(10000);
    var t: [256]u32 = undefined;
    for (&t, 0..) |*e, i| {
        var c: u32 = i;
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ 0x82F63B78 else c >> 1;
        e.* = c;
    }
    break :blk t;
};

pub fn crc(b: []const u8) u32 {
    var c: u32 = 0xffffffff;
    for (b) |x| c = crc_table[(c ^ x) & 0xff] ^ (c >> 8);
    return ~c;
}

/// Give page `no` of `image` a right checksum again.
pub fn reseal(image: []u8, no: usize) void {
    const p = image[no * page_size ..][0..page_size];
    std.mem.writeInt(u32, p[0..4], crc(p[4..]), .little);
}

pub fn metaSlot(image: []const u8) ?usize {
    var best: ?usize = null;
    for (0..2) |slot| {
        if (image.len < (slot + 1) * page_size) continue;
        const p = image[slot * page_size ..][0..page_size];
        if (int(u32, p, 0) != crc(p[4..]) or p[4] != 1 or int(u64, p, 8) != slot) continue;
        if (!std.mem.eql(u8, p[32..40], "ZIGDBv1\x00")) continue;
        if (best) |b| if (int(u64, image, b * page_size + 16) > int(u64, p, 16)) continue;
        best = slot;
    }
    return best;
}

const Walk = struct {
    a: Allocator,
    image: []const u8,
    count: u64,
    seen: []bool,
    entries: u64 = 0,
    leaf_depth: ?usize = null,
    last: std.ArrayList(u8) = .empty,
    hash: std.hash.Wyhash = .init(0),

    fn take(w: *Walk, no: u64) Error!void {
        if (no < 2 or no >= w.count) return error.OutOfBounds;
        if (w.seen[@intCast(no)]) return error.PageUsedTwice;
        w.seen[@intCast(no)] = true;
    }

    fn page(w: *Walk, no: u64, txn: u64) Error!*const [page_size]u8 {
        try w.take(no);
        if ((no + 1) * page_size > w.image.len) return error.OutOfBounds;
        const p = w.image[@intCast(no * page_size)..][0..page_size];
        if (int(u32, p, 0) != crc(p[4..])) return error.BadChecksum;
        if (int(u64, p, 8) != no or int(u64, p, 16) != txn) return error.BadIdentity;
        return p;
    }

    fn node(w: *Walk, no: u64, txn: u64, depth: usize, lo: ?[]const u8, hi: ?[]const u8) Error!void {
        const p = try w.page(no, txn);
        const branch = p[4] == 2;
        if (!branch and p[4] != 3) return error.BadKind;
        const n: usize = int(u16, p, 6);
        const upper: usize = int(u16, p, 24);
        // A leaf without siblings to merge into stays when its last key goes.
        if (n == 0 and (branch or depth == 0) or depth > 32) return error.Shape;
        if (header + 2 * n > upper or upper > page_size) return error.BadCells;
        var used: [page_size]bool = @splat(false);
        var bytes: usize = 0;
        for (0..n) |i| {
            const off: usize = int(u16, p, header + 2 * i);
            if (off < upper or off + 18 > page_size and branch or off + 7 > page_size) return error.BadCells;
            const klen: usize = int(u16, p, off);
            const big = !branch and p[off + 6] & 1 != 0;
            const len = if (branch) 18 + klen else 7 + klen + (if (big) 16 else @as(usize, int(u32, p, off + 2)));
            if (off + len > page_size or klen > 512) return error.BadCells;
            for (used[off..][0..len]) |*u| {
                if (u.*) return error.BadCells;
                u.* = true;
            }
            bytes += len;
        }
        if (bytes + int(u16, p, 26) != page_size - upper) return error.BadCells;

        if (!branch) {
            if (w.leaf_depth == null) w.leaf_depth = depth;
            if (w.leaf_depth != depth) return error.Shape;
        }
        for (0..n) |i| {
            const off: usize = int(u16, p, header + 2 * i);
            const klen: usize = int(u16, p, off);
            if (branch) {
                const key = p[off + 18 ..][0..klen];
                const from = if (i == 0) lo else key;
                const to = if (i + 1 < n) blk: {
                    const o: usize = int(u16, p, header + 2 * (i + 1));
                    break :blk p[o + 18 ..][0..int(u16, p, o)];
                } else hi;
                if (i > 0) if (lo) |l| if (!std.mem.lessThan(u8, l, key)) return error.KeyOrder;
                if (from != null and to != null and !std.mem.lessThan(u8, from.?, to.?)) return error.KeyOrder;
                const child = int(u64, p, off + 10);
                if (child > txn) return error.PointerFromTheFuture;
                try w.node(int(u64, p, off + 2), child, depth + 1, from, to);
                continue;
            }
            const key = p[off + 7 ..][0..klen];
            if (w.entries > 0 and !std.mem.lessThan(u8, w.last.items, key)) return error.KeyOrder;
            if (lo) |l| if (std.mem.lessThan(u8, key, l)) return error.KeyOrder;
            if (hi) |h| if (!std.mem.lessThan(u8, key, h)) return error.KeyOrder;
            w.last.clearRetainingCapacity();
            try w.last.appendSlice(w.a, key);
            w.entries += 1;
            const vlen: usize = int(u32, p, off + 2);
            addLen(&w.hash, klen);
            w.hash.update(key);
            addLen(&w.hash, vlen);
            if (p[off + 6] & 1 == 0) {
                w.hash.update(p[off + 7 + klen ..][0..vlen]);
                continue;
            }
            const at = int(u64, p, off + 7 + klen);
            const vtxn = int(u64, p, off + 15 + klen);
            if (vtxn > txn) return error.PointerFromTheFuture;
            var left = vlen;
            var j: u64 = 0;
            while (left > 0) : (j += 1) {
                const o = try w.page(at + j, vtxn);
                const here = @min(left, page_size - header);
                if (o[4] != 4 or int(u16, o, 6) != here) return error.BadKind;
                w.hash.update(o[header..][0..here]);
                left -= here;
            }
        }
    }

    fn addLen(h: *std.hash.Wyhash, n: usize) void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, n, .little);
        h.update(&b);
    }
};

/// Content hash of a list of entries in key order, as `check` computes it.
pub const ContentHash = struct {
    h: std.hash.Wyhash = .init(0),

    pub fn add(c: *ContentHash, key: []const u8, value: []const u8) void {
        Walk.addLen(&c.h, key.len);
        c.h.update(key);
        Walk.addLen(&c.h, value.len);
        c.h.update(value);
    }
    pub fn final(c: *ContentHash) u64 {
        return c.h.final();
    }
};

/// Check the newest commit of `file` in full. Bytes past its end read as zero, so the last
/// page may be cut short where it only had zeros.
pub fn check(a: Allocator, file: []const u8) Error!Report {
    const image = try a.alloc(u8, std.mem.alignForward(usize, file.len, page_size));
    defer a.free(image);
    @memcpy(image[0..file.len], file);
    @memset(image[file.len..], 0);
    const slot = metaSlot(image) orelse return error.NoValidMeta;
    const m = image[slot * page_size ..][0..page_size];
    const txn = int(u64, m, 16);
    const count = int(u64, m, 88);
    // Free pages at the end may never have been written, so the file can be shorter.
    if (count < 2 or count > 1 << 32) return error.OutOfBounds;
    const seen = try a.alloc(bool, @intCast(count));
    defer a.free(seen);
    @memset(seen, false);
    var w: Walk = .{ .a = a, .image = image, .count = count, .seen = seen };
    defer w.last.deinit(a);
    const root = int(u64, m, 48);
    if (int(u64, m, 56) > txn or int(u64, m, 72) > txn) return error.PointerFromTheFuture;
    if (root != 0) try w.node(root, int(u64, m, 56), 0, null, null);
    if (w.entries != int(u64, m, 96)) return error.WrongEntryCount;

    var free: u64 = 0;
    var no = int(u64, m, 64);
    while (no != 0) {
        const p = try w.page(no, int(u64, m, 72));
        if (p[4] != 5) return error.BadKind;
        const n: usize = int(u16, p, 6);
        if (n > (page_size - header) / 8) return error.BadCells;
        for (0..n) |i| try w.take(int(u64, p, header + 8 * i));
        free += n;
        no = int(u64, p, 24);
    }
    if (free != int(u64, m, 80)) return error.WrongFreeCount;
    for (seen[2..]) |s| if (!s) return error.PageLost;
    return .{ .txn = txn, .pages = count, .free = free, .entries = w.entries, .depth = w.leaf_depth orelse 0, .hash = w.hash.final() };
}

test "verify: the fixture of version 0.1.0 is whole, and one changed byte is not" {
    const a = std.testing.allocator;
    const image = try a.dupe(u8, @embedFile("testdata/v1.zdb"));
    defer a.free(image);
    const r = try check(a, image);
    try std.testing.expect(r.entries > 260 and r.depth >= 1);
    // RFC 3720 B.4: 32 bytes of zeros.
    try std.testing.expectEqual(@as(u32, 0x8A9136AA), crc(&(@as([32]u8, @splat(0)))));
    const slot = metaSlot(image).?;
    const root: usize = @intCast(int(u64, image, slot * page_size + 48));
    image[root * page_size + 4000] ^= 1;
    try std.testing.expectError(error.BadChecksum, check(a, image));
}
