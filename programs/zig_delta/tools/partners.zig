//! Made-up bzip2 streams and bsdiff patches, read here and by others:
//!   partners SECONDS SEED        until the time is over
//!   partners --case SEED NUMBER  one case, whose stream or patch goes to ./case.bin
//!   partners --write SEED COUNT  patches for bspatch: ./N.old, ./N.patch and ./N.new
//!
//! The partner for bzip2 is libbz2. Its blocks are put together from random tables, symbols
//! and origins, not by a compressor, and have the checksum of what libbz2 makes of them, so that
//! they are read to the end. For bsdiff it is `model`, which does what bspatch 4.3 does, a byte at a time.

const std = @import("std");
const delta = @import("delta");
const Allocator = std.mem.Allocator;
const Random = std.Random;

const BzStream = extern struct {
    next_in: ?[*]const u8 = null,
    avail_in: c_uint = 0,
    total_in_lo32: c_uint = 0,
    total_in_hi32: c_uint = 0,
    next_out: ?[*]u8 = null,
    avail_out: c_uint = 0,
    total_out_lo32: c_uint = 0,
    total_out_hi32: c_uint = 0,
    state: ?*anyopaque = null,
    bzalloc: ?*anyopaque = null,
    bzfree: ?*anyopaque = null,
    ptr: ?*anyopaque = null,
};
extern "c" fn BZ2_bzDecompressInit(*BzStream, c_int, c_int) c_int;
extern "c" fn BZ2_bzDecompress(*BzStream) c_int;
extern "c" fn BZ2_bzDecompressEnd(*BzStream) c_int;
extern "c" fn BZ2_bzBuffToBuffCompress([*]u8, *c_uint, [*]const u8, c_uint, c_int, c_int, c_int) c_int;

const stream_end = 4;
/// What a case may give; the largest block with runs gives more.
const room = 1 << 22;

const Bits = struct {
    out: std.ArrayList(u8) = .empty,
    n: usize = 0,
    /// A table has more codes than there can be: refused here, and libbz2 reads on.
    crowded: bool = false,
    /// It has a block as bzip2 before 0.9.5 made them, which libbz2 still reads.
    randomised: bool = false,
    /// A bit was turned over behind the checksums, which can make either of these.
    damaged: bool = false,

    fn put(b: *Bits, gpa: Allocator, v: u64, count: usize) !void {
        for (0..count) |i| {
            if (b.n % 8 == 0) try b.out.append(gpa, 0);
            const bit: u8 = @intCast(v >> @intCast(count - 1 - i) & 1);
            b.out.items[b.n / 8] |= bit << @intCast(7 - b.n % 8);
            b.n += 1;
        }
    }

    fn change(b: *Bits, at: usize, v: u32) void {
        for (0..32) |i| {
            const p = at + i;
            const mask = @as(u8, 0x80) >> @intCast(p % 8);
            b.out.items[p / 8] &= ~mask;
            if (v >> @intCast(31 - i) & 1 == 1) b.out.items[p / 8] |= mask;
        }
    }
};

fn crcOf(b: []const u8) u32 {
    var v: u32 = 0xffffffff;
    for (b) |x| {
        v ^= @as(u32, x) << 24;
        for (0..8) |_| v = v << 1 ^ (if (v >> 31 == 1) @as(u32, 0x04c11db7) else 0);
    }
    return ~v;
}

const Verdict = struct { size: usize, ok: bool, why: [:0]const u8 = "" };

fn theirs(in: []const u8, out: []u8) Verdict {
    var s: BzStream = .{ .next_in = in.ptr, .avail_in = @intCast(in.len), .next_out = out.ptr, .avail_out = @intCast(out.len) };
    if (BZ2_bzDecompressInit(&s, 0, 0) != 0) @panic("BZ2_bzDecompressInit");
    defer _ = BZ2_bzDecompressEnd(&s);
    while (true) {
        const in_before = s.avail_in;
        const out_before = s.avail_out;
        const r = BZ2_bzDecompress(&s);
        const size = out.len - s.avail_out;
        if (r != 0) return .{ .size = size, .ok = r == stream_end, .why = switch (r) {
            stream_end => "end",
            -4 => "BZ_DATA_ERROR",
            -5 => "BZ_DATA_ERROR_MAGIC",
            else => "another error",
        } };
        if (s.avail_in == in_before and s.avail_out == out_before) return .{ .size = size, .ok = false, .why = "more expected" };
    }
}

