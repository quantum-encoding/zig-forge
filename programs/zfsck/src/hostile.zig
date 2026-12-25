//! One hostile case: an image with random damage goes through the reader and a full repair
//! in memory. Shared by the test suite (a few seeds) and `zig build fuzz` (many).

const std = @import("std");
const zfsck = @import("zfsck");
const Allocator = std.mem.Allocator;

pub const names = [_][]const u8{ "ext2", "ext3", "ext4", "ext4_plain", "quota" };
/// These have a log to replay first.
pub const journal_names = [_][]const u8{ "journal_plain", "journal_v1", "journal_v2", "journal_v3", "journal_fast" };

/// How the cases ended, to show that a run exercised something.
pub const Stats = struct { clean: u64 = 0, repaired: u64 = 0, refused: u64 = 0, no_room: u64 = 0, problems: u64 = 0 };

pub fn image(gpa: Allocator, comptime name: []const u8) ![]u8 {
    return inflate(gpa, @embedFile("testdata/" ++ name ++ ".img.gz"));
}

pub fn inflate(gpa: Allocator, gz: []const u8) ![]u8 {
    var in: std.Io.Reader = .fixed(gz);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var z: std.compress.flate.Decompress = .init(&in, .gzip, window);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    _ = try z.reader.streamRemaining(&out.writer);
    return out.toOwnedSlice();
}

/// Damage `bytes` in a few places that hold something.
pub fn damage(r: std.Random, bytes: []u8) void {
    for (0..r.uintLessThan(usize, 4) + 1) |_| {
        var at: usize = 0;
        for (0..200) |_| {
            at = r.uintLessThan(usize, bytes.len / 4) * 4;
            if (!std.mem.allEqual(u8, bytes[at..][0..4], 0)) break;
        }
        const v: u32 = switch (r.uintLessThan(u8, 5)) {
            0 => r.int(u32),
            1 => r.uintLessThan(u32, 4096),
            2 => 0xffffffff,
            3 => std.mem.readInt(u32, bytes[at..][0..4], .little) ^ @as(u32, 1) << r.int(u5),
            else => std.mem.readInt(u32, bytes[r.uintLessThan(usize, bytes.len / 4) * 4 ..][0..4], .little),
        };
        std.mem.writeInt(u32, bytes[at..][0..4], v, .little);
    }
}

/// The blocks for fast commits in `journal_fast`, as offsets into the image.
pub fn fastArea(gpa: Allocator, bytes: []u8) ![]usize {
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    const raw = try gpa.alloc(u8, fs.geo.inode_size);
    defer gpa.free(raw);
    const n = try fs.readInode(zfsck.format.Ino.journal, raw);
    const blocks: u32 = @intCast(n.size() >> fs.geo.log_block_size);
    var count: [4]u8 = undefined;
    try fs.dev.read(((try fs.map(n, 0)).pblk.? << fs.geo.log_block_size) + 0x54, &count);
    const out = try gpa.alloc(usize, std.mem.readInt(u32, &count, .big) - 1);
    errdefer gpa.free(out);
    for (out, blocks - out.len..) |*o, lblk| o.* = @intCast((try fs.map(n, @intCast(lblk))).pblk.? << fs.geo.log_block_size);
    return out;
}

/// Write one fast commit of these operations (tag, length and value each) into the area, as
/// the only one there is.
pub fn putFast(bytes: []u8, area: []const usize, block_size: usize, tid: u32, features: u32, ops: []const u8) void {
    const w = std.mem.writeInt;
    var sum: u32 = 0;
    var blk: usize = 0;
    var at: usize = 0;
    var b = bytes[area[0]..][0..block_size];
    @memset(b, 0);
    w(u16, b[0..2], 9, .little);
    w(u16, b[2..4], 8, .little);
    w(u32, b[4..8], features, .little);
    w(u32, b[8..12], tid, .little);
    sum = zfsck.crc.crc32c(sum, b[0..12]);
    at = 12;
    var from: usize = 0;
    while (true) {
        const done = from == ops.len;
        const len: usize = if (done) 12 else 4 + @as(usize, std.mem.readInt(u16, ops[from + 2 ..][0..2], .little));
        if (at + len + 4 > block_size) {
            // The rest of a block is one padding tag.
            w(u16, b[at..][0..2], 7, .little);
            w(u16, b[at + 2 ..][0..2], @intCast(block_size - at - 4), .little);
            sum = zfsck.crc.crc32c(sum, b[at..]);
            blk += 1;
            b = bytes[area[blk]..][0..block_size];
            @memset(b, 0);
            at = 0;
        }
        if (done) break;
        @memcpy(b[at..][0..len], ops[from..][0..len]);
        sum = zfsck.crc.crc32c(sum, b[at..][0..len]);
        at += len;
        from += len;
    }
    w(u16, b[at..][0..2], 8, .little);
    w(u16, b[at + 2 ..][0..2], @intCast(block_size - at - 4), .little);
    w(u32, b[at + 4 ..][0..4], tid, .little);
    w(u32, b[at + 8 ..][0..4], zfsck.crc.crc32c(sum, b[at..][0..8]), .little);
    if (blk + 1 < area.len) @memset(bytes[area[blk + 1]..][0..block_size], 0);
}

