//! Volumes made by cryptsetup 2.8.9 (tools/make_fixtures.sh): header, key slot and data were all
//! written by it, so opening them checks every format decision against another implementation.
const std = @import("std");
const luks = @import("zig_luks");
const support = @import("testing_support.zig");
const testing = std.testing;
const gpa = testing.allocator;

fn context() luks.Context {
    return .{ .gpa = gpa, .io = testing.io };
}

fn expectData(gz: []const u8, sector_size: u32, key_size: usize) !void {
    const image = try support.unpack(gz);
    defer gpa.free(image);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var v = try luks.Volume.open(context(), memory.storage());
    defer v.deinit();
    try testing.expectEqual(luks.volume.Redundancy.both, v.redundancy);
    try testing.expectEqual(@as(usize, 36), v.uuid().len);
    try testing.expect(!v.isDetached());

    var key: luks.SecretKey = .{};
    defer key.wipe();
    try testing.expectError(error.WrongPassphrase, v.unlock("correct horsf", null, &key));
    try testing.expectEqual(@as(usize, 0), key.len);
    try testing.expectError(error.NoSuchKeyslot, v.unlock(support.passphrase, 1, &key));
    try testing.expectEqual(@as(u5, 0), try v.unlock(support.passphrase, null, &key));
    try testing.expectEqual(key_size, key.len);

    const layout = try v.layout();
    try testing.expectEqual(sector_size, layout.sector_size);
    try testing.expectEqual(@as(u64, support.data_offset), layout.offset);
    var lower: luks.StorageDevice = .{ .storage = memory.storage() };
    var scratch: [8192]u8 = undefined;
    var crypt = try luks.CryptDevice.init(try lower.device(512), layout, key.slice(), &scratch);
    defer crypt.deinit();
    const dev = crypt.device();
    try testing.expectEqual(@as(u64, support.data_size / sector_size), dev.sector_count);

    var want: [support.data_size]u8 = undefined;
    support.plaintext(&want);
    var got: [support.data_size]u8 = undefined;
    try dev.read(0, &got);
    try testing.expectEqualSlices(u8, &want, &got);
    // One sector in the middle on its own: the numbering must not depend on where a read starts.
    try dev.read(3, got[0..sector_size]);
    try testing.expectEqualSlices(u8, want[3 * sector_size ..][0..sector_size], got[0..sector_size]);

    // Writing the plaintext back must reproduce cryptsetup's ciphertext bit for bit.
    const theirs = try gpa.dupe(u8, image);
    defer gpa.free(theirs);
    @memset(image[support.data_offset..], 0);
    try dev.write(0, &want);
    try testing.expectEqualSlices(u8, theirs, image);

    try testing.expectError(error.OutOfRange, dev.read(dev.sector_count, got[0..sector_size]));
    try testing.expectError(error.OutOfRange, dev.read(std.math.maxInt(u64), got[0..sector_size]));
    try testing.expectError(error.OutOfRange, dev.write(dev.sector_count - 1, got[0 .. 2 * sector_size]));
    try testing.expectError(error.Misaligned, dev.read(0, got[0 .. sector_size - 1]));
}

test "cryptsetup volume: Argon2id slot, 512-bit key, 4096-byte sectors" {
    try expectData(support.fixture_argon2, 4096, 64);
}

test "cryptsetup volume: PBKDF2-SHA512 slot, 256-bit key, 512-byte sectors" {
    try expectData(support.fixture_pbkdf2, 512, 32);
}

test "a damaged header copy: the other one is used and the damage reported" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    const R = luks.volume.Redundancy;
    // One flipped bit in: the magic, the sequence number, the JSON, its zero padding.
    for ([_]usize{ 0, 17, 4100, 0x3fff }) |at| {
        for ([_]struct { usize, R }{ .{ 0, .secondary_only }, .{ 0x4000, .primary_only } }) |c| {
            var memory: luks.MemoryStorage = .{ .bytes = image };
            image[c[0] + at] ^= 1;
            defer image[c[0] + at] ^= 1;
            var v = try luks.Volume.open(context(), memory.storage());
            defer v.deinit();
            try testing.expectEqual(c[1], v.redundancy);
            var key: luks.SecretKey = .{};
            defer key.wipe();
            _ = try v.unlock(support.passphrase, null, &key);
        }
    }
    // Both damaged: refused, with the primary's fault.
    image[4100] ^= 1;
    image[0x4000 + 4100] ^= 1;
    var memory: luks.MemoryStorage = .{ .bytes = image };
    try testing.expectError(error.ChecksumMismatch, luks.Volume.open(context(), memory.storage()));
}

