//! On-disk page layout (SPEC §3): the 32-byte header, checksums, slotted branch/leaf
//! cells, and the meta, freelist and overflow page bodies.

const std = @import("std");
const crc32c = @import("crc32c.zig");

pub const size = 4096;
pub const header_size = 32;
pub const body_size = size - header_size;
/// Largest cell, slot included, so any split leaves both halves within a page.
pub const max_cell = body_size / 4;
/// Largest internal key (user keys are one byte shorter: the namespace byte).
pub const max_key = 512;
pub const leaf_cell_overhead = 7;
pub const branch_cell_overhead = 18;
pub const big_ptr_size = 16;
pub const freelist_capacity = body_size / 8;
pub const overflow_capacity = body_size;

/// Page numbers at or past this are corrupt (their byte offset would not fit an i64).
pub const max_pgno: u64 = 1 << 50;
/// Transaction ids past this are corrupt: no real file gets there, and it leaves room for
/// the lock offsets derived from ids (SPEC §12.1).
pub const max_txn: u64 = 1 << 60;

// Freelist pages written in shared mode end in a tag word (SPEC §12.4).
pub const free_tag_ready: u64 = std.mem.readInt(u64, "ZDBFREE1", .little);
pub const free_tag_aged: u64 = std.mem.readInt(u64, "ZDBFREE2", .little);
pub const free_ready_capacity = 507;
pub const free_aged_capacity = 338;
const free_ages_offset = header_size + 8 * free_aged_capacity;

pub const Page = [size]u8;

pub const Kind = enum(u8) {
    meta = 1,
    branch = 2,
    leaf = 3,
    overflow = 4,
    freelist = 5,
    _,
};

/// A pointer to a page: where it is and which transaction wrote it.
pub const Ptr = struct {
    pgno: u64,
    txn: u64,

    pub const none: Ptr = .{ .pgno = 0, .txn = 0 };

    pub fn isNone(p: Ptr) bool {
        return p.pgno == 0;
    }
};

pub const flag_big: u8 = 1;

inline fn rd16(p: *const Page, off: usize) u16 {
    return std.mem.readInt(u16, p[off..][0..2], .little);
}
inline fn wr16(p: *Page, off: usize, v: u16) void {
    std.mem.writeInt(u16, p[off..][0..2], v, .little);
}
inline fn rd32(p: *const Page, off: usize) u32 {
    return std.mem.readInt(u32, p[off..][0..4], .little);
}
inline fn wr32(p: *Page, off: usize, v: u32) void {
    std.mem.writeInt(u32, p[off..][0..4], v, .little);
}
inline fn rd64(p: *const Page, off: usize) u64 {
    return std.mem.readInt(u64, p[off..][0..8], .little);
}
inline fn wr64(p: *Page, off: usize, v: u64) void {
    std.mem.writeInt(u64, p[off..][0..8], v, .little);
}

// ---- header -------------------------------------------------------------------------

pub fn kind(p: *const Page) Kind {
    return @enumFromInt(p[4]);
}
pub fn count(p: *const Page) u16 {
    return rd16(p, 6);
}
pub fn setCount(p: *Page, n: u16) void {
    wr16(p, 6, n);
}
pub fn pgno(p: *const Page) u64 {
    return rd64(p, 8);
}
pub fn txnOf(p: *const Page) u64 {
    return rd64(p, 16);
}
pub fn setIdentity(p: *Page, no: u64, txn: u64) void {
    wr64(p, 8, no);
    wr64(p, 16, txn);
}
fn upper(p: *const Page) u16 {
    return rd16(p, 24);
}
fn setUpper(p: *Page, v: u16) void {
    wr16(p, 24, v);
}
fn frag(p: *const Page) u16 {
    return rd16(p, 26);
}
fn setFrag(p: *Page, v: u16) void {
    wr16(p, 26, v);
}
/// Freelist pages: the next page in the chain (0 = end).
pub fn next(p: *const Page) u64 {
    return rd64(p, 24);
}
pub fn setNext(p: *Page, v: u64) void {
    wr64(p, 24, v);
}