/// The operations of `journal_fast` changed, repeated and reordered, with sums that fit.
fn twistFast(gpa: Allocator, r: std.Random, bytes: []u8) !void {
    const area = try fastArea(gpa, bytes);
    defer gpa.free(area);
    const tid = std.mem.readInt(u32, bytes[area[0] + 8 ..][0..4], .little);
    var s: zfsck.fast_commit.Scan = .{ .gpa = gpa, .tid = tid };
    defer s.deinit();
    for (area) |at| if (!try s.block(bytes[at..][0..1024])) break;
    var ops: std.ArrayList([]u8) = .empty;
    defer ops.deinit(gpa);
    var at: usize = 0;
    while (at < s.whole) {
        const len = 4 + @as(usize, std.mem.readInt(u16, s.ops.items[at + 2 ..][0..2], .little));
        try ops.append(gpa, s.ops.items[at..][0..len]);
        at += len;
    }
    for (0..r.uintLessThan(usize, 8) + 1) |_| {
        const i = r.uintLessThan(usize, ops.items.len);
        const op = ops.items[i];
        switch (r.uintLessThan(u8, 6)) {
            0 => std.mem.swap([]u8, &ops.items[i], &ops.items[r.uintLessThan(usize, ops.items.len)]),
            1 => _ = ops.orderedRemove(i),
            2 => try ops.insert(gpa, i, ops.items[r.uintLessThan(usize, ops.items.len)]),
            3 => op[0] = r.intRangeAtMost(u8, 1, 6),
            // A number in it becomes a small one, or one bit of it changes.
            4 => std.mem.writeInt(u32, op[4 + 4 * r.uintLessThan(usize, (op.len - 4) / 4) ..][0..4], r.uintLessThan(u32, 600), .little),
            else => op[r.intRangeLessThan(usize, 4, op.len)] ^= @as(u8, 1) << r.int(u3),
        }
        if (ops.items.len == 0) return;
    }
    const all = try std.mem.concat(gpa, u8, ops.items);
    defer gpa.free(all);
    putFast(bytes, area, 1024, tid, 0, all);
}

/// Damage in the quota files alone: numbers in a block of one of them become others.
fn twistQuota(gpa: Allocator, r: std.Random, bytes: []u8) !void {
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    var raw: [256]u8 = undefined;
    const n = try fs.readInode(([_]u32{ 3, 4, 12 })[r.uintLessThan(usize, 3)], &raw);
    for (0..r.uintLessThan(usize, 5) + 1) |_| {
        const lblk = r.uintLessThan(u64, n.size() / 1024);
        const b = bytes[@intCast((try fs.map(n, @intCast(lblk))).pblk.? * 1024)..][0..1024];
        var at: usize = 0;
        for (0..200) |_| {
            at = r.uintLessThan(usize, 256) * 4;
            if (!std.mem.allEqual(u8, b[at..][0..4], 0)) break;
        }
        const v: u32 = switch (r.uintLessThan(u8, 4)) {
            0 => r.int(u32),
            1 => r.uintLessThan(u32, 26),
            2 => std.mem.readInt(u32, b[at..][0..4], .little) ^ @as(u32, 1) << r.int(u5),
            else => 0,
        };
        std.mem.writeInt(u32, b[at..][0..4], v, .little);
    }
}

pub fn case(gpa: Allocator, stats: *Stats, name: []const u8, clean: []const u8, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    const fast = std.mem.eql(u8, name, "journal_fast");
    if (fast and seed % 4 != 0) try twistFast(gpa, prng.random(), bytes);
    const quota = std.mem.eql(u8, name, "quota");
    if (quota and seed % 4 != 0) try twistQuota(gpa, prng.random(), bytes);
    if (!fast and !quota or seed % 4 < 2) damage(prng.random(), bytes);
    const before = std.hash.Wyhash.hash(0, bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    // Whatever the reader does with it, it must return.
    if (zfsck.Fs.open(gpa, mem.device(), .{ .ignore_super_csum = true })) |ok| {
        var fs = ok;
        defer fs.deinit();
        var buf: [256]u8 = undefined;
        var sink: std.Io.Writer.Discarding = .init(&buf);
        zfsck.list.tree(gpa, &fs, .{ .digest = true, .xattrs = true }, &sink.writer) catch {};
    } else |_| {}
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const res = zfsck.fsck.run(gpa, &overlay, .{ .now = 1_800_000_000, .until_clean = true, .want_lost_found = true, .replay = true }, &log) catch |e| switch (e) {
        error.OutOfMemory, error.Restart, error.NotConverging => {
            std.debug.print("{s} seed {d}: {s}\n", .{ name, seed, @errorName(e) });
            return e;
        },
        else => { // refused: also an answer
            stats.refused += 1;
            return;
        },
    };
    if (!res.clean and log.has(.block_shared_unresolved)) {
        // A full filesystem with shared blocks is left alone, and that is said.
        stats.no_room += 1;
        return;
    }
    if (!res.clean) {
        std.debug.print("{s} seed {d}: not clean after {d} runs; last: ", .{ name, seed, res.runs });
        const items = log.items.items;
        for (items[items.len - @min(3, items.len) ..]) |p| std.debug.print("{f}; ", .{p});
        std.debug.print("\n", .{});
        return error.NotClean;
    }
    if (before != std.hash.Wyhash.hash(0, bytes)) return error.ImageModified;
    stats.problems += log.damage;
    if (log.damage == 0) stats.clean += 1 else stats.repaired += 1;
}

