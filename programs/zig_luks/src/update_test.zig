//! Creating volumes and changing key slots. That cryptsetup accepts the results is checked by
//! tools/interop.sh; here are the rules around them.
const std = @import("std");
const luks = @import("zig_luks");
const support = @import("testing_support.zig");
const testing = std.testing;
const gpa = testing.allocator;

const context: luks.Context = .{ .gpa = gpa };
const cheap: luks.SlotOptions = support.cheap;

fn expectOpens(storage: luks.Storage, passphrase: []const u8, want: anyerror!u5) !void {
    var v = try luks.Volume.open(context, storage);
    defer v.deinit();
    var key: luks.SecretKey = .{};
    defer key.wipe();
    try testing.expectEqual(want, v.unlock(passphrase, null, &key));
}

fn openFixture(memory: *luks.MemoryStorage, key: *luks.SecretKey) !luks.Volume {
    var v = try luks.Volume.open(context, memory.storage());
    errdefer v.deinit();
    _ = try v.unlock(support.passphrase, null, key);
    return v;
}

test "add, change and remove key slots on a cryptsetup volume" {
    const image = try support.unpack(support.fixture_argon2);
    defer gpa.free(image);
    const data = try gpa.dupe(u8, image[support.data_offset..]);
    defer gpa.free(data);
    // The fixture's key slot area holds one slot of this key size; AES-128 volumes have room.
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(1);
    const entropy = rng.entropy();
    var key: luks.SecretKey = .{};
    defer key.wipe();
    var v = try openFixture(&memory, &key);
    defer v.deinit();
    const seq = v.binary.seqid;
    try testing.expectError(error.NoSpaceForKeyslot, v.addKey(entropy, &key, "second", null, cheap));
    try testing.expectError(error.NoSpaceForKeyslot, v.changeKey(entropy, support.passphrase, null, "second", cheap));
    try testing.expectError(error.LastKeyslot, v.removeKey(entropy, 0, .{}));
    try testing.expectEqual(seq, v.binary.seqid);
    try expectOpens(memory.storage(), support.passphrase, 0);

    const small = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(small);
    memory = .{ .bytes = small };
    var w = try openFixture(&memory, &key);
    defer w.deinit();
    try testing.expectEqual(@as(u5, 1), try w.addKey(entropy, &key, "second", null, cheap));
    try testing.expectEqual(@as(u5, 7), try w.addKey(entropy, &key, "seventh", 7, cheap));
    try testing.expectError(error.KeyslotInUse, w.addKey(entropy, &key, "x", 7, cheap));
    try expectOpens(memory.storage(), support.passphrase, 0);
    try expectOpens(memory.storage(), "second", 1);
    try expectOpens(memory.storage(), "seventh", 7);

    const before = w.doc.keyslot(1).?.area;
    try w.removeKey(entropy, 7, .{});
    try testing.expectEqual(@as(u5, 1), try w.changeKey(entropy, "second", null, "changed", cheap));
    try expectOpens(memory.storage(), "second", error.WrongPassphrase);
    try expectOpens(memory.storage(), "seventh", error.WrongPassphrase);
    try expectOpens(memory.storage(), "changed", 1);
    try testing.expect(w.doc.keyslot(1).?.area.offset != before.offset);

    try testing.expectError(error.NoSuchKeyslot, w.removeKey(entropy, 7, .{}));
    try w.removeKey(entropy, 0, .{});
    try testing.expectError(error.LastKeyslot, w.removeKey(entropy, 1, .{}));
    try w.removeKey(entropy, 1, .{ .allow_last = true });
    try expectOpens(memory.storage(), "changed", error.WrongPassphrase);
}

test "a removed slot's material is gone from the image" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(2);
    var key: luks.SecretKey = .{};
    defer key.wipe();
    var v = try openFixture(&memory, &key);
    defer v.deinit();
    const area = v.doc.keyslot(0).?.area;
    const range = image[@intCast(area.offset)..][0..@intCast(area.size)];
    const old = try gpa.dupe(u8, range);
    defer gpa.free(old);
    const check = struct {
        fn wiped(was: []const u8, now: []const u8) !void {
            var i: usize = 0;
            while (i < was.len) : (i += 512) try testing.expect(!std.mem.eql(u8, was[i..][0..512], now[i..][0..512]));
        }
    };
    _ = try v.changeKey(rng.entropy(), support.passphrase, null, "new", cheap);
    try check.wiped(old, range);
    // Neither header copy still describes the old slot: its salt is nowhere.
    const salt = "\"iterations\":1000,\"salt\":\"n4YXZpcTN7fcvvIU";
    try testing.expect(std.mem.indexOf(u8, image[0..0x8000], salt) == null);
}

