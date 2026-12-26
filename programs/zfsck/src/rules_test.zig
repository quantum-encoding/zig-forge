//! Rules that a whole repair does not show when they break, each on its own.

const std = @import("std");
const zfsck = @import("zfsck");
const hostile = @import("hostile.zig");
const f = zfsck.format;
const S = f.S;
const repair = zfsck.repair;
const crc32c = zfsck.crc.crc32c;
const testing = std.testing;
const gpa = testing.allocator;
const ones = ~@as(u32, 0);

fn w32(b: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], v, .little);
}

test "protection block: who holds the filesystem" {
    const bytes = try hostile.image(gpa, "ext4");
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    const at = 1500 * 1024;
    var sb: f.Super = undefined;
    sb.raw = bytes[1024..2048].*;
    const plain = sb.raw;
    sb.set(u32, S.incompat, sb.get(u32, S.incompat) | f.Incompat.mmp);
    sb.set(u64, S.mmp_block, 1500);
    const seed = sb.csumSeed();
    const put = struct {
        fn block(raw: *[1024]u8, seq: u32, interval: u16, s: u32) void {
            @memset(raw, 0);
            // struct mmp_struct in fs/ext4/ext4.h.
            w32(raw, 0, 0x004D4D50);
            w32(raw, 4, seq);
            std.mem.writeInt(u16, raw[0x70..][0..2], interval, .little);
            w32(raw, 1020, crc32c(s, raw[0..1020]));
        }
    }.block;
    const Want = union(enum) { free, held, wait: u32 };
    // EXT4_MMP_SEQ_CLEAN, _FSCK and _MAX; the wait is min(2n + 1, n + 60) seconds, n at least 5
    // and at most 300, as in ext4_multi_mount_protect().
    for ([_]struct { u32, u16, u16, Want }{
        .{ 0xFF4D4D50, 5, 5, .free },
        .{ 0xE24D4D50, 5, 5, .held },
        .{ 0xFFFFFFFF, 5, 5, .held },
        .{ 0xE24D4D4F, 5, 5, .{ .wait = 11 } },
        .{ 1, 0, 0, .{ .wait = 11 } },
        .{ 1, 20, 5, .{ .wait = 41 } },
        .{ 1, 5, 20, .{ .wait = 41 } },
        .{ 1, 100, 5, .{ .wait = 160 } },
        .{ 1, 60000, 5, .{ .wait = 360 } },
    }) |x| {
        const seq, const interval, const own, const want = x;
        sb.set(u16, S.mmp_interval, own);
        sb.seal();
        bytes[1024..2048].* = sb.raw;
        put(bytes[at..][0..1024], seq, interval, seed);
        const have = try zfsck.mmp.state(mem.device());
        switch (want) {
            .free => try testing.expectEqual(zfsck.mmp.State.free, have),
            .held => try testing.expectEqual(zfsck.mmp.State.held, have),
            .wait => |s| try testing.expectEqual(zfsck.mmp.State{ .counting = .{ .seq = seq, .wait = s } }, have),
        }
    }
    // Damage is for the check to repair: a wrong sum, no magic, no such block, no feature.
    bytes[at + 100] ^= 1;
    try testing.expectEqual(zfsck.mmp.State.free, try zfsck.mmp.state(mem.device()));
    put(bytes[at..][0..1024], 1, 5, seed);
    w32(bytes, at, 0x004D4D51);
    w32(bytes, at + 1020, crc32c(seed, bytes[at..][0..1020]));
    try testing.expectEqual(zfsck.mmp.State.free, try zfsck.mmp.state(mem.device()));
    for ([_]u64{ 0, 1, 1 << 40, std.math.maxInt(u64) }) |block| {
        sb.set(u64, S.mmp_block, block);
        sb.seal();
        bytes[1024..2048].* = sb.raw;
        try testing.expectEqual(zfsck.mmp.State.free, try zfsck.mmp.state(mem.device()));
    }
    put(bytes[at..][0..1024], 1, 5, seed);
    bytes[1024..2048].* = plain;
    std.mem.writeInt(u64, bytes[1024 + S.mmp_block ..][0..8], 1500, .little);
    try testing.expectEqual(zfsck.mmp.State.free, try zfsck.mmp.state(mem.device()));
    var tiny: zfsck.device.Mem = .{ .bytes = bytes[0..2047] };
    try testing.expectEqual(zfsck.mmp.State.free, try zfsck.mmp.state(tiny.device()));
}

