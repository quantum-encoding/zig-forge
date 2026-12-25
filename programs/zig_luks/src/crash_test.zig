//! Cut the power at every step of every header update. Unsynced writes then reach the disk in
//! any combination of 512-byte sectors, the way a drive with a write cache loses them.
const std = @import("std");
const luks = @import("zig_luks");
const support = @import("testing_support.zig");
const testing = std.testing;
const gpa = testing.allocator;

const context: luks.Context = .{ .gpa = gpa };

/// Performs writes in memory and records them, to be replayed up to any point.
const RecordingDisk = struct {
    image: []u8,
    log: std.ArrayList(Op) = .empty,
    /// Fail every write and sync after this many.
    steps_left: usize = std.math.maxInt(usize),

    /// Null bytes: a sync.
    const Op = struct { offset: usize = 0, bytes: ?[]u8 = null };

    fn deinit(d: *RecordingDisk) void {
        for (d.log.items) |op| if (op.bytes) |b| gpa.free(b);
        d.log.deinit(gpa);
        gpa.free(d.image);
    }
    fn storage(d: *RecordingDisk) luks.Storage {
        return .{ .ptr = d, .vtable = &.{ .read = read, .write = write, .sync = sync, .size = size } };
    }
    fn step(d: *RecordingDisk) luks.Storage.Error!void {
        if (d.steps_left == 0) return error.InputOutput;
        d.steps_left -= 1;
    }
    fn read(p: *anyopaque, offset: u64, buf: []u8) luks.Storage.Error!void {
        const d: *RecordingDisk = @ptrCast(@alignCast(p));
        @memcpy(buf, d.image[@intCast(offset)..][0..buf.len]);
    }
    fn write(p: *anyopaque, offset: u64, bytes: []const u8) luks.Storage.Error!void {
        const d: *RecordingDisk = @ptrCast(@alignCast(p));
        try d.step();
        const at: usize = @intCast(offset);
        @memcpy(d.image[at..][0..bytes.len], bytes);
        const copy = gpa.dupe(u8, bytes) catch return error.InputOutput;
        d.log.append(gpa, .{ .offset = at, .bytes = copy }) catch {
            gpa.free(copy);
            return error.InputOutput;
        };
    }
    fn sync(p: *anyopaque) luks.Storage.Error!void {
        const d: *RecordingDisk = @ptrCast(@alignCast(p));
        try d.step();
        d.log.append(gpa, .{}) catch return error.InputOutput;
    }
    fn size(p: *anyopaque) luks.Storage.Error!u64 {
        const d: *RecordingDisk = @ptrCast(@alignCast(p));
        return d.image.len;
    }
};

/// Put `op` on the disk with each 512-byte sector arriving or not, by chance.
fn arriveInPart(image: []u8, op: RecordingDisk.Op, r: std.Random, bias: u8) void {
    const bytes = op.bytes orelse return;
    var i: usize = 0;
    while (i < bytes.len) : (i += 512) {
        if (r.uintLessThan(u8, 4) < bias) @memcpy(image[op.offset + i ..][0..512], bytes[i..][0..512]);
    }
}

/// `opens`, remembering answers: many cuts leave the same bytes behind.
const Oracle = struct {
    seen: std.AutoHashMapUnmanaged([32]u8, bool) = .empty,

    fn opens(o: *Oracle, image: []u8, passphrase: []const u8) !bool {
        var h: std.crypto.hash.Blake3 = .init(.{});
        h.update(passphrase);
        h.update(image[0..support.data_offset]);
        var id: [32]u8 = undefined;
        h.final(&id);
        const gop = try o.seen.getOrPut(gpa, id);
        if (!gop.found_existing) gop.value_ptr.* = try opensNow(image, passphrase);
        return gop.value_ptr.*;
    }
};

fn opensNow(image: []u8, passphrase: []const u8) !bool {
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var v = try luks.Volume.open(context, memory.storage());
    defer v.deinit();
    var key: luks.SecretKey = .{};
    defer key.wipe();
    _ = v.unlock(passphrase, null, &key) catch |err| return if (err == error.WrongPassphrase) false else err;
    return true;
}

