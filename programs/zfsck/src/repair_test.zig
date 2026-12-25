//! Repairs that stop halfway. The model of a crash is the pessimistic one: of the sectors
//! written since the last flush, any subset may have reached the disk, in any order.

const std = @import("std");
const zfsck = @import("zfsck");
const hostile = @import("hostile.zig");
const repair = zfsck.repair;
const testing = std.testing;
const gpa = testing.allocator;
const sector = 512;

/// Two devices that share one power supply.
const Power = struct {
    /// Sector writes until the power fails.
    left: u64 = std.math.maxInt(u64),
    random: std.Random,
    writes: u64 = 0,
    disks: [2]*Disk = undefined,

    fn fail(p: *Power) void {
        for (p.disks) |d| d.lose();
    }
};

const Disk = struct {
    power: *Power,
    /// What survives a crash.
    durable: []u8,
    /// What a read returns.
    seen: []u8,
    pending: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,

    fn init(power: *Power, contents: []const u8) !Disk {
        const durable = try gpa.dupe(u8, contents);
        errdefer gpa.free(durable);
        return .{ .power = power, .durable = durable, .seen = try gpa.dupe(u8, contents) };
    }
    fn deinit(d: *Disk) void {
        gpa.free(d.durable);
        gpa.free(d.seen);
        d.pending.deinit(gpa);
    }
    fn device(d: *Disk) zfsck.Device {
        return .{ .ptr = d, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = d.seen.len };
    }
    fn keep(d: *Disk, s: u64) void {
        const a: usize = @intCast(s * sector);
        const b = @min(a + sector, d.seen.len);
        @memcpy(d.durable[a..b], d.seen[a..b]);
    }
    fn lose(d: *Disk) void {
        for (d.pending.keys()) |s| if (d.power.random.boolean()) d.keep(s);
        d.pending.clearRetainingCapacity();
    }
    fn read(ptr: *anyopaque, off: u64, buf: []u8) zfsck.device.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ptr));
        @memcpy(buf, d.seen[@intCast(off)..][0..buf.len]);
    }
    fn write(ptr: *anyopaque, off: u64, buf: []const u8) zfsck.device.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ptr));
        var s = off / sector;
        while (s * sector < off + buf.len) : (s += 1) {
            if (d.power.left == 0) {
                d.power.fail();
                return error.InputOutput;
            }
            d.power.left -= 1;
            d.power.writes += 1;
            const a = @max(s * sector, off);
            const b = @min((s + 1) * sector, off + buf.len);
            @memcpy(d.seen[@intCast(a)..@intCast(b)], buf[@intCast(a - off)..@intCast(b - off)]);
            try d.pending.put(gpa, s, {});
        }
    }
    fn flush(ptr: *anyopaque) zfsck.device.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ptr));
        for (d.pending.keys()) |s| d.keep(s);
        d.pending.clearRetainingCapacity();
    }
};

/// Check and repair in memory; the overlay holds the result.
fn mend(d: zfsck.Device, overlay: *zfsck.Overlay) !bool {
    overlay.* = .init(gpa, d);
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const res = zfsck.fsck.run(gpa, overlay, .{ .now = 1_800_000_000, .until_clean = true, .replay = true, .want_lost_found = true }, &log) catch return false;
    return res.clean;
}