/// Freelist entry `i`.
pub fn freeAt(p: *const Page, i: usize) u64 {
    return rd64(p, header_size + 8 * i);
}
pub fn setFreeAt(p: *Page, i: usize, no: u64) void {
    wr64(p, header_size + 8 * i, no);
}
pub const FreeTag = enum { none, ready, aged };
pub fn freeTag(p: *const Page) FreeTag {
    const tag = rd64(p, size - 8);
    if (tag == free_tag_ready and count(p) <= free_ready_capacity) return .ready;
    if (tag == free_tag_aged and count(p) <= free_aged_capacity) return .aged;
    return .none;
}
pub fn setFreeTag(p: *Page, tag: u64) void {
    wr64(p, size - 8, tag);
}
/// Commits between freeing entry `i` of an aged page and writing the page.
pub fn freeAge(p: *const Page, i: usize) u32 {
    return rd32(p, free_ages_offset + 4 * i);
}
pub fn setFreeAge(p: *Page, i: usize, age: u32) void {
    wr32(p, free_ages_offset + 4 * i, age);
}

pub fn initHeader(p: *Page, k: Kind, no: u64, txn: u64) void {
    @memset(p[0..header_size], 0);
    p[4] = @intFromEnum(k);
    setIdentity(p, no, txn);
}

/// Write the checksum. Call after the last change to the page.
pub fn seal(p: *Page) void {
    wr32(p, 0, crc32c.checksum(p[4..]));
}

pub fn checksumOk(p: *const Page) bool {
    return rd32(p, 0) == crc32c.checksum(p[4..]);
}

// ---- slotted nodes (branch and leaf) --------------------------------------------------

pub fn initNode(p: *Page, k: Kind, no: u64, txn: u64) void {
    initHeader(p, k, no, txn);
    setUpper(p, size);
}

inline fn slotOff(i: usize) usize {
    return header_size + 2 * i;
}

pub fn cellOffset(p: *const Page, i: usize) u16 {
    return rd16(p, slotOff(i));
}

/// Size of the cell at byte offset `off` (no slot).
pub fn cellSizeAt(p: *const Page, off: usize) usize {
    const klen = rd16(p, off);
    if (kind(p) == .branch) return branch_cell_overhead + klen;
    const flags = p[off + 6];
    const vlen = rd32(p, off + 2);
    // Saturating: `nodeSane` asks before `vlen` is known to be sound.
    return @as(usize, if (flags & flag_big != 0) big_ptr_size else vlen) +| (leaf_cell_overhead + @as(usize, klen));
}

pub fn cell(p: *const Page, i: usize) []const u8 {
    const off = cellOffset(p, i);
    return p[off..][0..cellSizeAt(p, off)];
}

pub fn keyAt(p: *const Page, i: usize) []const u8 {
    const off = cellOffset(p, i);
    const klen = rd16(p, off);
    const hdr: usize = if (kind(p) == .branch) branch_cell_overhead else leaf_cell_overhead;
    return p[off + hdr ..][0..klen];
}

pub fn freeContiguous(p: *const Page) usize {
    return upper(p) - slotOff(count(p));
}

pub fn freeTotal(p: *const Page) usize {
    return freeContiguous(p) + frag(p);
}

/// Bytes of the body in use: cells plus their slots.
pub fn used(p: *const Page) usize {
    return body_size - freeTotal(p);
}

/// Rewrite the cells contiguously at the end of the page, dropping dead space.
pub fn compact(p: *Page) void {
    var tmp: Page = undefined;
    const n = count(p);
    var top: usize = size;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const c = cell(p, i);
        top -= c.len;
        @memcpy(tmp[top..][0..c.len], c);
        wr16(p, slotOff(i), @intCast(top));
    }
    @memcpy(p[top..size], tmp[top..size]);
    setUpper(p, @intCast(top));
    setFrag(p, 0);
}