fn ours(gpa: Allocator, r: Random, in: []const u8, out: []u8) !Verdict {
    var z: delta.Bzip2 = .init(gpa, .of(&in), 0, in.len);
    defer z.deinit();
    const step = if (r.boolean()) out.len else r.intRangeAtMost(usize, 1, 5000);
    var n: usize = 0;
    while (n < out.len) {
        const want = @min(step, out.len - n);
        const k = z.read(out[n..][0..want]) catch |e| return if (e == error.OutOfMemory) e else .{ .size = n, .ok = false, .why = @errorName(e) };
        n += k;
        if (k < want) return .{ .size = n, .ok = true };
    }
    // Full: the end, if it is there, comes with the next read.
    var more: [1]u8 = undefined;
    const k = z.read(&more) catch |e| return if (e == error.OutOfMemory) e else .{ .size = n, .ok = false, .why = @errorName(e) };
    return .{ .size = n, .ok = k == 0 };
}

/// Lengths of a code for `n` symbols: mostly complete, at times with codes left over or too many.
fn lengths(r: Random, out: []u5) void {
    for (out) |*l| l.* = 0;
    var used: usize = 1;
    out[0] = 0;
    while (used < out.len) : (used += 1) {
        // Split a leaf, for which one of two tries is not too deep.
        var i = r.uintLessThan(usize, used);
        for (0..used) |_| {
            if (out[i] < 19) break;
            i = (i + 1) % used;
        }
        out[i] += 1;
        out[used] = out[i];
    }
    r.shuffle(u5, out);
    if (r.uintLessThan(u8, 6) == 0) {
        const i = r.uintLessThan(usize, out.len);
        out[i] = if (r.boolean()) @min(20, out[i] + 1) else @max(1, out[i] - 1);
    }
}

