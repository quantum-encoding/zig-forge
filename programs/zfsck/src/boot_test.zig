//! A root repaired with nothing but itself, and the power failing meanwhile.

const std = @import("std");
const zfsck = @import("zfsck");
const hostile = @import("hostile.zig");
const power_model = @import("power.zig");
const boot = zfsck.boot;
const device = zfsck.device;
const Cached = device.Cached;
const testing = std.testing;
const gpa = testing.allocator;
const S = zfsck.format.S;

const now = 1_800_000_000;
const names = .{ "ext2", "ext3", "ext4", "ext4_plain", "journal_fast", "quota" };

fn runOn(d: zfsck.Device, opt: boot.Options) !boot.Report {
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    return boot.run(gpa, d, opt, &log);
}

fn listing(d: zfsck.Device) ![]u8 {
    var fs: zfsck.Fs = try .open(gpa, d, .{});
    defer fs.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try zfsck.list.tree(gpa, &fs, .{ .digest = true }, &out.writer);
    return out.toOwnedSlice();
}

/// What the other program's way, with the undo store elsewhere, makes of it.
fn repairedListing(bytes: []const u8) ![]u8 {
    var mem: zfsck.device.Mem = .{ .bytes = @constCast(bytes), .read_only = true };
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const res = try zfsck.fsck.run(gpa, &overlay, .{ .now = now, .until_clean = true, .replay = true, .free_past_end = true }, &log);
    try testing.expect(res.clean);
    return listing(overlay.device());
}

/// As a system leaves it that stopped: not unmounted, counts and maps behind.
fn stopped(bytes: []u8) !void {
    const d = blk: {
        var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        break :blk fs.desc(0).blockBitmap() * fs.geo.block_size;
    };
    // Free to the map although in use, and the other way round.
    bytes[@intCast(d)] ^= 0x10;
    bytes[@intCast(d + 100)] ^= 0x81;
    var sb: zfsck.format.Super = .{ .raw = bytes[1024..2048].* };
    sb.set(u16, S.state, sb.get(u16, S.state) & ~zfsck.format.state_valid);
    sb.raw[0x10] ^= 7; // free inodes
    if (!sb.checksumOk()) sb.seal();
    bytes[1024..2048].* = sb.raw;
}

test "after a stop it repairs what loses nothing, keeps every file, and is then clean" {
    inline for (names) |name| {
        const bytes = try hostile.image(gpa, name);
        defer gpa.free(bytes);
        try stopped(bytes);
        const want = try repairedListing(bytes);
        defer gpa.free(want);
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        const before = try gpa.dupe(u8, bytes);
        defer gpa.free(before);
        const looked = try runOn(mem.device(), .{ .now = now, .look_only = true });
        const first = try runOn(mem.device(), .{ .now = now });
        errdefer std.debug.print("{s}: {any} {any}\n", .{ name, looked, first });
        try testing.expectEqual(.would_repair, looked.outcome);
        try testing.expectEqual(.repaired, first.outcome);
        try testing.expect(first.written != 0 and !first.restored and first.checked);
        const have = try listing(mem.device());
        defer gpa.free(have);
        try testing.expectEqualStrings(want, have);
        const after = try gpa.dupe(u8, bytes);
        defer gpa.free(after);
        const second = try runOn(mem.device(), .{ .now = now });
        try testing.expectEqual(boot.Report{ .outcome = .clean }, second);
        const third = try runOn(mem.device(), .{ .now = now, .always = true });
        try testing.expectEqual(boot.Report{ .outcome = .clean, .checked = true }, third);
        try testing.expectEqualSlices(u8, after, bytes);
    }
}