/// Insert `c` as cell `i`. False if it does not fit even after compaction.
pub fn insertCell(p: *Page, i: usize, c: []const u8) bool {
    const need = c.len + 2;
    if (freeContiguous(p) < need) {
        if (freeTotal(p) < need) return false;
        compact(p);
    }
    const n = count(p);
    const top = upper(p) - c.len;
    @memcpy(p[top..][0..c.len], c);
    setUpper(p, @intCast(top));
    // Shift slots i..n right by one.
    var j: usize = n;
    while (j > i) : (j -= 1) wr16(p, slotOff(j), rd16(p, slotOff(j - 1)));
    wr16(p, slotOff(i), @intCast(top));
    setCount(p, n + 1);
    return true;
}

pub fn removeCell(p: *Page, i: usize) void {
    const n = count(p);
    const off = cellOffset(p, i);
    const sz = cellSizeAt(p, off);
    var j: usize = i;
    while (j + 1 < n) : (j += 1) wr16(p, slotOff(j), rd16(p, slotOff(j + 1)));
    setCount(p, n - 1);
    if (n - 1 == 0) {
        setUpper(p, size);
        setFrag(p, 0);
    } else if (off == upper(p)) {
        setUpper(p, @intCast(off + sz));
    } else {
        setFrag(p, @intCast(frag(p) + sz));
    }
}

/// Check that every cell lies inside the page and apart from the others, that cells and dead
/// space add up, and that pointers lead to older or equal pages, so that nothing above can
/// leave the page and a pointer from storage never names a page being written. Run on every
/// node read from storage.
pub fn nodeSane(p: *const Page) bool {
    const k = kind(p);
    if (k != .branch and k != .leaf) return false;
    const n = count(p);
    const up = upper(p);
    if (up < slotOff(n) or up > size) return false;
    if (k == .branch and n == 0) return false;
    var taken: [size / 64]u64 = @splat(0);
    var total: usize = frag(p);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const off = cellOffset(p, i);
        const hdr: usize = if (k == .branch) branch_cell_overhead else leaf_cell_overhead;
        if (off < up or off + hdr > size) return false;
        const klen = rd16(p, off);
        if (klen > max_key) return false;
        const len = cellSizeAt(p, off);
        if (len > size - off or !claim(&taken, off, len)) return false;
        total += len;
        if (k == .branch) {
            if (!pointerSane(p, childAt(p, i))) return false;
        } else switch (leafValue(p, i)) {
            .inline_ => if (len > max_cell) return false,
            .big => |b| if (b.len > max_value or !pointerSane(p, b.ptr)) return false,
        }
    }
    return total == size - up;
}

fn pointerSane(p: *const Page, to: Ptr) bool {
    return to.pgno >= 2 and to.pgno < max_pgno and to.txn >= 1 and to.txn <= txnOf(p);
}

/// Mark `len` bytes from `off`; false if any was marked before.
fn claim(taken: *[size / 64]u64, off: usize, len: usize) bool {
    var at = off;
    const end = off + len;
    while (at < end) {
        const n = @min(end - at, 64 - at % 64);
        const mask = (@as(u64, std.math.maxInt(u64)) >> @intCast(64 - n)) << @intCast(at % 64);
        if (taken[at / 64] & mask != 0) return false;
        taken[at / 64] |= mask;
        at += n;
    }
    return true;
}

pub const max_value: u32 = 1 << 30;

// ---- leaf cells ---------------------------------------------------------------------

pub const LeafValue = union(enum) {
    inline_: []const u8,
    big: struct { ptr: Ptr, len: u32 },
};

pub fn leafCellSize(klen: usize, vlen: usize) usize {
    return leaf_cell_overhead + klen + vlen;
}

/// True when a value of `vlen` bytes under a `klen`-byte key must go to overflow pages.
pub fn needsOverflow(klen: usize, vlen: usize) bool {
    return leafCellSize(klen, vlen) + 2 > max_cell;
}