test "what is written back is all of the repair, a replayed journal included" {
    const bytes = try hostile.image(gpa, "journal_v3");
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const res = try zfsck.fsck.run(gpa, &overlay, .{ .now = 1_800_000_000, .replay = true, .until_clean = true }, &log);
    try testing.expect(res.clean and overlay.late != null);
    const want = try gpa.alloc(u8, bytes.len);
    defer gpa.free(want);
    try overlay.device().read(0, want);
    const pieces = try repair.plan(gpa, &overlay);
    defer gpa.free(pieces);
    const before = try gpa.dupe(u8, bytes);
    defer gpa.free(before);
    const store = try gpa.alloc(u8, @intCast(repair.storeSize(pieces.len)));
    defer gpa.free(store);

    // Without room to save everything, nothing is written.
    var small: zfsck.device.Mem = .{ .bytes = store[0 .. store.len - 1] };
    try testing.expectError(error.BadStore, repair.apply(&overlay, pieces, small.device()));
    try testing.expectEqualSlices(u8, before, bytes);

    var saved: zfsck.device.Mem = .{ .bytes = store };
    try repair.apply(&overlay, pieces, saved.device());
    try testing.expectEqualSlices(u8, want, bytes);

    // Another version, another unit, more records than there are: with the header's own sum
    // right, still not believed.
    for ([_]struct { usize, u32 }{ .{ 8, 99 }, .{ 12, 512 }, .{ 24, @intCast(pieces.len + 1) }, .{ 28, 1 << 31 } }) |x| {
        const old = std.mem.readInt(u32, store[x[0]..][0..4], .little);
        w32(store, x[0], x[1]);
        w32(store, 36, crc32c(ones, store[0..36]));
        try testing.expectError(error.CorruptUndo, repair.undo(mem.device(), saved.device(), true));
        try testing.expectEqualSlices(u8, want, bytes);
        w32(store, x[0], old);
    }
    w32(store, 36, crc32c(ones, store[0..36]));
    var none: zfsck.device.Mem = .{ .bytes = store[0..1023] };
    try testing.expectError(error.NoUndo, repair.undo(mem.device(), none.device(), true));
    _ = try repair.undo(mem.device(), saved.device(), false);
    try testing.expectEqualSlices(u8, before, bytes);
}

/// Fails at write `left`, and keeps what was written until then.
const Stops = struct {
    mem: zfsck.device.Mem,
    left: usize,

    fn device(s: *Stops) zfsck.Device {
        return .{ .ptr = s, .size = s.mem.bytes.len, .vtable = &.{ .read = read, .write = write, .flush = flush } };
    }
    fn read(ctx: *anyopaque, at: u64, buf: []u8) zfsck.device.Error!void {
        const s: *Stops = @ptrCast(@alignCast(ctx));
        return s.mem.device().read(at, buf);
    }
    fn write(ctx: *anyopaque, at: u64, data: []const u8) zfsck.device.Error!void {
        const s: *Stops = @ptrCast(@alignCast(ctx));
        if (s.left == 0) return error.InputOutput;
        s.left -= 1;
        return s.mem.device().write(at, data);
    }
    fn flush(_: *anyopaque) zfsck.device.Error!void {}
};