fn crashes(comptime name: []const u8, seeds: u64) !u64 {
    const clean = try hostile.image(gpa, name);
    defer gpa.free(clean);
    var cuts: u64 = 0;
    for (0..seeds) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed +% 77_000);
        const r = prng.random();
        const bytes = try gpa.dupe(u8, clean);
        defer gpa.free(bytes);
        hostile.damage(r, bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
        var overlay: zfsck.Overlay = undefined;
        const fixable = try mend(mem.device(), &overlay);
        defer overlay.deinit();
        if (!fixable) continue;
        const pieces = try repair.plan(gpa, &overlay);
        defer gpa.free(pieces);
        if (pieces.len == 0) continue;
        const blank = try gpa.alloc(u8, @intCast(repair.storeSize(pieces.len)));
        defer gpa.free(blank);
        // Old bytes in the store must not matter.
        r.bytes(blank);

        // Once without a crash, to learn how many sector writes there are.
        var total: u64 = 0;
        for (0..9) |round| {
            var power: Power = .{ .random = r };
            var disk: Disk = try .init(&power, bytes);
            defer disk.deinit();
            var store: Disk = try .init(&power, blank);
            defer store.deinit();
            power.disks = .{ &disk, &store };
            if (round > 0) power.left = r.uintLessThan(u64, total);
            overlay.base = disk.device();
            defer overlay.base = mem.device();
            const done = repair.apply(&overlay, pieces, store.device());
            if (round == 0) {
                try done;
                total = power.writes;
                try expectSound(disk.durable);
                // And all of it comes back.
                power.left = std.math.maxInt(u64);
                _ = try repair.undo(disk.device(), store.device(), false);
                try testing.expectEqualSlices(u8, bytes, disk.durable);
                continue;
            }
            try testing.expectError(error.InputOutput, done);
            cuts += 1;
            // The machine restarts with what survived.
            var after: zfsck.device.Mem = .{ .bytes = try gpa.dupe(u8, disk.durable) };
            defer gpa.free(after.bytes);
            var saved: zfsck.device.Mem = .{ .bytes = store.durable, .read_only = true };
            // One way out: repair again from here.
            var second: zfsck.Overlay = undefined;
            const ok = try mend(after.device(), &second);
            defer second.deinit();
            try testing.expect(ok);
            // The other: go back.
            if (repair.undo(after.device(), saved.device(), false)) |_| {} else |e| switch (e) {
                error.NoUndo => {}, // cut before the undo store was complete
                else => return e,
            }
            try testing.expectEqualSlices(u8, bytes, after.bytes);
        }
    }
    return cuts;
}

fn expectSound(bytes: []u8) !void {
    var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    var overlay: zfsck.Overlay = undefined;
    try testing.expect(try mend(mem.device(), &overlay));
    defer overlay.deinit();
    const left = try overlay.changed(gpa);
    defer gpa.free(left);
    try testing.expectEqual(0, left.len);
}

test "power cuts anywhere in a repair: undo restores the original, or a new repair succeeds" {
    var cuts: u64 = 0;
    inline for (.{ "ext2", "ext3", "ext4" }) |name| cuts += try crashes(name, 7);
    try testing.expect(cuts > 80);
}

test "a power cut at every single write, with an undo store left over from another repair" {
    const bytes = try hostile.image(gpa, "ext2");
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    // Three changed blocks, and nothing in the superblock: it is still rewritten on the way.
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    for ([_]u64{ 700, 900, 901 }) |b| try overlay.device().write(b * 1024 + 10, "changed");
    const pieces = try repair.plan(gpa, &overlay);
    defer gpa.free(pieces);
    try testing.expectEqualSlices(u64, &.{ 1, 700, 900, 901 }, pieces);

    // A finished store for the same device whose contents would be wrong to restore.
    const stale = try gpa.alloc(u8, @intCast(repair.storeSize(pieces.len)));
    defer gpa.free(stale);
    {
        const other = try gpa.dupe(u8, bytes);
        defer gpa.free(other);
        @memset(other[700 * 1024 ..][0..1024], 0xEE);
        var disk: zfsck.device.Mem = .{ .bytes = other };
        var store: zfsck.device.Mem = .{ .bytes = stale };
        overlay.base = disk.device();
        defer overlay.base = mem.device();
        try repair.apply(&overlay, pieces, store.device());
    }

    var prng: std.Random.DefaultPrng = .init(3);
    var cut: u64 = 0;
    while (true) : (cut += 1) {
        var finished = true;
        for (0..4) |_| {
            var power: Power = .{ .random = prng.random(), .left = cut };
            var disk: Disk = try .init(&power, bytes);
            defer disk.deinit();
            var store: Disk = try .init(&power, stale);
            defer store.deinit();
            power.disks = .{ &disk, &store };
            overlay.base = disk.device();
            defer overlay.base = mem.device();
            repair.apply(&overlay, pieces, store.device()) catch {
                finished = false;
            };
            var after: zfsck.device.Mem = .{ .bytes = disk.durable };
            var saved: zfsck.device.Mem = .{ .bytes = store.durable, .read_only = true };
            if (repair.undo(after.device(), saved.device(), false)) |_| {} else |e| switch (e) {
                error.NoUndo => {},
                // Cut before the old store was even wiped: it still describes the other
                // repair, and is refused because the device does not match it.
                error.DeviceChanged => try testing.expect(cut < 2),
                else => return e,
            }
            if (!std.mem.eql(u8, bytes, after.bytes)) return error.NotRestored;
        }
        if (finished) break;
    }
    try testing.expect(cut > 20);
}