test "two valid copies: the higher sequence number wins, whichever copy has it" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    for ([_]usize{ 0, 0x4000 }, [_]luks.volume.Redundancy{ .primary_only, .secondary_only }) |at, want| {
        const old = std.mem.readInt(u64, image[at + 16 ..][0..8], .big);
        std.mem.writeInt(u64, image[at + 16 ..][0..8], old + 1, .big);
        image[at + 24] = 'N'; // label
        support.fixChecksums(image, 0x4000);
        var memory: luks.MemoryStorage = .{ .bytes = image };
        var v = try luks.Volume.open(context(), memory.storage());
        defer v.deinit();
        try testing.expectEqual(want, v.redundancy);
        try testing.expectEqualStrings("N", v.label());
        std.mem.writeInt(u64, image[at + 16 ..][0..8], old, .big);
        image[at + 24] = 0;
    }
}

test "priorities: prefer first, ignore only when asked for" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    const json = try std.mem.replaceOwned(u8, gpa, support.jsonOf(image), "\"key_size\":32,\"af\"", "\"key_size\":32,\"priority\":0,\"af\"");
    defer gpa.free(json);
    support.setJson(image, json);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var v = try luks.Volume.open(context(), memory.storage());
    defer v.deinit();
    try testing.expectEqual(luks.metadata.Priority.ignore, v.doc.keyslot(0).?.priority);
    var key: luks.SecretKey = .{};
    defer key.wipe();
    try testing.expectError(error.WrongPassphrase, v.unlock(support.passphrase, null, &key));
    try testing.expectEqual(@as(u5, 0), try v.unlock(support.passphrase, 0, &key));
}

test "an unbound slot's key is never taken for the volume key" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    // Move slot 0 from the data's digest to a second one that covers no segment.
    const old = support.jsonOf(image);
    const start = std.mem.indexOf(u8, old, "\"digests\":{\"0\":").? + "\"digests\":{\"0\":".len;
    const end = std.mem.indexOfScalarPos(u8, old, start, '}').? + 1;
    const digest = old[start..end];
    const no_slots = try std.mem.replaceOwned(u8, gpa, digest, "\"keyslots\":[\"0\"]", "\"keyslots\":[]");
    defer gpa.free(no_slots);
    const no_segments = try std.mem.replaceOwned(u8, gpa, digest, "\"segments\":[\"0\"]", "\"segments\":[]");
    defer gpa.free(no_segments);
    const json = try std.mem.concat(gpa, u8, &.{ old[0..start], no_slots, ",\"1\":", no_segments, old[end..] });
    defer gpa.free(json);
    support.setJson(image, json);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var v = try luks.Volume.open(context(), memory.storage());
    defer v.deinit();
    var key: luks.SecretKey = .{};
    defer key.wipe();
    try testing.expectError(error.WrongPassphrase, v.unlock(support.passphrase, null, &key));
    try testing.expectError(error.UnboundKeyslot, v.unlock(support.passphrase, 0, &key));
    try testing.expectEqual(@as(usize, 0), key.len);
}

test "running out of memory anywhere is an error, not a leak or a crash" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    try testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator, bytes: []u8) !void {
            var memory: luks.MemoryStorage = .{ .bytes = bytes };
            var v = try luks.Volume.open(.{ .gpa = a }, memory.storage());
            defer v.deinit();
            var key: luks.SecretKey = .{};
            defer key.wipe();
            _ = try v.unlock(support.passphrase, null, &key);
        }
    }.run, .{image});
}

test "a slot of a second digest for the same data is not taken for the volume key" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    // Two digests name segment 0. As in cryptsetup the first one says which key the data has;
    // the slot belongs to the second.
    const old = support.jsonOf(image);
    const start = std.mem.indexOf(u8, old, "\"digests\":{\"0\":").? + "\"digests\":{\"0\":".len;
    const end = std.mem.indexOfScalarPos(u8, old, start, '}').? + 1;
    const digest = old[start..end];
    const no_slots = try std.mem.replaceOwned(u8, gpa, digest, "\"keyslots\":[\"0\"]", "\"keyslots\":[]");
    defer gpa.free(no_slots);
    const json = try std.mem.concat(gpa, u8, &.{ old[0..start], no_slots, ",\"1\":", digest, old[end..] });
    defer gpa.free(json);
    support.setJson(image, json);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var v = try luks.Volume.open(context(), memory.storage());
    defer v.deinit();
    var key: luks.SecretKey = .{};
    defer key.wipe();
    try testing.expectError(error.WrongPassphrase, v.unlock(support.passphrase, null, &key));
    try testing.expectError(error.UnboundKeyslot, v.unlock(support.passphrase, 0, &key));
}