test "looking writes nothing" {
    const bytes = try hostile.image(gpa, "ext4");
    defer gpa.free(bytes);
    try stopped(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    try testing.expectEqual(.would_repair, (try runOn(mem.device(), .{ .look_only = true })).outcome);
}

test "what would lose something waits for a yes" {
    const bytes = try hostile.image(gpa, "ext2");
    defer gpa.free(bytes);
    try stopped(bytes);
    // The root directory's second entry, '..', no longer says '..'.
    {
        var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        var buf: [1024]u8 = undefined;
        const ino = try fs.readInode(2, &buf);
        const at = std.mem.readInt(u32, ino.raw[0x28..0x2C], .little) * fs.geo.block_size;
        bytes[at + 12 + 8] = 0;
    }
    const before = try gpa.dupe(u8, bytes);
    defer gpa.free(before);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    try testing.expectEqual(.ask, (try runOn(mem.device(), .{ .now = now })).outcome);
    try testing.expectEqualSlices(u8, before, bytes);
    try testing.expectEqual(.repaired, (try runOn(mem.device(), .{ .now = now, .everything = true })).outcome);
}

test "a first sector that somebody else uses is left alone" {
    const bytes = try hostile.image(gpa, "ext3");
    defer gpa.free(bytes);
    try stopped(bytes);
    bytes[510] = 0x55;
    const before = try gpa.dupe(u8, bytes);
    defer gpa.free(before);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    try testing.expectEqual(.first_sector, (try runOn(mem.device(), .{ .now = now })).outcome);
    try testing.expectEqualSlices(u8, before, bytes);
}

test "a disk that keeps needing the same repair is given up, for a while" {
    const bytes = try hostile.image(gpa, "ext4");
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    for (0..5) |i| {
        try stopped(bytes);
        const r = try runOn(mem.device(), .{ .now = now + 60 * @as(u32, @intCast(i)) });
        try testing.expectEqual(if (i < 3) boot.Outcome.repaired else .again, r.outcome);
        if (i >= 3) try stopped(bytes); // the same bits back
    }
    try stopped(bytes);
    try testing.expectEqual(.repaired, (try runOn(mem.device(), .{ .now = now + 3600 })).outcome);
}

/// Between the first and the last change to the filesystem the superblock says that it has
/// errors; all that time the mark has to be there, or nobody would take the repair back.
fn expectMarked(bytes: []u8) !void {
    var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    if (bytes[1024 + S.state] & zfsck.format.state_error != 0) try testing.expect(try boot.halfRepaired(mem.device()));
}

/// Repair with cuts until one gets through; every state in between must lead there.
fn cutAndGoOn(random: std.Random, start: []const u8, want: []const u8, first_cut: u64, total: u64) !struct { cuts: u32, restored: u32 } {
    const bytes = try gpa.dupe(u8, start);
    defer gpa.free(bytes);
    var cuts: u32 = 0;
    var restored: u32 = 0;
    var left = first_cut;
    while (true) {
        var power: power_model.Power = .{ .random = random, .left = left };
        var disk: power_model.Disk = try .init(&power, bytes);
        defer disk.deinit();
        power.disks = .{ &disk, &disk };
        const done = runOn(disk.device(), .{ .now = now });
        @memcpy(bytes, disk.durable);
        if (done) |r| {
            if (r.restored) restored += 1;
            if (r.outcome == .repaired) try testing.expect(r.written != 0);
            if (!r.outcome.sound()) {
                std.debug.print("{any}\n", .{r});
                return error.TestUnexpectedResult;
            }
            break;
        } else |e| if (e != error.InputOutput) return e;
        cuts += 1;
        try expectMarked(bytes);
        // The next one may be cut short, too, while it takes the first one back.
        left = if (cuts < 4) random.uintLessThan(u64, 2 * total) else std.math.maxInt(u64);
    }
    var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    const have = try listing(mem.device());
    defer gpa.free(have);
    try testing.expectEqualStrings(want, have);
    try testing.expectEqual(.clean, (try runOn(mem.device(), .{ .now = now, .always = true })).outcome);
    return .{ .cuts = cuts, .restored = restored };
}

test "the power fails during the repair, and during the one after it" {
    var prng: std.Random.DefaultPrng = .init(21);
    const r = prng.random();
    var restored: u32 = 0;
    inline for (names) |name| {
        const bytes = try hostile.image(gpa, name);
        defer gpa.free(bytes);
        try stopped(bytes);
        const want = try repairedListing(bytes);
        defer gpa.free(want);
        var power: power_model.Power = .{ .random = r };
        const total = blk: {
            var disk: power_model.Disk = try .init(&power, bytes);
            defer disk.deinit();
            power.disks = .{ &disk, &disk };
            _ = try runOn(disk.device(), .{ .now = now, .everything = true });
            break :blk power.writes;
        };
        for (0..24) |i| restored += (try cutAndGoOn(r, bytes, want, i * total / 24, total)).restored;
    }
    try testing.expect(restored > 20);
}

test "undo blocks were free, before and after" {
    // Every byte that a file or the filesystem has is the same with the store on the device as
    // with the store elsewhere; what else differs was free.
    var prng: std.Random.DefaultPrng = .init(22);
    inline for (names) |name| for (0..4) |_| {
        const bytes = try hostile.image(gpa, name);
        defer gpa.free(bytes);
        hostile.damage(prng.random(), bytes);
        @memset(bytes[0..512], 0);
        const want = repairedListing(bytes) catch continue;
        defer gpa.free(want);
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        const res = try runOn(mem.device(), .{ .now = now, .everything = true, .always = true });
        if (res.outcome == .no_room) continue;
        try testing.expect(res.outcome.sound());
        const have = try listing(mem.device());
        defer gpa.free(have);
        try testing.expectEqualStrings(want, have);
    };
}

test "a hostile mark is refused or harmless" {
    var prng: std.Random.DefaultPrng = .init(23);
    const r = prng.random();
    const clean = try hostile.image(gpa, "ext4");
    defer gpa.free(clean);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    for (0..300) |_| {
        @memcpy(bytes, clean);
        try stopped(bytes);
        var raw: [512]u8 = @splat(0);
        raw[0..8].* = "ZFSCKBT1".*;
        raw[8] = r.uintLessThan(u8, 4);
        raw[12] = r.uintLessThan(u8, 45);
        std.mem.writeInt(u64, raw[24..32], bytes.len, .little);
        for (0..39) |i| {
            std.mem.writeInt(u64, raw[40 + 12 * i ..][0..8], if (r.uintLessThan(u8, 9) == 0) r.int(u64) else r.uintLessThan(u64, bytes.len / 1024), .little);
            std.mem.writeInt(u32, raw[48 + 12 * i ..][0..4], if (r.uintLessThan(u8, 9) == 0) r.int(u32) else r.uintLessThan(u32, 50), .little);
        }
        if (r.uintLessThan(u8, 9) != 0) std.mem.writeInt(u32, raw[508..], zfsck.crc.crc32c(~@as(u32, 0), raw[0..508]), .little);
        bytes[0..512].* = raw;
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        const res = runOn(mem.device(), .{ .now = now }) catch |e| switch (e) {
            error.CorruptUndo, error.DeviceChanged, error.WrongDevice => continue,
            else => return e,
        };
        errdefer std.debug.print("{any}\n", .{res});
        try testing.expect(res.outcome.sound() or res.outcome == .first_sector);
    }
}

const Zeros = struct {
    fn read(_: *anyopaque, _: u64, buf: []u8) zfsck.device.Error!void {
        @memset(buf, 'z');
    }
};

/// A new filesystem with one file of `size` bytes, not unmounted and its counts wrong.
fn made(version: zfsck.mkfs.Version, block_size: u32, size: u64) ![]u8 {
    const out = try gpa.alloc(u8, 16 << 20);
    errdefer gpa.free(out);
    @memset(out, 0);
    var mem: zfsck.device.Mem = .{ .bytes = out };
    var nothing: u8 = 0;
    var files = [_]zfsck.mkfs.Node{.{
        .name = "f",
        .mode = zfsck.format.Mode.reg | 0o644,
        .mtime = .{ .sec = 1_600_000_000 },
        .size = size,
        .content = .{ .ptr = &nothing, .readFn = Zeros.read },
    }};
    var root: zfsck.mkfs.Node = .{ .mode = zfsck.format.Mode.dir | 0o755, .mtime = .{ .sec = 1_600_000_000 }, .children = &files };
    _ = try zfsck.mkfs.make(gpa, mem.device(), .{
        .version = version,
        .block_size = block_size,
        .journal = version != .ext2,
        .uuid = @splat(7),
        .hash_seed = @splat(9),
        .time = 1_700_000_000,
        .zeroed = true,
    }, &root);
    try stopped(out);
    return out;
}

test "a log that holds the first block does not carry the first sector away" {
    // Above 1 KiB the superblock's block begins with the sectors that are not the filesystem's.
    const bytes = try made(.ext3, 4096, 5000);
    defer gpa.free(bytes);
    {
        var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        var raw: [256]u8 = undefined;
        const n = try fs.readInode(8, &raw);
        var at: [4]usize = undefined;
        for (&at, 0..) |*a, i| a.* = @intCast((try fs.map(n, @intCast(i))).pblk.? * 4096);
        const big = std.builtin.Endian.big;
        const head = struct {
            fn put(b: []u8, kind: u32, seq: u32) void {
                std.mem.writeInt(u32, b[0..4], 0xC03B3998, big);
                std.mem.writeInt(u32, b[4..8], kind, big);
                std.mem.writeInt(u32, b[8..12], seq, big);
            }
        };
        const seq = std.mem.readInt(u32, bytes[at[0] + 0x18 ..][0..4], big);
        std.mem.writeInt(u32, bytes[at[0] + 0x1C ..][0..4], 1, big); // the log starts here
        @memset(bytes[at[1]..][0..4096], 0);
        head.put(bytes[at[1]..], 1, seq);
        std.mem.writeInt(u32, bytes[at[1] + 12 + 4 ..][0..4], 8, big); // block 0, the last tag
        @memcpy(bytes[at[2]..][0..4096], bytes[0..4096]);
        bytes[at[2] + 1024 + S.volume_name] = 'L';
        bytes[at[2] + 1024 + S.incompat] |= zfsck.format.Incompat.recover;
        @memset(bytes[at[3]..][0..4096], 0);
        head.put(bytes[at[3]..], 2, seq);
        bytes[1024 + S.incompat] |= zfsck.format.Incompat.recover;
    }
    const start = try gpa.dupe(u8, bytes);
    defer gpa.free(start);
    {
        // The mark of an earlier repair: the log's copy, from before it, has none.
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        try testing.expectEqual(.repaired, (try runOn(mem.device(), .{ .now = now - 5000 })).outcome);
        @memcpy(start[0..512], bytes[0..512]);
    }
    var prng: std.Random.DefaultPrng = .init(24);
    for (0..60) |cut| {
        @memcpy(bytes, start);
        var power: power_model.Power = .{ .random = prng.random(), .left = cut };
        var disk: power_model.Disk = try .init(&power, bytes);
        defer disk.deinit();
        power.disks = .{ &disk, &disk };
        _ = runOn(disk.device(), .{ .now = now }) catch {};
        try expectMarked(disk.durable);
        var mem: zfsck.device.Mem = .{ .bytes = disk.durable };
        const r = try runOn(mem.device(), .{ .now = now });
        try testing.expect(r.outcome.sound());
        try testing.expectEqual('L', disk.durable[1024 + S.volume_name]);
        try testing.expect(std.mem.eql(u8, disk.durable[0..8], "ZFSCKBT1"));
        try testing.expect(!try boot.halfRepaired(mem.device()));
    }
}

test "no room for the undo store: left as it is" {
    var size: u64 = 15 << 20;
    const bytes = while (true) : (size += 1024) {
        const next = made(.ext2, 1024, size + 1024) catch |e| switch (e) {
            error.NoSpace => break try made(.ext2, 1024, size),
            else => return e,
        };
        gpa.free(next);
    };
    defer gpa.free(bytes);
    const before = try gpa.dupe(u8, bytes);
    defer gpa.free(before);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    try testing.expectEqual(.no_room, (try runOn(mem.device(), .{ .now = now })).outcome);
    try testing.expectEqualSlices(u8, before, bytes);
}

test "a mark with a wrong checksum is somebody else's sector" {
    const bytes = try hostile.image(gpa, "ext4");
    defer gpa.free(bytes);
    try stopped(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    try testing.expectEqual(.repaired, (try runOn(mem.device(), .{ .now = now })).outcome);
    try stopped(bytes);
    bytes[8] = 1; // done becomes half
    try testing.expectEqual(.first_sector, (try runOn(mem.device(), .{ .now = now })).outcome);
}

test "marked by another machine, it is not touched" {
    const bytes = try hostile.image(gpa, "ext4");
    defer gpa.free(bytes);
    try stopped(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var sb: zfsck.format.Super = .{ .raw = bytes[1024..2048].* };
    sb.set(u32, S.incompat, sb.get(u32, S.incompat) | zfsck.format.Incompat.mmp);
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    const block = fs.geo.blocks_count - 1;
    sb.set(u64, S.mmp_block, block);
    var raw: [1024]u8 = undefined;
    zfsck.mmp.reset(&fs.geo, &sb, now, &raw);
    std.mem.writeInt(u32, raw[4..8], 77, .little); // counting
    std.mem.writeInt(u32, raw[0x3FC..], zfsck.crc.crc32c(sb.csumSeed(), raw[0..0x3FC]), .little);
    @memcpy(bytes[@intCast(block * fs.geo.block_size)..][0..1024], &raw);
    sb.seal();
    bytes[1024..2048].* = sb.raw;
    try testing.expectEqual(.in_use, (try runOn(mem.device(), .{ .now = now })).outcome);
}

test "cut short, then repaired by somebody who does not know the mark" {
    var prng: std.Random.DefaultPrng = .init(25);
    const start = try hostile.image(gpa, "ext4");
    defer gpa.free(start);
    try stopped(start);
    const want = try repairedListing(start);
    defer gpa.free(want);
    for (0..80) |cut| {
        var power: power_model.Power = .{ .random = prng.random(), .left = cut };
        var disk: power_model.Disk = try .init(&power, start);
        defer disk.deinit();
        power.disks = .{ &disk, &disk };
        _ = runOn(disk.device(), .{ .now = now }) catch {};
        var mem: zfsck.device.Mem = .{ .bytes = disk.durable };
        if (!try boot.halfRepaired(mem.device())) continue;
        // Another checker, which also writes to a file's block.
        {
            var overlay: zfsck.Overlay = .init(gpa, mem.device());
            defer overlay.deinit();
            var log: zfsck.problem.Log = .{ .gpa = gpa };
            defer log.deinit();
            _ = try zfsck.fsck.run(gpa, &overlay, .{ .now = now + 5, .until_clean = true, .replay = true }, &log);
            var it = overlay.pieces.iterator();
            while (it.next()) |e| if (e.key_ptr.* != 0) try mem.device().write(e.key_ptr.* * 1024, e.value_ptr.*);
        }
        const r = runOn(mem.device(), .{ .now = now }) catch |e| blk: {
            if (e != error.DeviceChanged and e != error.CorruptUndo) return e;
            // Whoever says yes gets out of it.
            break :blk try runOn(mem.device(), .{ .now = now, .everything = true });
        };
        try testing.expect(r.outcome.sound() and r.checked);
        try testing.expect(!try boot.halfRepaired(mem.device()));
        const have = try listing(mem.device());
        defer gpa.free(have);
        try testing.expectEqualStrings(want, have);
    }
}

test "marked half repaired, it is not taken for clean because its superblock says so" {
    const bytes = try hostile.image(gpa, "ext4");
    defer gpa.free(bytes);
    try stopped(bytes);
    var prng: std.Random.DefaultPrng = .init(26);
    var power: power_model.Power = .{ .random = prng.random() };
    {
        var disk: power_model.Disk = try .init(&power, bytes);
        defer disk.deinit();
        power.disks = .{ &disk, &disk };
        _ = try runOn(disk.device(), .{ .now = now });
    }
    var disk: power_model.Disk = try .init(&power, bytes);
    defer disk.deinit();
    power.disks = .{ &disk, &disk };
    power.left = power.writes - 1; // all but the mark
    try testing.expectError(error.InputOutput, runOn(disk.device(), .{ .now = now }));
    try testing.expectEqual(1, disk.durable[1024 + S.state]);
    var mem: zfsck.device.Mem = .{ .bytes = disk.durable };
    try testing.expectEqual(.would_repair, (try runOn(mem.device(), .{ .now = now, .look_only = true })).outcome);
    const r = try runOn(mem.device(), .{ .now = now });
    try testing.expect(r.outcome == .repaired and r.restored);
}

test "the undo store keeps away from what was in use before the repair" {
    const bytes = try hostile.image(gpa, "ext4");
    defer gpa.free(bytes);
    try stopped(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var free: std.ArrayList(usize) = .empty;
    defer free.deinit(gpa);
    {
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        const map: usize = @intCast(fs.desc(0).blockBitmap() * fs.geo.block_size);
        const end: usize = @intCast(@min(fs.geo.blocks_per_group, fs.geo.blocks_count - fs.geo.first_data_block));
        // In use to the map, all but the last blocks, though nobody has them.
        for (0..end - 40) |i| if (bytes[map + i / 8] >> @intCast(i % 8) & 1 == 0) {
            bytes[map + i / 8] |= @as(u8, 1) << @intCast(i % 8);
            // That one is a file's.
            if (i != 4) try free.append(gpa, (i + fs.geo.first_data_block) * fs.geo.block_size);
        };
    }
    try testing.expect(free.items.len > 1000);
    const before = try gpa.dupe(u8, bytes);
    defer gpa.free(before);
    try testing.expectEqual(.repaired, (try runOn(mem.device(), .{ .now = now })).outcome);
    for (free.items) |at| try testing.expectEqualSlices(u8, before[at..][0..1024], bytes[at..][0..1024]);
}

test "a store left over from the last repair does not speak for this one" {
    const start = try hostile.image(gpa, "ext4");
    defer gpa.free(start);
    try stopped(start);
    {
        var mem: zfsck.device.Mem = .{ .bytes = start };
        try testing.expectEqual(.repaired, (try runOn(mem.device(), .{ .now = now })).outcome);
        // The same bits again, and one more: what the old store has is not what there was.
        try stopped(start);
        var sb: zfsck.format.Super = .{ .raw = start[1024..2048].* };
        sb.set(u16, S.mnt_count, 77);
        sb.seal();
        start[1024..2048].* = sb.raw;
    }
    var prng: std.Random.DefaultPrng = .init(27);
    for (0..40) |cut| for (0..3) |_| {
        var power: power_model.Power = .{ .random = prng.random(), .left = cut };
        var disk: power_model.Disk = try .init(&power, start);
        defer disk.deinit();
        power.disks = .{ &disk, &disk };
        _ = runOn(disk.device(), .{ .now = now }) catch {
            var mem: zfsck.device.Mem = .{ .bytes = disk.durable };
            if (try boot.takeBack(mem.device(), false) == null) continue;
            try testing.expectEqualSlices(u8, start[1024..2048], disk.durable[1024..2048]);
        };
    };
}

test "a cached device answers like the device" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    const truth = try gpa.alloc(u8, 10 * Cached.segment + 777);
    defer gpa.free(truth);
    r.bytes(truth);
    // One sector of it cannot be read.
    const Bad = struct {
        mem: device.Mem,
        const from = 3 * Cached.segment + 1024;
        fn dev(b: *@This()) device.Device {
            return .{ .ptr = b, .vtable = &.{ .read = readIt, .write = writeIt, .flush = flushIt }, .size = b.mem.bytes.len };
        }
        fn readIt(ptr: *anyopaque, off: u64, buf: []u8) device.Error!void {
            const b: *@This() = @ptrCast(@alignCast(ptr));
            if (off < from + 512 and off + buf.len > from) return error.InputOutput;
            return b.mem.device().read(off, buf);
        }
        fn writeIt(ptr: *anyopaque, off: u64, buf: []const u8) device.Error!void {
            const b: *@This() = @ptrCast(@alignCast(ptr));
            return b.mem.device().write(off, buf);
        }
        fn flushIt(_: *anyopaque) device.Error!void {}
    };
    var bad: Bad = .{ .mem = .{ .bytes = try gpa.dupe(u8, truth) } };
    defer gpa.free(bad.mem.bytes);
    const slots = try gpa.alloc(Cached.Slot, 3);
    defer gpa.free(slots);
    for (slots) |*s| s.holds = 0;
    var cached: Cached = .{ .base = bad.dev(), .slots = slots };
    const d = cached.device();
    var a: [2 * Cached.segment]u8 = undefined;
    for (0..20_000) |_| {
        const len = r.uintLessThan(usize, if (r.uintLessThan(u8, 50) == 0) a.len else 3000);
        const off = r.uintAtMost(usize, truth.len - len);
        if (r.uintLessThan(u8, 4) == 0) {
            r.bytes(a[0..len]);
            try d.write(off, a[0..len]);
            @memcpy(truth[off..][0..len], a[0..len]);
        } else if (d.read(off, a[0..len])) |_| {
            try testing.expectEqualSlices(u8, truth[off..][0..len], a[0..len]);
        } else |e| {
            try testing.expectEqual(error.InputOutput, e);
            try testing.expect(off < Bad.from + 512 and off + len > Bad.from);
        }
    }
}

test "a device of whole sectors takes any read and write, and sees only whole ones" {
    const Strict = struct {
        mem: device.Mem,
        fn dev(b: *@This()) device.Device {
            return .{ .ptr = b, .vtable = &.{ .read = readIt, .write = writeIt, .flush = flushIt }, .size = b.mem.bytes.len };
        }
        fn readIt(ptr: *anyopaque, off: u64, buf: []u8) device.Error!void {
            const b: *@This() = @ptrCast(@alignCast(ptr));
            if (off % 512 != 0 or buf.len % 512 != 0) return error.InputOutput;
            return b.mem.device().read(off, buf);
        }
        fn writeIt(ptr: *anyopaque, off: u64, buf: []const u8) device.Error!void {
            const b: *@This() = @ptrCast(@alignCast(ptr));
            if (off % 512 != 0 or buf.len % 512 != 0) return error.InputOutput;
            return b.mem.device().write(off, buf);
        }
        fn flushIt(_: *anyopaque) device.Error!void {}
    };
    var prng: std.Random.DefaultPrng = .init(2);
    const r = prng.random();
    const truth = try gpa.alloc(u8, 40 * 512);
    defer gpa.free(truth);
    r.bytes(truth);
    var strict: Strict = .{ .mem = .{ .bytes = try gpa.dupe(u8, truth) } };
    defer gpa.free(strict.mem.bytes);
    var sectors: device.Sectors = .{ .base = strict.dev() };
    const d = sectors.device();
    var a: [4000]u8 = undefined;
    for (0..20_000) |_| {
        const len = r.uintAtMost(usize, a.len);
        const off = r.uintAtMost(usize, truth.len - len);
        if (r.boolean()) {
            r.bytes(a[0..len]);
            try d.write(off, a[0..len]);
            @memcpy(truth[off..][0..len], a[0..len]);
        } else {
            try d.read(off, a[0..len]);
            try testing.expectEqualSlices(u8, truth[off..][0..len], a[0..len]);
        }
    }
    try testing.expectEqualSlices(u8, truth, strict.mem.bytes);
}