test "a power cut while a replayed journal is written loses no transaction" {
    inline for (.{ "journal_plain", "journal_v3" }) |name| {
        const bytes = try hostile.inflate(gpa, @embedFile("testdata/" ++ name ++ ".img.gz"));
        defer gpa.free(bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
        var overlay: zfsck.Overlay = undefined;
        try testing.expect(try mend(mem.device(), &overlay));
        defer overlay.deinit();
        const pieces = try repair.plan(gpa, &overlay);
        defer gpa.free(pieces);
        const blank = try gpa.alloc(u8, @intCast(repair.storeSize(pieces.len)));
        defer gpa.free(blank);
        @memset(blank, 0);
        var prng: std.Random.DefaultPrng = .init(11);
        for (0..400) |round| {
            var power: Power = .{ .random = prng.random(), .left = pieces.len * 2 + round % (pieces.len * 3) };
            var disk: Disk = try .init(&power, bytes);
            defer disk.deinit();
            var store: Disk = try .init(&power, blank);
            defer store.deinit();
            power.disks = .{ &disk, &store };
            overlay.base = disk.device();
            defer overlay.base = mem.device();
            repair.apply(&overlay, pieces, store.device()) catch {};
            var after: zfsck.device.Mem = .{ .bytes = disk.durable, .read_only = true };
            var second: zfsck.Overlay = undefined;
            try testing.expect(try mend(after.device(), &second));
            defer second.deinit();
            var lines = std.mem.tokenizeAny(u8, @embedFile("testdata/" ++ name ++ ".blocks"), " \n");
            while (lines.next()) |number| {
                var data: [1024]u8 = undefined;
                try second.device().read(try std.fmt.parseInt(u64, number, 10) * 1024, &data);
                var sum: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(&data, &sum, .{});
                try testing.expectEqualStrings(lines.next().?, &std.fmt.bytesToHex(sum, .lower));
            }
        }
    }
}

fn listing(d: zfsck.Device) ![]u8 {
    var fs: zfsck.Fs = try .open(gpa, d, .{});
    defer fs.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try zfsck.list.tree(gpa, &fs, .{ .digest = true }, &out.writer);
    return out.toOwnedSlice();
}

test "a power cut while fast commits are written: taken back and repaired again, all is there" {
    // They are not replayed block by block, so half of the outcome is no basis to start from.
    const bytes = try hostile.image(gpa, "journal_fast");
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    var overlay: zfsck.Overlay = undefined;
    try testing.expect(try mend(mem.device(), &overlay));
    defer overlay.deinit();
    const want = try listing(overlay.device());
    defer gpa.free(want);
    const pieces = try repair.plan(gpa, &overlay);
    defer gpa.free(pieces);
    const blank = try gpa.alloc(u8, @intCast(repair.storeSize(pieces.len)));
    defer gpa.free(blank);
    @memset(blank, 0);
    var prng: std.Random.DefaultPrng = .init(12);
    var taken_back: usize = 0;
    for (0..60) |round| {
        var power: Power = .{ .random = prng.random(), .left = pieces.len + round * pieces.len / 15 };
        var disk: Disk = try .init(&power, bytes);
        defer disk.deinit();
        var store: Disk = try .init(&power, blank);
        defer store.deinit();
        power.disks = .{ &disk, &store };
        overlay.base = disk.device();
        defer overlay.base = mem.device();
        repair.apply(&overlay, pieces, store.device()) catch {};
        var after: zfsck.device.Mem = .{ .bytes = disk.durable };
        var saved: zfsck.device.Mem = .{ .bytes = store.durable, .read_only = true };
        if (repair.undo(after.device(), saved.device(), false)) |_| {
            taken_back += 1;
        } else |e| switch (e) {
            error.NoUndo, error.CorruptUndo => {}, // not written to yet
            else => return e,
        }
        try testing.expectEqualSlices(u8, bytes, disk.durable);
        var second: zfsck.Overlay = undefined;
        try testing.expect(try mend(after.device(), &second));
        defer second.deinit();
        const have = try listing(second.device());
        defer gpa.free(have);
        try testing.expectEqualStrings(want, have);
    }
    try testing.expect(taken_back > 20);
}

test "undo refuses what it does not match" {
    const bytes = try hostile.image(gpa, "ext2");
    defer gpa.free(bytes);
    bytes[1024 + 0x10] ^= 1; // the free inode count
    const damaged = try gpa.dupe(u8, bytes);
    defer gpa.free(damaged);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var overlay: zfsck.Overlay = undefined;
    try testing.expect(try mend(mem.device(), &overlay));
    defer overlay.deinit();
    // Also change a data block, so that the store has a piece besides the superblock.
    try overlay.device().write(500 * 1024, "changed");
    const pieces = try repair.plan(gpa, &overlay);
    defer gpa.free(pieces);
    const store = try gpa.alloc(u8, @intCast(repair.storeSize(pieces.len)));
    defer gpa.free(store);
    var saved: zfsck.device.Mem = .{ .bytes = store };
    try repair.apply(&overlay, pieces, saved.device());

    store[2000] ^= 1;
    try testing.expectError(error.CorruptUndo, repair.undo(mem.device(), saved.device(), true));
    store[2000] ^= 1;
    store[17] ^= 1;
    try testing.expectError(error.NoUndo, repair.undo(mem.device(), saved.device(), true));
    store[17] ^= 1;
    var short: zfsck.device.Mem = .{ .bytes = bytes[0 .. bytes.len - 1024] };
    try testing.expectError(error.WrongDevice, repair.undo(short.device(), saved.device(), true));
    bytes[500 * 1024] ^= 0x55; // written to since the repair
    try testing.expectError(error.DeviceChanged, repair.undo(mem.device(), saved.device(), false));
    _ = try repair.undo(mem.device(), saved.device(), true);
    try testing.expectEqualSlices(u8, damaged, bytes);
}

test "a hostile undo store never writes outside the device or crashes" {
    const bytes = try hostile.image(gpa, "ext2");
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    for ([_]u64{ 700, 900 }) |b| try overlay.device().write(b * 1024, "changed");
    const pieces = try repair.plan(gpa, &overlay);
    defer gpa.free(pieces);
    const good = try gpa.alloc(u8, @intCast(repair.storeSize(pieces.len)));
    defer gpa.free(good);
    const target = try gpa.dupe(u8, bytes);
    defer gpa.free(target);
    var disk: zfsck.device.Mem = .{ .bytes = target };
    var store: zfsck.device.Mem = .{ .bytes = good };
    {
        overlay.base = disk.device();
        defer overlay.base = mem.device();
        try repair.apply(&overlay, pieces, store.device());
    }
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    const bad = try gpa.alloc(u8, good.len);
    defer gpa.free(bad);
    var believed: u32 = 0;
    for (0..3000) |_| {
        @memcpy(bad, good);
        // Header fields and record numbers, with the header's own checksum made right again
        // so that the checks behind it are reached.
        for (0..r.uintLessThan(usize, 3) + 1) |_| {
            const at = if (r.boolean()) r.uintLessThan(usize, 40) else 1024 + r.uintLessThan(usize, 3) * 1048 + r.uintLessThan(usize, 24);
            bad[at] = r.int(u8);
        }
        if (r.boolean()) {
            std.mem.writeInt(u32, bad[32..36], zfsck.crc.crc32c(~@as(u32, 0), bad[1024..]), .little);
            std.mem.writeInt(u32, bad[36..40], zfsck.crc.crc32c(~@as(u32, 0), bad[0..36]), .little);
        }
        const short = bad[0 .. bad.len - if (r.uintLessThan(u8, 4) == 0) r.uintLessThan(usize, bad.len) else 0];
        var hostile_store: zfsck.device.Mem = .{ .bytes = short, .read_only = true };
        if (repair.undo(disk.device(), hostile_store.device(), r.boolean())) |_| {
            believed += 1;
        } else |_| {}
    }
    try testing.expect(believed > 0 and believed < 3000);
}