fn block(gpa: Allocator, r: Random, b: *Bits, level: usize) !usize {
    try b.put(gpa, 0x314159265359, 48);
    const crc_at = b.n;
    try b.put(gpa, 0, 32);
    const randomised = r.uintLessThan(u16, 300) == 0;
    b.randomised = b.randomised or randomised;
    try b.put(gpa, @intFromBool(randomised), 1);
    const origin_at = b.n;
    try b.put(gpa, 0, 24);
    // The bytes that occur.
    var used: usize = 0;
    const few = r.boolean();
    const rows: u16 = if (few) @as(u16, 1) << r.int(u4) else r.int(u16);
    try b.put(gpa, rows, 16);
    for (0..@popCount(rows)) |_| {
        const row: u16 = if (few) @as(u16, 1) << r.int(u4) | @as(u16, 1) << r.int(u4) else r.int(u16);
        try b.put(gpa, row, 16);
        used += @popCount(row);
    }
    const symbols = used + 2;
    // The block: symbols first, then the groups they fall into.
    var list: std.ArrayList(u16) = .empty;
    defer list.deinit(gpa);
    const goal = if (r.uintLessThan(u8, 20) == 0) level * 100_000 + r.uintLessThan(usize, 5) -| 2 else r.uintLessThan(usize, 400);
    var len: usize = 0;
    while (len < goal) {
        if (used < 2 or r.uintLessThan(u8, 3) == 0) {
            // A run of the byte in front, at times one that just fits or just does not.
            var run: usize = if (goal > 1000 or r.uintLessThan(u8, 30) == 0) goal - len + r.uintLessThan(usize, 3) -| 1 else r.intRangeAtMost(usize, 1, 12);
            len += run;
            while (run > 0) {
                const s: usize = if (run & 1 == 1) 0 else 1;
                try list.append(gpa, @intCast(s));
                run = (run - 1 - s) / 2;
            }
            // Runs side by side would be one.
            if (used < 2) break;
        }
        try list.append(gpa, @intCast(r.intRangeAtMost(usize, 2, if (r.boolean()) @min(used, 4) else used)));
        len += 1;
    }
    try list.append(gpa, @intCast(symbols - 1));
    const origin: u32 = if (r.uintLessThan(u8, 40) == 0) @intCast(len) else @intCast(r.uintLessThan(usize, @max(len, 1)));
    for (0..24) |i| {
        if (origin >> @intCast(23 - i) & 1 == 1) b.out.items[(origin_at + i) / 8] |= @as(u8, 0x80) >> @intCast((origin_at + i) % 8);
    }

    const groups = (list.items.len + 49) / 50;
    const tables = r.intRangeAtMost(usize, 2, 6);
    try b.put(gpa, tables, 3);
    // More selectors than are needed, at times more than any block needs, or one too few.
    const listed = switch (r.uintLessThan(u16, 200)) {
        0 => groups - 1,
        1 => 18002 + r.uintLessThan(usize, 5) -| 2,
        2 => 32767,
        3...30 => groups + r.uintLessThan(usize, 30),
        else => groups,
    };
    try b.put(gpa, @min(listed, 32767), 15);
    var chosen: std.ArrayList(u8) = .empty;
    defer chosen.deinit(gpa);
    var recent = [6]u8{ 0, 1, 2, 3, 4, 5 };
    for (0..@min(listed, 32767)) |_| {
        const j = r.uintLessThan(usize, tables);
        try b.put(gpa, (@as(u64, 1) << @intCast(j + 1)) - 2, j + 1);
        const x = recent[j];
        std.mem.copyBackwards(u8, recent[1 .. j + 1], recent[0..j]);
        recent[0] = x;
        try chosen.append(gpa, x);
    }
    var codes: [6][258]u32 = undefined;
    var sizes: [6][258]u5 = undefined;
    for (codes[0..tables], sizes[0..tables]) |*c, *all| {
        const l = all[0..symbols];
        lengths(r, l);
        var sum: u32 = 0;
        for (l) |x| sum += @as(u32, 1) << (20 - x);
        b.crowded = b.crowded or sum > 1 << 20;
        var now = r.intRangeAtMost(i32, 1, 20);
        try b.put(gpa, @intCast(now), 5);
        for (l) |want| {
            // A way about, with the same end.
            if (r.uintLessThan(u8, 50) == 0 and now < 20) {
                try b.put(gpa, 0b1011, 4);
            }
            while (now != want) {
                try b.put(gpa, if (now < want) 0b10 else 0b11, 2);
                now += if (now < want) 1 else -1;
            }
            try b.put(gpa, 0, 1);
        }
        var code: u32 = 0;
        for (1..21) |n| {
            for (l, 0..) |x, s| if (x == n) {
                c[s] = code;
                code += 1;
            };
            code <<= 1;
        }
    }
    for (list.items, 0..) |s, i| {
        const t = if (i / 50 < chosen.items.len) chosen.items[i / 50] else 0;
        try b.put(gpa, codes[t][s], sizes[t][s]);
    }
    return crc_at;
}