/// A two-slot volume ("correct horse" in 0, "other" in 1), optionally with one copy damaged.
fn start(damaged: ?usize) ![]u8 {
    const image = try support.unpack(support.fixture_pbkdf2);
    errdefer gpa.free(image);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(20);
    var v = try luks.Volume.open(context, memory.storage());
    defer v.deinit();
    var key: luks.SecretKey = .{};
    defer key.wipe();
    _ = try v.unlock(support.passphrase, null, &key);
    _ = try v.addKey(rng.entropy(), &key, "other", null, support.cheap);
    if (damaged) |at| image[at + 4100] ^= 1;
    return image;
}

const Update = enum { add, change, remove, repair };

fn perform(u: Update, storage: luks.Storage) !void {
    var rng: support.TestEntropy = .init(21);
    const e = rng.entropy();
    var v = try luks.Volume.open(context, storage);
    defer v.deinit();
    switch (u) {
        .add => {
            var key: luks.SecretKey = .{};
            defer key.wipe();
            _ = try v.unlock("other", null, &key);
            _ = try v.addKey(e, &key, "new", null, support.cheap);
        },
        .change => _ = try v.changeKey(e, support.passphrase, 0, "new", support.cheap),
        .remove => try v.removeKey(e, 0, .{}),
        .repair => try v.repair(e),
    }
}

fn cutEverywhere(u: Update, damaged: ?usize) !void {
    const image = try start(damaged);
    defer gpa.free(image);
    var disk: RecordingDisk = .{ .image = try gpa.dupe(u8, image) };
    defer disk.deinit();
    try perform(u, disk.storage());
    const log = disk.log.items;
    try testing.expect(log.len > 4 and log[log.len - 1].bytes == null);

    var oracle: Oracle = .{};
    defer oracle.seen.deinit(gpa);
    var prng: std.Random.DefaultPrng = .init(@as(u64, @intFromEnum(u)) + 100);
    const r = prng.random();
    const after = try gpa.alloc(u8, image.len);
    defer gpa.free(after);
    var saw_old = false;
    var saw_new = false;
    var synced: usize = 0; // ops before this one are on the platter
    // `image` advances with each sync; the ops since then are in doubt.
    for (0..log.len) |cut| {
        // From "nothing arrived" to "everything arrived", with two mixtures between.
        for ([_]u8{ 0, 1, 3, 4 }) |bias| {
            @memcpy(after, image);
            for (log[synced .. cut + 1]) |op| arriveInPart(after, op, r, bias);
            // The slot no update touches always opens: the volume is never lost.
            try testing.expect(try oracle.opens(after, "other"));
            const old = try oracle.opens(after, support.passphrase);
            switch (u) {
                .add, .repair => try testing.expect(old),
                .change => {
                    const new = try oracle.opens(after, "new");
                    try testing.expect(old or new);
                    saw_new = saw_new or new;
                },
                .remove => {},
            }
            saw_old = saw_old or old;
        }
        if (log[cut].bytes == null) {
            for (log[synced..cut]) |op| arriveInPart(image, op, r, 4);
            synced = cut + 1;
        }
    }
    try testing.expect(saw_old);
    if (u == .change) try testing.expect(saw_new);
    // And uncut, it did what it was asked to.
    try testing.expectEqualSlices(u8, disk.image, image);
    try testing.expectEqual(u == .add or u == .repair, try oracle.opens(image, support.passphrase));
    try testing.expectEqual(u == .add or u == .change, try oracle.opens(image, "new"));
}

test "a write or sync that fails is reported, at every step of adding a key" {
    const image = try start(null);
    defer gpa.free(image);
    var steps: usize = 0;
    while (true) : (steps += 1) {
        var disk: RecordingDisk = .{ .image = try gpa.dupe(u8, image), .steps_left = steps };
        defer disk.deinit();
        if (perform(.add, disk.storage())) |_| break else |err| try testing.expectEqual(error.InputOutput, err);
    }
    try testing.expectEqual(@as(usize, 6), steps); // key material, primary, secondary, each synced
}

test "power cut while adding a key" {
    try cutEverywhere(.add, null);
}
test "power cut while adding a key, primary copy already damaged" {
    try cutEverywhere(.add, 0);
}
test "power cut while adding a key, secondary copy already damaged" {
    try cutEverywhere(.add, 0x4000);
}
test "power cut while changing a key" {
    try cutEverywhere(.change, null);
}
test "power cut while changing a key, secondary copy already damaged" {
    try cutEverywhere(.change, 0x4000);
}
test "power cut while removing a key" {
    try cutEverywhere(.remove, null);
}
test "power cut while repairing either copy" {
    try cutEverywhere(.repair, 0);
    try cutEverywhere(.repair, 0x4000);
}