test "while a repair is written the superblock says there are errors, and nothing else is claimed" {
    const State = enum { sealed, unsealed, foreign };
    for ([_]State{ .sealed, .unsealed, .foreign }) |state| {
        const bytes = try hostile.image(gpa, "ext4");
        defer gpa.free(bytes);
        switch (state) {
            .sealed => {},
            .unsealed => bytes[1024 + 0x3FC] ^= 1,
            .foreign => bytes[1024 + S.magic_off] ^= 1,
        }
        const before = bytes[1024..2048].*;
        var disk: Stops = .{ .mem = .{ .bytes = bytes }, .left = 1 };
        var overlay: zfsck.Overlay = .init(gpa, disk.device());
        defer overlay.deinit();
        for ([_]u64{ 1500, 1600 }) |b| try overlay.device().write(b * 1024, "changed");
        const pieces = try repair.plan(gpa, &overlay);
        defer gpa.free(pieces);
        const store = try gpa.alloc(u8, @intCast(repair.storeSize(pieces.len)));
        defer gpa.free(store);
        var saved: zfsck.device.Mem = .{ .bytes = store };
        try testing.expectError(error.InputOutput, repair.apply(&overlay, pieces, saved.device()));
        var sb: f.Super = undefined;
        sb.raw = bytes[1024..2048].*;
        if (state == .foreign) {
            try testing.expectEqualSlices(u8, &before, &sb.raw);
        } else {
            try testing.expectEqual(2, sb.get(u16, S.state) & 3);
            // A sum that was wrong is not made right: nobody has judged the contents.
            try testing.expectEqual(state == .sealed, sb.checksumOk());
        }
    }
}

test "attribute lists: the end, the name's kind, and when a block may be shared" {
    const Entry = struct {
        fn put(area: []u8, at: usize, index: u8, hash: u32) void {
            // struct ext4_xattr_entry: a name of four bytes and no value.
            @memset(area[at..][0..20], 0);
            area[at] = 4;
            area[at + 1] = index;
            w32(area, at + 12, hash);
            @memcpy(area[at + 16 ..][0..4], "name");
        }
        fn valid(area: []const u8, kind: zfsck.xattr.AreaKind) !bool {
            var refs: std.ArrayList(zfsck.reader.Attr) = .empty;
            defer refs.deinit(gpa);
            return zfsck.xattr.validArea(gpa, .{ .area = area, .pos = 0 }, kind, &refs);
        }
    };
    var area: [24]u8 = @splat(0);
    Entry.put(&area, 0, 1, 0);
    try testing.expect(try Entry.valid(&area, .inode));
    // Without the zero word that ends the list.
    try testing.expect(!try Entry.valid(area[0..20], .inode));
    try testing.expect(!try Entry.valid(area[0..22], .inode));

    // blockHash: the hashes in order, each turned in by 16 bits; one without a hash means that
    // the block is never shared (ext4_xattr_rehash).
    var block: [128]u8 = @splat(0);
    Entry.put(&block, 32, 1, 0x11112222);
    Entry.put(&block, 52, 1, 0x33334444);
    try testing.expectEqual(0x22221111 ^ 0x33334444, zfsck.xattr.blockHash(&block));
    w32(&block, 32 + 12, 0);
    try testing.expectEqual(0, zfsck.xattr.blockHash(&block));
}