/// A stream of some blocks whose checksums are right wherever libbz2 reads them.
fn stream(gpa: Allocator, r: Random, out: []u8) !Bits {
    var b: Bits = .{};
    errdefer b.out.deinit(gpa);
    const level = r.intRangeAtMost(usize, 1, if (r.uintLessThan(u8, 10) == 0) 9 else 1);
    try b.put(gpa, 0x425a68, 24);
    try b.put(gpa, '0' + level, 8);
    var all: u32 = 0;
    var before: usize = 0;
    for (0..r.uintAtMost(usize, 3)) |_| {
        const crc_at = try block(gpa, r, &b, level);
        const v = theirs(b.out.items, out);
        // A block before this one that was refused stays the last.
        if (v.size < before) break;
        const crc = crcOf(out[before..v.size]);
        b.change(crc_at, crc);
        all = std.math.rotl(u32, all, 1) ^ crc;
        before = v.size;
    }
    try b.put(gpa, 0x177245385090, 48);
    try b.put(gpa, if (r.uintLessThan(u8, 100) == 0) all +% 1 else all, 32);
    // Damage behind the checksums, for the few that are read far enough.
    if (r.uintLessThan(u8, 10) == 0) {
        const at = r.uintLessThan(usize, b.out.items.len);
        b.out.items[at] ^= @as(u8, 1) << r.int(u3);
        b.damaged = true;
    }
    if (r.uintLessThan(u8, 20) == 0) b.out.items.len = r.uintAtMost(usize, b.out.items.len);
    return b;
}

fn number(v: i64) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, @abs(v) | (if (v < 0) @as(u64, 1) << 63 else 0), .little);
    return b;
}

fn squeeze(gpa: Allocator, out: *std.ArrayList(u8), b: []const u8) !void {
    try out.ensureUnusedCapacity(gpa, b.len + b.len / 50 + 700);
    var n: c_uint = @intCast(out.unusedCapacitySlice().len);
    const some: [1]u8 = .{0};
    if (BZ2_bzBuffToBuffCompress(out.unusedCapacitySlice().ptr, &n, if (b.len > 0) b.ptr else &some, @intCast(b.len), 1, 0, 0) != 0) @panic("BZ2_bzBuffToBuffCompress");
    out.items.len += n;
}

const Patch = struct {
    old: []u8,
    patch: []u8,
    /// What bspatch makes of it, or null if it refuses it.
    new: ?[]u8,

    fn deinit(p: *Patch, gpa: Allocator) void {
        gpa.free(p.old);
        gpa.free(p.patch);
        if (p.new) |n| gpa.free(n);
    }
};