test "options that would weaken a slot are refused" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(3);
    const e = rng.entropy();
    var key: luks.SecretKey = .{};
    defer key.wipe();
    var v = try openFixture(&memory, &key);
    defer v.deinit();
    const before = try gpa.dupe(u8, image);
    defer gpa.free(before);
    try testing.expectError(error.EmptyPassphrase, v.addKey(e, &key, "", null, cheap));
    try testing.expectError(error.WeakKdf, v.addKey(e, &key, "x", null, .{ .kdf = .{ .pbkdf2 = .{ .hash = .sha256, .iterations = 999 } } }));
    try testing.expectError(error.WeakKdf, v.addKey(e, &key, "x", null, .{ .kdf = .{ .pbkdf2 = .{ .hash = .sha1, .iterations = 5000 } } }));
    try testing.expectError(error.WeakKdf, v.addKey(e, &key, "x", null, .{ .kdf = cheap.kdf, .af_hash = .sha1 }));
    try testing.expectError(error.WeakKdf, v.addKey(e, &key, "x", null, .{ .kdf = .{ .argon2 = .{ .time = 3, .memory_kib = 1024, .lanes = 1 } } }));
    try testing.expectError(error.WeakKdf, v.addKey(e, &key, "x", null, .{ .kdf = .{ .argon2 = .{ .time = 4, .memory_kib = 31, .lanes = 1 } } }));
    try testing.expectError(error.KdfLimitExceeded, v.addKey(e, &key, "x", null, .{ .kdf = .{ .argon2 = .{ .time = 4, .memory_kib = std.math.maxInt(u32), .lanes = 1 } } }));
    // A key that is not this volume's would make a slot that opens garbage.
    var other = key;
    other.bytes[0] ^= 1;
    try testing.expectError(error.WrongVolumeKey, v.addKey(e, &other, "x", null, cheap));
    rng.fail = true;
    try testing.expectError(error.EntropyUnavailable, v.addKey(e, &key, "x", null, cheap));
    try testing.expectEqualSlices(u8, before, image);
}

test "a volume changed behind our back is not overwritten" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(4);
    var key: luks.SecretKey = .{};
    defer key.wipe();
    var stale = try openFixture(&memory, &key);
    defer stale.deinit();
    var fresh = try openFixture(&memory, &key);
    defer fresh.deinit();
    _ = try fresh.addKey(rng.entropy(), &key, "second", null, cheap);
    const before = try gpa.dupe(u8, image);
    defer gpa.free(before);
    try testing.expectError(error.ConcurrentUpdate, stale.addKey(rng.entropy(), &key, "third", null, cheap));
    try testing.expectError(error.ConcurrentUpdate, stale.removeKey(rng.entropy(), 0, .{ .allow_last = true }));
    try testing.expectError(error.ConcurrentUpdate, stale.repair(rng.entropy()));
    try testing.expectEqualSlices(u8, before, image);
}

test "unknown fields survive an update" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    const extra = "\"tokens\":{\"3\":{\"type\":\"x\",\"keyslots\":[\"0\"],\"n\":1.50e+3,\"u\":\"\\u00e9\\\"\"}},\"future\":[null,true]";
    const json = try std.mem.replaceOwned(u8, gpa, support.jsonOf(image), "\"tokens\":{}", extra);
    defer gpa.free(json);
    support.setJson(image, json);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(5);
    var key: luks.SecretKey = .{};
    defer key.wipe();
    var v = try openFixture(&memory, &key);
    defer v.deinit();
    _ = try v.addKey(rng.entropy(), &key, "second", null, cheap);
    const now = support.jsonOf(image);
    for ([_][]const u8{ "\"n\":1.50e+3", "\"future\":[null,true]", "\"type\":\"x\"" }) |want|
        try testing.expect(std.mem.indexOf(u8, now, want) != null);
    // Removing slot 0 takes it out of the token, which stays.
    try v.removeKey(rng.entropy(), 0, .{});
    try testing.expectEqual(@as(usize, 1), v.doc.token_count);
    try testing.expect(std.mem.indexOf(u8, support.jsonOf(image), "\"type\":\"x\",\"keyslots\":[]") != null);
}