/// Encode a leaf cell into `buf`; returns the used prefix.
pub fn buildLeafCell(buf: []u8, key: []const u8, value: LeafValue) []u8 {
    std.mem.writeInt(u16, buf[0..2], @intCast(key.len), .little);
    switch (value) {
        .inline_ => |v| {
            std.mem.writeInt(u32, buf[2..6], @intCast(v.len), .little);
            buf[6] = 0;
            @memcpy(buf[7..][0..key.len], key);
            @memcpy(buf[7 + key.len ..][0..v.len], v);
            return buf[0 .. 7 + key.len + v.len];
        },
        .big => |b| {
            std.mem.writeInt(u32, buf[2..6], b.len, .little);
            buf[6] = flag_big;
            @memcpy(buf[7..][0..key.len], key);
            const o = 7 + key.len;
            std.mem.writeInt(u64, buf[o..][0..8], b.ptr.pgno, .little);
            std.mem.writeInt(u64, buf[o + 8 ..][0..8], b.ptr.txn, .little);
            return buf[0 .. o + 16];
        },
    }
}

pub fn leafValue(p: *const Page, i: usize) LeafValue {
    const off = cellOffset(p, i);
    const klen = rd16(p, off);
    const vlen = rd32(p, off + 2);
    const o = off + leaf_cell_overhead + klen;
    if (p[off + 6] & flag_big != 0) {
        return .{ .big = .{ .ptr = .{ .pgno = rd64(p, o), .txn = rd64(p, o + 8) }, .len = vlen } };
    }
    return .{ .inline_ = p[o..][0..vlen] };
}

/// Point leaf cell `i`, whose value is in overflow pages, at another run.
pub fn setBigPtr(p: *Page, i: usize, ptr: Ptr) void {
    const off = cellOffset(p, i);
    const o = off + leaf_cell_overhead + rd16(p, off);
    wr64(p, o, ptr.pgno);
    wr64(p, o + 8, ptr.txn);
}

// ---- branch cells -------------------------------------------------------------------

pub fn buildBranchCell(buf: []u8, key: []const u8, child: Ptr) []u8 {
    std.mem.writeInt(u16, buf[0..2], @intCast(key.len), .little);
    std.mem.writeInt(u64, buf[2..10], child.pgno, .little);
    std.mem.writeInt(u64, buf[10..18], child.txn, .little);
    @memcpy(buf[18..][0..key.len], key);
    return buf[0 .. 18 + key.len];
}

pub fn childAt(p: *const Page, i: usize) Ptr {
    const off = cellOffset(p, i);
    return .{ .pgno = rd64(p, off + 2), .txn = rd64(p, off + 10) };
}

pub fn setChildAt(p: *Page, i: usize, child: Ptr) void {
    const off = cellOffset(p, i);
    wr64(p, off + 2, child.pgno);
    wr64(p, off + 10, child.txn);
}

// ---- search -------------------------------------------------------------------------

pub const Search = struct { found: bool, index: usize };

/// Leaf: position of `key`, or where it would be inserted.
pub fn searchLeaf(p: *const Page, key: []const u8) Search {
    var lo: usize = 0;
    var hi: usize = count(p);
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (std.mem.order(u8, keyAt(p, mid), key)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return .{ .found = true, .index = mid },
        }
    }
    return .{ .found = false, .index = lo };
}

/// Branch: index of the child whose range holds `key` (cell 0 is minus infinity).
pub fn searchBranch(p: *const Page, key: []const u8) usize {
    var lo: usize = 1;
    var hi: usize = count(p);
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (std.mem.order(u8, keyAt(p, mid), key) == .gt) hi = mid else lo = mid + 1;
    }
    return lo - 1;
}

// ---- meta ---------------------------------------------------------------------------