/// `tame` leaves out what bspatch 4.3 itself does wrong: places near the ends of its numbers.
fn patchOf(gpa: Allocator, r: Random, tame: bool) !Patch {
    const old = try gpa.alloc(u8, r.uintLessThan(usize, 3000));
    errdefer gpa.free(old);
    r.bytes(old);
    var controls: std.ArrayList(u8) = .empty;
    defer controls.deinit(gpa);
    var add: std.ArrayList(u8) = .empty;
    defer add.deinit(gpa);
    var extra: std.ArrayList(u8) = .empty;
    defer extra.deinit(gpa);
    const Control = struct { copy: i64, extra: i64, seek: i64 };
    var list: std.ArrayList(Control) = .empty;
    defer list.deinit(gpa);
    var size: usize = 0;
    for (0..r.uintLessThan(usize, 12)) |_| {
        const copy = if (r.uintLessThan(u8, 5) == 0) 0 else r.uintLessThan(usize, 900);
        const more = if (r.uintLessThan(u8, 3) == 0) 0 else r.uintLessThan(usize, 300);
        const seek: i64 = switch (r.uintLessThan(u8, if (tame) 10 else 12)) {
            0 => 0,
            1...9 => r.intRangeAtMost(i64, -4000, 4000),
            10 => r.int(i63),
            else => if (r.boolean()) std.math.maxInt(i64) else -std.math.maxInt(i64),
        };
        try list.append(gpa, .{ .copy = @intCast(copy), .extra = @intCast(more), .seek = seek });
        for (0..copy) |_| try add.append(gpa, if (r.uintLessThan(u8, 8) == 0) r.int(u8) else 0);
        for (0..more) |_| try extra.append(gpa, r.int(u8));
        size += copy + more;
    }
    if (list.items.len > 0 and !tame and r.uintLessThan(u8, 6) == 0) {
        const c = &list.items[r.uintLessThan(usize, list.items.len)];
        const v: i64 = switch (r.uintLessThan(u8, 3)) {
            0 => -1,
            1 => std.math.maxInt(i64),
            else => r.uintLessThan(u16, 5000),
        };
        if (r.boolean()) c.copy = v else c.extra = v;
    }
    if (!tame and r.uintLessThan(u8, 10) == 0) size += r.intRangeAtMost(usize, 1, 5);
    for (list.items) |c| for ([3]i64{ c.copy, c.extra, c.seek }) |v| try controls.appendSlice(gpa, &number(v));

    var patch: std.ArrayList(u8) = .empty;
    errdefer patch.deinit(gpa);
    try patch.appendSlice(gpa, "BSDIFF40");
    try patch.appendNTimes(gpa, 0, 24);
    try squeeze(gpa, &patch, controls.items);
    const a = patch.items.len;
    try squeeze(gpa, &patch, add.items);
    const b = patch.items.len;
    try squeeze(gpa, &patch, extra.items);
    patch.items[8..32].* = @bitCast([3][8]u8{ number(@intCast(a - 32)), number(@intCast(b - a)), number(@intCast(size)) });

    // As bspatch 4.3, with numbers that cannot overflow.
    const new = try gpa.alloc(u8, size);
    var at: i128 = 0;
    var n: usize = 0;
    var from: usize = 0;
    var from_extra: usize = 0;
    const right = for (list.items) |c| {
        if (n == size) break true;
        if (c.copy < 0 or c.extra < 0 or c.copy > size - n or c.copy > add.items.len - from) break false;
        for (0..@intCast(c.copy)) |i| {
            const p = at + i;
            new[n + i] = add.items[from + i] +% (if (p >= 0 and p < old.len) old[@intCast(p)] else 0);
        }
        n += @intCast(c.copy);
        from += @intCast(c.copy);
        at += c.copy;
        if (at > std.math.maxInt(i64)) break false;
        if (c.extra > size - n or c.extra > extra.items.len - from_extra) break false;
        @memcpy(new[n..][0..@intCast(c.extra)], extra.items[from_extra..][0..@intCast(c.extra)]);
        n += @intCast(c.extra);
        from_extra += @intCast(c.extra);
        at += c.seek;
        // Refused here, and undefined in C.
        if (n < size and std.math.cast(i64, at) == null) break false;
    } else n == size;
    if (!right) gpa.free(new);
    return .{ .old = old, .patch = try patch.toOwnedSlice(gpa), .new = if (right) new else null };
}

/// Null if it is refused.
fn applied(gpa: Allocator, r: Random, p: Patch) !?[]u8 {
    const old: []const u8 = p.old;
    const patch: []const u8 = p.patch;
    var b = delta.Bsdiff.init(gpa, .of(&old), .of(&patch), .{ .result_max = 1 << 20 }) catch |e| return if (e == error.OutOfMemory) e else null;
    defer b.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const step = r.intRangeAtMost(usize, 1, 3000);
    while (true) {
        const s = b.read(try out.addManyAsSlice(gpa, step)) catch |e| return if (e == error.OutOfMemory) e else null;
        out.items.len -= step - s.out;
        if (s.done) return try out.toOwnedSlice(gpa);
        if (s.out == 0) @panic("nothing happens");
    }
}

const Tally = struct { bzip2: [2][2]u64 = @splat(@splat(0)), bsdiff: [2]u64 = @splat(0), crowded: u64 = 0, damaged: u64 = 0 };

const Found = error{ OtherVerdict, OtherBytes };