fn sizedFormat(o: luks.FormatOptions, size: usize) !void {
    const image = try gpa.alloc(u8, size);
    defer gpa.free(image);
    @memset(image, 0xee);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(6);
    var v = try luks.format(context, memory.storage(), rng.entropy(), "pass", o);
    defer v.deinit();
    try expectOpens(memory.storage(), "pass", 0);
    try testing.expectEqualStrings(o.label, v.label());
    // Nothing of the old content before the data, and nothing of it changed after.
    const start: usize = @intCast(if (o.data_offset == 0) v.doc.headerEnd() else o.data_offset);
    try testing.expect(std.mem.indexOf(u8, image[0..start], &@as([64]u8, @splat(0xee))) == null);
    try testing.expect(std.mem.allEqual(u8, image[start..], 0xee));
    // The volume key is not on the image.
    var key: luks.SecretKey = .{};
    defer key.wipe();
    _ = try v.unlock("pass", null, &key);
    try testing.expectEqual(@as(usize, o.key_size), key.len);
    try testing.expect(std.mem.indexOf(u8, image, key.slice()[0..16]) == null);
}

test "format: sizes, labels, detached headers, and impossible layouts" {
    const base: luks.FormatOptions = .{ .slot = cheap, .data_offset = 0x90000 };
    try sizedFormat(base, 0x91000);
    var o = base;
    o.key_size = 32;
    o.sector_size = 512;
    o.metadata_size = 0x10000;
    o.label = "a label of exactly forty-seven bytes, no more..";
    try sizedFormat(o, 0x90200);
    o = base;
    o.data_offset = 0;
    o.keyslots_size = 0x80000;
    try sizedFormat(o, 0x88000);

    const image = try gpa.alloc(u8, 0x91000);
    defer gpa.free(image);
    @memset(image, 0xee);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(7);
    const cases = .{
        .{ "key_size", 48, error.InvalidOptions },
        .{ "sector_size", 8192, error.InvalidOptions },
        .{ "sector_size", 1000, error.InvalidOptions },
        .{ "metadata_size", 0x5000, error.InvalidOptions },
        .{ "keyslots_size", 0x90000, error.InvalidOptions },
        .{ "keyslots_size", 4096, error.InvalidOptions },
        .{ "keyslots_size", 0, error.InvalidOptions },
        .{ "data_offset", 0x90001, error.InvalidOptions },
        .{ "data_offset", 0x8000, error.InvalidOptions },
        .{ "data_offset", 0x91000, error.StorageTooSmall },
        .{ "data_offset", std.math.maxInt(u64) - 4095, error.InvalidOptions },
        .{ "label", "a label of exactly forty-eight bytes, too many..", error.InvalidOptions },
        .{ "label", "a\x00b", error.InvalidOptions },
    };
    inline for (cases) |c| {
        var bad = base;
        @field(bad, c[0]) = c[1];
        if (luks.format(context, memory.storage(), rng.entropy(), "pass", bad)) |made| {
            var v = made;
            v.deinit();
            return error.TestUnexpectedResult;
        } else |err| if (c[2] == error.StorageTooSmall) try testing.expectEqual(c[2], err);
    }
    try testing.expectError(error.EmptyPassphrase, luks.format(context, memory.storage(), rng.entropy(), "", base));
    // Every refusal came before the first write.
    try testing.expect(std.mem.allEqual(u8, image, 0xee));
}