test "geometry: what cannot be a filesystem is refused, at the first value that is too much" {
    const bytes = try hostile.image(gpa, "ext4");
    defer gpa.free(bytes);
    const good: *const [1024]u8 = bytes[1024..2048];
    _ = try f.Geometry.parse(good);
    const bigalloc = @as(u32, 1) << 9;
    // ext2fs_open2() and ext4_fill_super() have the same limits. Blocks are 1 KiB here.
    const Set = struct { usize, u32 };
    for ([_]struct { ?anyerror, []const Set }{
        .{ error.BadMagic, &.{.{ 0x38, 0xEF52 }} },
        .{ error.BadRevision, &.{.{ S.rev_level, 2 }} },
        .{ error.BadBlockSize, &.{ .{ S.log_block_size, 7 }, .{ S.log_cluster_size, 7 } } },
        .{ error.BadClusterSize, &.{.{ S.log_cluster_size, 1 }} },
        .{ error.BadClusterSize, &.{ .{ S.log_block_size, 1 }, .{ S.log_cluster_size, 0 }, .{ S.ro_compat, bigalloc } } },
        .{ error.BadClusterSize, &.{ .{ S.log_cluster_size, 20 }, .{ S.ro_compat, bigalloc } } },
        .{ error.BadBlocksPerGroup, &.{ .{ S.blocks_per_group, 0 }, .{ S.clusters_per_group, 0 } } },
        .{ error.BadBlocksPerGroup, &.{ .{ S.blocks_per_group, 8196 }, .{ S.clusters_per_group, 8196 } } },
        .{ error.BadBlocksPerGroup, &.{ .{ S.blocks_per_group, 8200 }, .{ S.clusters_per_group, 8200 } } },
        .{ error.BadBlocksPerGroup, &.{.{ S.clusters_per_group, 4096 }} },
        .{ error.BadInodesPerGroup, &.{.{ S.inodes_per_group, 0 }} },
        .{ error.BadInodesPerGroup, &.{.{ S.inodes_per_group, 8200 }} },
        .{ error.BadInodesPerGroup, &.{ .{ S.inodes_per_group, 8192 }, .{ S.blocks_per_group, 2048 }, .{ S.clusters_per_group, 2048 } } },
        .{ error.BadFirstDataBlock, &.{.{ S.first_data_block, 2 }} },
        .{ error.BadFirstDataBlock, &.{.{ S.first_data_block, 0 }} },
        .{ error.BadBlocksCount, &.{ .{ S.blocks_count_lo, 1 }, .{ S.blocks_count_hi, 0 } } },
        .{ error.BadReservedGdt, &.{.{ S.reserved_gdt_blocks, 257 }} },
        .{ null, &.{.{ S.reserved_gdt_blocks, 256 }} },
        .{ null, &.{.{ S.rev_level, 1 }} },
    }) |x| {
        const want, const sets = x;
        var sb: f.Super = undefined;
        sb.raw = good.*;
        for (sets) |s| switch (s[0]) {
            0x38, S.reserved_gdt_blocks => sb.set(u16, s[0], @intCast(s[1])),
            else => sb.set(u32, s[0], s[1]),
        };
        if (f.Geometry.parse(&sb.raw)) |_| {
            try testing.expectEqual(null, want);
        } else |e| try testing.expect(want != null and want.? == e);
    }
}

fn b32(b: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], v, .big);
}