pub const magic: u64 = std.mem.readInt(u64, "ZIGDBv1\x00", .little);
pub const format_version: u32 = 1;

pub const Meta = struct {
    txn: u64,
    root: Ptr = .none,
    free: Ptr = .none,
    free_count: u64 = 0,
    page_count: u64 = 2,
    entries: u64 = 0,
};

pub fn writeMeta(p: *Page, slot: u64, m: Meta) void {
    @memset(p, 0);
    initHeader(p, .meta, slot, m.txn);
    wr64(p, 32, magic);
    wr32(p, 40, format_version);
    wr32(p, 44, size);
    wr64(p, 48, m.root.pgno);
    wr64(p, 56, m.root.txn);
    wr64(p, 64, m.free.pgno);
    wr64(p, 72, m.free.txn);
    wr64(p, 80, m.free_count);
    wr64(p, 88, m.page_count);
    wr64(p, 96, m.entries);
    seal(p);
}

pub const MetaCheck = enum { ok, no_magic, bad };

/// Decode the metapage in `slot`. Null unless every field checks out (SPEC §5).
pub fn readMeta(p: *const Page, slot: u64) ?Meta {
    if (metaCheck(p, slot) != .ok) return null;
    return .{
        .txn = txnOf(p),
        .root = .{ .pgno = rd64(p, 48), .txn = rd64(p, 56) },
        .free = .{ .pgno = rd64(p, 64), .txn = rd64(p, 72) },
        .free_count = rd64(p, 80),
        .page_count = rd64(p, 88),
        .entries = rd64(p, 96),
    };
}

pub fn metaCheck(p: *const Page, slot: u64) MetaCheck {
    if (rd64(p, 32) != magic) return .no_magic;
    if (!checksumOk(p)) return .bad;
    if (kind(p) != .meta or pgno(p) != slot) return .bad;
    if (rd32(p, 40) != format_version or rd32(p, 44) != size) return .bad;
    if (txnOf(p) == 0 or txnOf(p) > max_txn) return .bad;
    const page_count = rd64(p, 88);
    if (page_count < 2 or page_count > max_pgno) return .bad;
    return .ok;
}

// ---- tests --------------------------------------------------------------------------

test "page: slotted insert, remove, compact keep key order and bytes" {
    var p: Page = undefined;
    initNode(&p, .leaf, 5, 9);
    var buf: [max_cell]u8 = undefined;
    const keys = [_][]const u8{ "m", "c", "x", "a", "q" };
    for (keys) |k| {
        const s = searchLeaf(&p, k);
        try std.testing.expect(!s.found);
        try std.testing.expect(insertCell(&p, s.index, buildLeafCell(&buf, k, .{ .inline_ = k })));
    }
    try std.testing.expectEqual(@as(u16, 5), count(&p));
    try std.testing.expectEqualStrings("a", keyAt(&p, 0));
    try std.testing.expectEqualStrings("x", keyAt(&p, 4));
    removeCell(&p, 2); // "m"
    try std.testing.expect(!searchLeaf(&p, "m").found);
    const before = used(&p);
    compact(&p);
    try std.testing.expectEqual(before, used(&p));
    try std.testing.expectEqualStrings("q", leafValue(&p, 2).inline_);
    try std.testing.expect(nodeSane(&p));
}