test "backup and restore" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(8);
    const e = rng.entropy();
    var key: luks.SecretKey = .{};
    defer key.wipe();
    const saved = try gpa.alloc(u8, support.data_offset);
    defer gpa.free(saved);
    var saved_memory: luks.MemoryStorage = .{ .bytes = saved };
    {
        var v = try openFixture(&memory, &key);
        defer v.deinit();
        try v.backup(saved_memory.storage());
        try testing.expectEqualSlices(u8, image[0..support.data_offset], saved);
        _ = try v.changeKey(e, support.passphrase, null, "changed", cheap);
        const seq = v.binary.seqid;
        try luks.restore(context, memory.storage(), saved_memory.storage(), e, .{});
        try expectOpens(memory.storage(), support.passphrase, 0);
        try expectOpens(memory.storage(), "changed", error.WrongPassphrase);
        var now = try luks.Volume.open(context, memory.storage());
        defer now.deinit();
        try testing.expect(now.binary.seqid > seq);
    }
    // Another volume's header is not silently replaced; an unreadable one needs force too.
    const other = try support.unpack(support.fixture_argon2);
    defer gpa.free(other);
    var other_memory: luks.MemoryStorage = .{ .bytes = other };
    try testing.expectError(error.BackupMismatch, luks.restore(context, other_memory.storage(), saved_memory.storage(), e, .{}));
    @memset(image[0..0x8000], 0);
    try testing.expectError(error.NothingToCompare, luks.restore(context, memory.storage(), saved_memory.storage(), e, .{}));
    try luks.restore(context, memory.storage(), saved_memory.storage(), e, .{ .force = true });
    try expectOpens(memory.storage(), support.passphrase, 0);
    // A damaged backup is refused before anything is written.
    saved[4100] ^= 1;
    saved[0x4000 + 4100] ^= 1;
    try testing.expectError(error.ChecksumMismatch, luks.restore(context, memory.storage(), saved_memory.storage(), e, .{ .force = true }));
    try expectOpens(memory.storage(), support.passphrase, 0);
}

test "repair rewrites the damaged copy and scrubs what no slot refers to" {
    for ([_]usize{ 0, 0x4000 }) |damaged| {
        const image = try support.unpack(support.fixture_pbkdf2);
        defer gpa.free(image);
        image[damaged + 4100] ^= 1;
        const leftover = image[support.data_offset - 4096 ..][0..4096];
        @memset(leftover, 'K');
        var memory: luks.MemoryStorage = .{ .bytes = image };
        var rng: support.TestEntropy = .init(9);
        var key: luks.SecretKey = .{};
        defer key.wipe();
        var v = try openFixture(&memory, &key);
        defer v.deinit();
        const before = try gpa.dupe(u8, image[support.data_offset..]);
        defer gpa.free(before);
        try v.repair(rng.entropy());
        try testing.expectEqual(luks.volume.Redundancy.both, v.redundancy);
        try testing.expect(std.mem.indexOf(u8, leftover, "KKKKKKKK") == null);
        try testing.expectEqualSlices(u8, before, image[support.data_offset..]);
        var again = try luks.Volume.open(context, memory.storage());
        defer again.deinit();
        try testing.expectEqual(luks.volume.Redundancy.both, again.redundancy);
        try expectOpens(memory.storage(), support.passphrase, 0);
    }
}

test "a header that cannot be written again is refused before anything is touched" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    for ([_]usize{ 0, 0x4000 }) |at| std.mem.writeInt(u64, image[at + 16 ..][0..8], std.math.maxInt(u64), .big);
    support.fixChecksums(image, 0x4000);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(10);
    var key: luks.SecretKey = .{};
    defer key.wipe();
    var v = try openFixture(&memory, &key);
    defer v.deinit();
    const before = try gpa.dupe(u8, image);
    defer gpa.free(before);
    try testing.expectError(error.MetadataTooLarge, v.addKey(rng.entropy(), &key, "x", null, cheap));
    try testing.expectEqualSlices(u8, before, image);
    try testing.expectError(error.MetadataTooLarge, v.changeKey(rng.entropy(), support.passphrase, null, "x", cheap));
    try testing.expectError(error.MetadataTooLarge, v.removeKey(rng.entropy(), 0, .{ .allow_last = true }));
    try testing.expectEqualSlices(u8, before, image);
}

test "metadata with no room for another slot is refused before anything is written" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    const old = support.jsonOf(image);
    const filler = try gpa.alloc(u8, 0x3000 - old.len - 100);
    defer gpa.free(filler);
    @memset(filler, 'f');
    const json = try std.mem.concat(gpa, u8, &.{ old[0 .. old.len - 1], ",\"filler\":\"", filler, "\"}" });
    defer gpa.free(json);
    support.setJson(image, json);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(11);
    var key: luks.SecretKey = .{};
    defer key.wipe();
    var v = try openFixture(&memory, &key);
    defer v.deinit();
    const before = try gpa.dupe(u8, image);
    defer gpa.free(before);
    try testing.expectError(error.MetadataTooLarge, v.addKey(rng.entropy(), &key, "x", null, cheap));
    try testing.expectEqualSlices(u8, before, image);
}