fn case(gpa: Allocator, seed: u64, n: u64, tally: *Tally, a: []u8, b: []u8, keep: ?*std.ArrayList(u8)) !void {
    var prng: Random.DefaultPrng = .init(seed *% 0x9e3779b97f4a7c15 +% n);
    const r = prng.random();
    if (n % 4 == 0) {
        var p = try patchOf(gpa, r, false);
        defer p.deinit(gpa);
        if (keep) |k| try k.appendSlice(gpa, p.patch);
        const new = try applied(gpa, r, p);
        defer if (new) |x| gpa.free(x);
        tally.bsdiff[@intFromBool(new != null)] += 1;
        if (keep != null) std.debug.print("model: {s}, here: {s}\n", .{ if (p.new == null) "refused" else "taken", if (new == null) "refused" else "taken" });
        if ((new == null) != (p.new == null)) return error.OtherVerdict;
        if (new) |x| if (!std.mem.eql(u8, x, p.new.?)) return error.OtherBytes;
        return;
    }
    var s = try stream(gpa, r, a);
    defer s.out.deinit(gpa);
    if (keep) |k| try k.appendSlice(gpa, s.out.items);
    const x = theirs(s.out.items, a);
    const y = try ours(gpa, r, s.out.items, b);
    if (x.size == a.len) return;
    if (keep != null) std.debug.print("libbz2: {d} bytes, {s}; here: {d} bytes, {s}\n", .{ x.size, x.why, y.size, y.why });
    tally.bzip2[@intFromBool(y.ok)][@intFromBool(x.ok)] += 1;
    if ((s.crowded or s.randomised or s.damaged) and x.ok and !y.ok) {
        if (s.crowded or s.randomised) tally.crowded += 1 else tally.damaged += 1;
        return;
    }
    if (x.ok != y.ok) return error.OtherVerdict;
    if (x.ok and (x.size != y.size or !std.mem.eql(u8, a[0..x.size], b[0..y.size]))) return error.OtherBytes;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.Usage;
    const a = try gpa.alloc(u8, room);
    defer gpa.free(a);
    const b = try gpa.alloc(u8, room);
    defer gpa.free(b);
    var tally: Tally = .{};
    const cwd = std.Io.Dir.cwd();
    if (args[1][0] == '-') {
        const seed = try std.fmt.parseInt(u64, args[2], 10);
        const n = try std.fmt.parseInt(u64, args[3], 10);
        if (std.mem.eql(u8, args[1], "--case")) {
            var kept: std.ArrayList(u8) = .empty;
            defer kept.deinit(gpa);
            const e = case(gpa, seed, n, &tally, a, b, &kept);
            try cwd.writeFile(io, .{ .sub_path = "case.bin", .data = kept.items });
            return e;
        }
        var prng: Random.DefaultPrng = .init(seed);
        var name: [40]u8 = undefined;
        for (0..n) |i| {
            var p = try patchOf(gpa, prng.random(), true);
            defer p.deinit(gpa);
            for ([_][]const u8{ "old", "patch", "new" }, [_][]const u8{ p.old, p.patch, p.new orelse continue }) |k, d| {
                try cwd.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "{d}.{s}", .{ i, k }), .data = d });
            }
        }
        return;
    }
    const seconds = try std.fmt.parseInt(i64, args[1], 10);
    const seed = try std.fmt.parseInt(u64, args[2], 10);
    const start = std.Io.Clock.awake.now(io);
    var differ: usize = 0;
    var n: u64 = 0;
    while (n % 64 != 0 or start.untilNow(io, .awake).toSeconds() < seconds) : (n += 1) {
        case(gpa, seed, n, &tally, a, b, null) catch |e| switch (e) {
            Found.OtherVerdict, Found.OtherBytes => {
                differ += 1;
                if (differ <= 20) std.debug.print("{t}: --case {d} {d}\n", .{ e, seed, n });
            },
            else => return e,
        };
    }
    std.debug.print(
        \\{d} cases, {d} differ
        \\bzip2: {d} read by both, {d} refused by both, {d} read only here, {d} read only by libbz2, {d} of them with too many codes or randomised, {d} damaged
        \\bsdiff: {d} applied, {d} refused
        \\
    , .{ n, differ, tally.bzip2[1][1], tally.bzip2[0][0], tally.bzip2[1][0], tally.bzip2[0][1], tally.crowded, tally.damaged, tally.bsdiff[1], tally.bsdiff[0] });
    if (differ > 0) std.process.exit(1);
}