test "page: each rule of a sane node, one at a time" {
    const ok = std.testing.expect;
    var buf: [size]u8 = undefined;
    var empty: Page = @splat(0);
    initNode(&empty, .leaf, 5, 9);
    try ok(nodeSane(&empty));
    var p = empty;
    setUpper(&p, size + 8);
    try ok(!nodeSane(&p));
    initNode(&p, .branch, 5, 9);
    try ok(!nodeSane(&p)); // a branch leads somewhere

    // A cell may end with the page, even one that is all header.
    try ok(insertCell(&p, 0, buildBranchCell(&buf, "", .{ .pgno = 2, .txn = 9 })));
    try ok(nodeSane(&p));
    const branch = p;
    for ([_]Ptr{ .{ .pgno = 1, .txn = 9 }, .{ .pgno = max_pgno, .txn = 9 }, .{ .pgno = 2, .txn = 0 }, .{ .pgno = 2, .txn = 10 } }) |to| {
        p = branch;
        setChildAt(&p, 0, to);
        try ok(!nodeSane(&p));
    }
    p = branch;
    setChildAt(&p, 0, .{ .pgno = max_pgno - 1, .txn = 1 });
    try ok(nodeSane(&p));

    var leaf = empty;
    const long_key: [max_key]u8 = @splat('k');
    try ok(insertCell(&leaf, 0, buildLeafCell(&buf, "a", .{ .inline_ = "one" })));
    try ok(insertCell(&leaf, 1, buildLeafCell(&buf, "b", .{ .inline_ = "two" })));
    try ok(insertCell(&leaf, 2, buildLeafCell(&buf, &long_key, .{ .inline_ = "three" })));
    try ok(nodeSane(&leaf));
    p = leaf;
    p[4] = @intFromEnum(Kind.overflow);
    try ok(!nodeSane(&p));
    p = leaf; // one byte of the key becomes one of the value, and the other way round
    wr16(&p, cellOffset(&p, 2), max_key + 1);
    wr32(&p, cellOffset(&p, 2) + 2, 4);
    try ok(!nodeSane(&p));
    p = leaf; // two slots, one cell
    wr16(&p, slotOff(1), cellOffset(&p, 0));
    try ok(!nodeSane(&p));
    p = leaf; // a cell outside the cell area
    const from = cellOffset(&p, 0);
    std.mem.copyForwards(u8, p[2000..], leaf[from..][0..cellSizeAt(&leaf, from)]);
    wr16(&p, slotOff(0), 2000);
    try ok(!nodeSane(&p));
    p = leaf; // a cell whose header, or whose value, leaves the page
    wr16(&p, slotOff(0), size - 2);
    try ok(!nodeSane(&p));
    wr16(&p, size - 2, 0);
    try ok(!nodeSane(&p));
    p = leaf;
    wr32(&p, from + 2, 4);
    try ok(!nodeSane(&p));
    p = leaf; // dead space that is not there
    setFrag(&p, 1);
    try ok(!nodeSane(&p));
    p = leaf; // the cell area reaches into the slots; the sum is right
    setFrag(&p, upper(&p) - header_size);
    setUpper(&p, header_size);
    try ok(!nodeSane(&p));

    // The longest inline value, and one more byte.
    for ([_]usize{ max_cell, max_cell + 1 }) |len| {
        p = empty;
        const at = size - len;
        setCount(&p, 1);
        setUpper(&p, @intCast(at));
        wr16(&p, slotOff(0), @intCast(at));
        wr16(&p, at, 1);
        wr32(&p, at + 2, @intCast(len - leaf_cell_overhead - 1));
        try ok(nodeSane(&p) == (len == max_cell));
    }
    // The longest value on pages of its own, and one more byte.
    for ([_]u32{ max_value, max_value + 1 }) |len| {
        p = empty;
        try ok(insertCell(&p, 0, buildLeafCell(&buf, "v", .{ .big = .{ .len = len, .ptr = .{ .pgno = 7, .txn = 3 } } })));
        try ok(nodeSane(&p) == (len == max_value));
        if (len != max_value) continue;
        p = empty;
        try ok(insertCell(&p, 0, buildLeafCell(&buf, "v", .{ .big = .{ .len = len, .ptr = .{ .pgno = 1, .txn = 3 } } })));
        try ok(!nodeSane(&p));
    }
}