test "journal superblock: what is damage, what is a later version, and what is sound" {
    inline for (.{ "journal_v1", "journal_v3" }) |name| {
        const bytes = try hostile.image(gpa, name);
        defer gpa.free(bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        var j: zfsck.journal.Journal = try .open(&fs);
        defer j.deinit();
        try j.validate();
        const good = j.super[0..1024].*;
        const v3 = comptime std.mem.eql(u8, name, "journal_v3");
        // journal_superblock_t in include/linux/jbd2.h; big-endian.
        const common = [_]struct { usize, u32, anyerror }{
            .{ 0x00, 0xC03B3999, error.BadSuper },
            .{ 0x04, 1, error.BadSuper },
            .{ 0x04, 5, error.BadSuper },
            .{ 0x04, 6, error.Unsupported },
            .{ 0x0C, 2048, error.BadSuper },
            .{ 0x10, 1023, error.BadSuper },
            .{ 0x10, 1 << 30, error.BadSuper },
            .{ 0x14, 0, error.BadSuper },
            .{ 0x14, 1 << 30, error.BadSuper },
            .{ 0x1C, 1 << 30, error.BadSuper },
        };
        const later = [_]struct { usize, u32, anyerror }{
            .{ 0x24, 1, error.BadSuper }, // v1 checksums besides v3 ones
            .{ 0x28, 0x18, error.BadSuper }, // v2 checksums besides v3 ones
            .{ 0x28, 0x50, error.Unsupported },
            .{ 0x2C, 1, error.Unsupported },
            .{ 0x40, 2, error.BadSuper }, // two filesystems use it
            .{ 0x50, 0x01000000, error.BadSuper }, // crc32
        };
        // Version 1 of the superblock ends at 0x24; this one has more.
        const old = [_]struct { usize, u32, anyerror }{.{ 0x04, 3, error.BadSuper }};
        for (common ++ if (v3) later else old) |x| {
            j.super[0..1024].* = good;
            b32(j.super, x[0], x[1]);
            if (v3) {
                b32(j.super, 0xFC, 0);
                b32(j.super, 0xFC, crc32c(ones, j.super[0..1024]));
            }
            errdefer std.debug.print("{s}: 0x{x} = 0x{x}\n", .{ name, x[0], x[1] });
            try testing.expectError(x[2], j.validate());
        }
        if (v3) {
            j.super[0..1024].* = good;
            j.super[0xFC] ^= 1;
            try testing.expectError(error.BadSuper, j.validate());
            // As many blocks for fast commits as there are after the first, and one fewer.
            const len = std.mem.readInt(u32, good[0x10..0x14], .big);
            for ([_]u32{ len - 1, len - 2 }) |n| {
                j.super[0..1024].* = good;
                b32(j.super, 0x28, std.mem.readInt(u32, good[0x28..0x2C], .big) | 0x20);
                b32(j.super, 0x54, n);
                b32(j.super, 0xFC, 0);
                b32(j.super, 0xFC, crc32c(ones, j.super[0..1024]));
                if (n == len - 1) try testing.expectError(error.BadSuper, j.validate()) else try j.validate();
            }
        }
    }
}

test "a device does not read or write past its end" {
    var bytes: [2048]u8 = @splat(7);
    var mem: zfsck.device.Mem = .{ .bytes = &bytes };
    var buf: [1024]u8 = undefined;
    for ([_]u64{ 1025, 2048, 2049, std.math.maxInt(u64) - 1023, std.math.maxInt(u64) }) |at| {
        try testing.expectError(error.OutOfBounds, mem.device().read(at, &buf));
        try testing.expectError(error.OutOfBounds, mem.device().write(at, &buf));
    }
    try mem.device().read(1024, &buf);
    mem.read_only = true;
    try testing.expectError(error.ReadOnly, mem.device().write(0, &buf));
}

test "superblock copies and descriptors are where dumpe2fs finds them" {
    const text = try hostile.inflate(gpa, @embedFile("testdata/layout.gz"));
    defer gpa.free(text);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    var filesystems: usize = 0;
    while (lines.next()) |head| {
        try testing.expect(std.mem.startsWith(u8, head, "sb "));
        filesystems += 1;
        var raw: [1024]u8 = undefined;
        _ = try std.fmt.hexToBytes(&raw, head[3..]);
        const geo = try f.Geometry.parse(&raw);
        for (0..geo.groups) |g| {
            const m = geo.groupMeta(@intCast(g));
            var want = [_]?[2]u64{ null, null, null };
            if (lines.peek()) |l| if (!std.mem.startsWith(u8, l, "sb ")) {
                var words = std.mem.tokenizeScalar(u8, l, ' ');
                if (try std.fmt.parseInt(u32, words.next().?, 10) == g) {
                    _ = lines.next();
                    for (&want) |*w| {
                        const range = words.next().?;
                        const dash = std.mem.indexOfScalar(u8, range, '-').?;
                        if (range.len > 1) w.* = .{ try std.fmt.parseInt(u64, range[0..dash], 10), try std.fmt.parseInt(u64, range[dash + 1 ..], 10) };
                    }
                }
            };
            const none: ?[2]u64 = null;
            const after = m.desc_start + m.desc_blocks;
            errdefer std.debug.print("filesystem {d}, group {d}: {any}, dumpe2fs: {any}\n", .{ filesystems, g, m, want });
            try testing.expectEqual(want[0], if (m.super) |b| .{ b, b } else none);
            try testing.expectEqual(want[1], if (m.desc_blocks != 0) .{ m.desc_start, after - 1 } else none);
            try testing.expectEqual(want[2], if (m.reserved_blocks != 0) .{ after, after + m.reserved_blocks - 1 } else none);
        }
    }
    try testing.expectEqual(7, filesystems);
}

test "numbers in two halves, and block counts in filesystem blocks" {
    const bytes = try hostile.image(gpa, "ext4");
    defer gpa.free(bytes);
    var sb: f.Super = undefined;
    sb.raw = bytes[1024..2048].*;
    try testing.expect(sb.get(u32, S.incompat) & f.Incompat.@"64bit" != 0);
    sb.set(u32, S.blocks_count_hi, 1);
    try testing.expectEqual((1 << 32) + 3072, (try f.Geometry.parse(&sb.raw)).blocks_count);
    sb.set(u32, S.blocks_count_hi, 1 << 16);
    try testing.expectError(error.BadBlocksCount, f.Geometry.parse(&sb.raw));
    sb.raw = bytes[1024..2048].*;
    var geo = try f.Geometry.parse(&sb.raw);

    // i_blocks counts sectors unless EXT4_HUGE_FILE_FL is set; i_file_acl_high is another
    // field on a filesystem made by the Hurd.
    var raw: [256]u8 = @splat(0);
    const n: f.Inode = .{ .ino = 12, .raw = &raw };
    n.set(u32, f.I.blocks_lo, 6);
    try testing.expectEqual(6, n.sectors(&geo));
    n.set(u32, f.I.flags, f.InodeFlags.huge_file);
    try testing.expectEqual(12, n.sectors(&geo));
    n.set(u32, f.I.file_acl_lo, 5);
    n.set(u16, f.I.file_acl_hi, 1);
    try testing.expectEqual((1 << 32) + 5, n.fileAcl(&geo));
    geo.hurd = true;
    try testing.expectEqual(5, n.fileAcl(&geo));
}

test "opening and reading: a wrong sum, an image cut short, a block that is not there" {
    const bytes = try hostile.image(gpa, "ext4");
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    bytes[1024 + S.mnt_count] ^= 1;
    try testing.expectError(error.BadSuperChecksum, zfsck.Fs.open(gpa, mem.device(), .{}));
    {
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{ .ignore_super_csum = true });
        defer fs.deinit();
        const buf = try fs.allocBlock();
        defer gpa.free(buf);
        for ([_]u64{ fs.geo.blocks_count, std.math.maxInt(u64) >> 10, std.math.maxInt(u64) }) |b| {
            try testing.expectError(error.Corrupt, fs.readBlock(b, buf));
            try testing.expectError(error.Corrupt, fs.writeBlock(b, buf));
        }
        var raw: [256]u8 = undefined;
        const n = try fs.readInode(2, &raw);
        n.set(u32, f.I.flags, f.InodeFlags.inline_data);
        try testing.expectError(error.Corrupt, fs.map(n, 0));
        for ([_]u32{ 0, fs.geo.inodes_count + 1, ones }) |ino| if (fs.readInode(ino, &raw)) |_| return error.TestUnexpectedResult else |_| {};
    }
    bytes[1024 + S.mnt_count] ^= 1;
    var short: zfsck.device.Mem = .{ .bytes = bytes[0 .. bytes.len - 1024] };
    try testing.expectError(error.Truncated, zfsck.Fs.open(gpa, short.device(), .{}));
    var fs: zfsck.Fs = try .open(gpa, short.device(), .{ .allow_truncated = true });
    fs.deinit();
    for ([_]usize{ 0, 1024, 2047 }) |len| {
        var tiny: zfsck.device.Mem = .{ .bytes = bytes[0..len] };
        try testing.expectError(error.BadMagic, zfsck.Fs.open(gpa, tiny.device(), .{}));
    }
    var stub: zfsck.device.Mem = .{ .bytes = bytes[0..2048] };
    try testing.expectError(error.Truncated, zfsck.Fs.open(gpa, stub.device(), .{ .allow_truncated = true }));
}
