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

/// Does `passphrase` open slot `id`? The header is read for real every time. The unlock itself
/// is remembered by all it depends on: passphrase, slot description, digest, key material.
const Oracle = struct {
    seen: std.AutoHashMapUnmanaged([32]u8, bool) = .empty,

    fn opens(o: *Oracle, image: []u8, passphrase: []const u8, id: u5) !bool {
        var memory: luks.MemoryStorage = .{ .bytes = image };
        var v = try luks.Volume.open(context, memory.storage());
        defer v.deinit();
        const slot = v.doc.keyslot(id) orelse return false;
        const how = slot.unlock.?;
        const digest = v.doc.digestOfKeyslot(id).?.check.?;
        var h: std.crypto.hash.sha2.Sha256 = .init(.{}); // hardware-assisted even in Debug
        h.update(passphrase);
        h.update(&how.salt); // random per slot, so it stands for the whole description
        h.update(@tagName(how.kdf));
        h.update(&digest.salt);
        h.update(digest.digest[0..digest.digest_len]);
        h.update(image[@intCast(slot.area.offset)..][0..@intCast(slot.area.size)]);
        var state: [32]u8 = undefined;
        h.final(&state);
        const gop = try o.seen.getOrPut(gpa, state);
        if (!gop.found_existing) {
            var key: luks.SecretKey = .{};
            defer key.wipe();
            gop.value_ptr.* = if (v.unlock(passphrase, id, &key)) |_| true else |err| switch (err) {
                error.WrongPassphrase => false,
                else => return err,
            };
        }
        return gop.value_ptr.*;
    }
};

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
    var prng: std.Random.DefaultPrng = .init(@as(u64, @backingInt(u)) + 100);
    const r = prng.random();
    const after = try gpa.alloc(u8, image.len);
    defer gpa.free(after);
    const new_slot: u5 = if (u == .add) 2 else 0;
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
            try testing.expect(try oracle.opens(after, "other", 1));
            const old = try oracle.opens(after, support.passphrase, 0);
            switch (u) {
                .add, .repair => try testing.expect(old),
                .change => {
                    const new = try oracle.opens(after, "new", new_slot);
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
    try testing.expectEqual(u == .add or u == .repair, try oracle.opens(image, support.passphrase, 0));
    try testing.expectEqual(u == .add or u == .change, try oracle.opens(image, "new", new_slot));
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

test "after a failed update the same volume refuses to write until it is opened again" {
    // Secondary damaged, so it is written first; then the disk fails before the primary.
    const image = try start(0x4000);
    defer gpa.free(image);
    var disk: RecordingDisk = .{ .image = try gpa.dupe(u8, image) };
    defer disk.deinit();
    var rng: support.TestEntropy = .init(22);
    var v = try luks.Volume.open(context, disk.storage());
    defer v.deinit();
    var key: luks.SecretKey = .{};
    defer key.wipe();
    _ = try v.unlock("other", null, &key);
    disk.steps_left = 4; // key material, sync, secondary, sync
    try testing.expectError(error.InputOutput, v.addKey(rng.entropy(), &key, "new", null, support.cheap));
    disk.steps_left = std.math.maxInt(usize);
    try testing.expectError(error.ConcurrentUpdate, v.addKey(rng.entropy(), &key, "newer", null, support.cheap));
    var again = try luks.Volume.open(context, disk.storage());
    defer again.deinit();
    try testing.expectEqual(@as(u5, 2), try again.unlock("new", null, &key));
}