test "page: each rule of a metapage, one at a time" {
    const m: Meta = .{ .txn = 7, .root = .{ .pgno = 2, .txn = 7 }, .free = Ptr.none, .free_count = 0, .page_count = 3, .entries = 1 };
    var good: Page = undefined;
    writeMeta(&good, 1, m);
    try std.testing.expectEqual(m, readMeta(&good, 1).?);
    try std.testing.expectEqual(MetaCheck.bad, metaCheck(&good, 0));
    var p = good;
    p[200] ^= 1;
    try std.testing.expectEqual(MetaCheck.bad, metaCheck(&p, 1));
    p = good;
    p[32] ^= 1;
    seal(&p);
    try std.testing.expectEqual(MetaCheck.no_magic, metaCheck(&p, 1));
    const Change = struct { at: usize, value: u64, sane: bool = false };
    for ([_]Change{
        .{ .at = 16, .value = 0 },
        .{ .at = 16, .value = max_txn, .sane = true },
        .{ .at = 16, .value = max_txn + 1 },
        .{ .at = 40, .value = format_version + 1 | @as(u64, size) << 32 },
        .{ .at = 40, .value = format_version | @as(u64, 2 * size) << 32 },
        .{ .at = 88, .value = 1 },
        .{ .at = 88, .value = 2, .sane = true },
        .{ .at = 88, .value = max_pgno, .sane = true },
        .{ .at = 88, .value = max_pgno + 1 },
    }) |c| {
        p = good;
        wr64(&p, c.at, c.value);
        seal(&p);
        try std.testing.expectEqual(if (c.sane) MetaCheck.ok else MetaCheck.bad, metaCheck(&p, 1));
    }
    p = good;
    p[4] = @intFromEnum(Kind.leaf);
    seal(&p);
    try std.testing.expectEqual(MetaCheck.bad, metaCheck(&p, 1));
}

test "page: inserts fill to the byte and then refuse" {
    var p: Page = undefined;
    initNode(&p, .leaf, 2, 1);
    var buf: [max_cell]u8 = undefined;
    var n: u32 = 0;
    while (true) : (n += 1) {
        var key: [4]u8 = undefined;
        std.mem.writeInt(u32, &key, n, .big);
        const c = buildLeafCell(&buf, &key, .{ .inline_ = "0123456789" });
        if (!insertCell(&p, count(&p), c)) break;
    }
    // 21-byte cells + 2-byte slots in a 4064-byte body.
    try std.testing.expectEqual(@as(u32, body_size / 23), n);
    try std.testing.expect(freeTotal(&p) < 23);
}

test "page: branch search treats cell 0 as minus infinity" {
    var p: Page = undefined;
    initNode(&p, .branch, 3, 1);
    var buf: [64]u8 = undefined;
    _ = insertCell(&p, 0, buildBranchCell(&buf, "", .{ .pgno = 10, .txn = 1 }));
    _ = insertCell(&p, 1, buildBranchCell(&buf, "g", .{ .pgno = 11, .txn = 1 }));
    _ = insertCell(&p, 2, buildBranchCell(&buf, "p", .{ .pgno = 12, .txn = 1 }));
    try std.testing.expectEqual(@as(usize, 0), searchBranch(&p, "a"));
    try std.testing.expectEqual(@as(usize, 1), searchBranch(&p, "g"));
    try std.testing.expectEqual(@as(usize, 1), searchBranch(&p, "o"));
    try std.testing.expectEqual(@as(usize, 2), searchBranch(&p, "zzz"));
    try std.testing.expectEqual(@as(u64, 12), childAt(&p, 2).pgno);
}

test "page: meta round trip is rejected after any single bit flip" {
    var p: Page = undefined;
    const m: Meta = .{ .txn = 7, .root = .{ .pgno = 9, .txn = 6 }, .page_count = 12, .entries = 3 };
    writeMeta(&p, 1, m);
    try std.testing.expectEqual(m, readMeta(&p, 1).?);
    try std.testing.expect(readMeta(&p, 0) == null);
    var bit: usize = 0;
    while (bit < size * 8) : (bit += 97) {
        var q = p;
        q[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        try std.testing.expect(readMeta(&q, 1) == null);
    }
}
