//! One test for each rule that mutation testing found without one (AUDIT.md, MUTATIONS.md).
const std = @import("std");
const luks = @import("zig_luks");
const support = @import("testing_support.zig");
const testing = std.testing;
const gpa = testing.allocator;

const context: luks.Context = .{ .gpa = gpa };
const Edit = [2][]const u8;

fn edited(json: []const u8, edits: []const Edit) ![]u8 {
    var out = try gpa.dupe(u8, json);
    errdefer gpa.free(out);
    for (edits) |e| {
        if (std.mem.indexOf(u8, out, e[0]) == null) return error.PatternNotFound;
        const next = try std.mem.replaceOwned(u8, gpa, out, e[0], e[1]);
        gpa.free(out);
        out = next;
    }
    return out;
}

/// The PBKDF2 fixture with edited metadata in both copies.
fn imageWith(edits: []const Edit) ![]u8 {
    const image = try support.unpack(support.fixture_pbkdf2);
    errdefer gpa.free(image);
    const json = try edited(support.jsonOf(image), edits);
    defer gpa.free(json);
    support.setJson(image, json);
    return image;
}

fn parse(edits: []const Edit) !void {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    const json = try edited(support.jsonOf(image), edits);
    defer gpa.free(json);
    var area: [0x3000]u8 = @splat(0);
    @memcpy(area[0..json.len], json);
    var d = try luks.metadata.Document.parse(gpa, &area, 0x4000);
    d.deinit();
}

const segment = "{\"type\":\"crypt\",\"offset\":\"524288\",\"size\":\"dynamic\",\"iv_tweak\":\"0\",\"encryption\":\"aes-xts-plain64\",\"sector_size\":512}";
const one_segment = "\"segments\":{\"0\":" ++ segment ++ "}";

inline fn seg(comptime offset: []const u8, comptime size: []const u8, comptime extra: []const u8) []const u8 {
    return "{\"type\":\"crypt\",\"offset\":\"" ++ offset ++ "\",\"size\":\"" ++ size ++ "\",\"iv_tweak\":\"0\",\"encryption\":\"aes-xts-plain64\",\"sector_size\":512" ++ extra ++ "}";
}

test "metadata rules, each with a neighbour that is legal" {
    const both: Edit = .{ "\"segments\":[\"0\"]", "\"segments\":[\"0\",\"1\"]" };
    // Legal: two segments side by side, a backup segment after them, the largest slot area.
    try parse(&.{ both, .{ one_segment, "\"segments\":{\"0\":" ++ seg("524288", "4096", "") ++ ",\"1\":" ++ seg("528384", "dynamic", "") ++ "}" } });
    try parse(&.{ both, .{ one_segment, "\"segments\":{\"0\":" ++ segment ++ ",\"1\":" ++ seg("524288", "dynamic", ",\"flags\":[\"backup-final\"]") ++ "}" } });
    try parse(&.{ .{ "\"offset\":\"524288\"", "\"offset\":\"134250496\"" }, .{ "\"keyslots_size\":\"491520\"", "\"keyslots_size\":\"134217728\"" } });
    try parse(&.{.{ "\"key_size\":32,\"af\"", "\"key_size\":32,\"priority\":2,\"af\"" }});
    const cases = [_][]const Edit{
        &.{.{ "\"size\":\"131072\"", "\"size\":\"131073\"" }},
        &.{ .{ "\"offset\":\"524288\"", "\"offset\":\"134254592\"" }, .{ "\"keyslots_size\":\"491520\"", "\"keyslots_size\":\"134221824\"" } },
        &.{.{ "\"keyslots_size\":\"491520\"", "\"keyslots_size\":\"491008\"" }},
        &.{.{ "\"key_size\":32,\"af\"", "\"key_size\":32,\"priority\":3,\"af\"" }},
        &.{ .{ one_segment, "\"segments\":{}" }, .{ "\"segments\":[\"0\"]", "\"segments\":[]" } },
        // Not whole crypt sectors.
        &.{ .{ "\"sector_size\":512", "\"sector_size\":4096" }, .{ "\"size\":\"dynamic\"", "\"size\":\"4608\"" } },
        // Overlapping, open-ended before another, backup first, a gap in the names.
        &.{ both, .{ one_segment, "\"segments\":{\"0\":" ++ seg("524288", "4608", "") ++ ",\"1\":" ++ seg("528384", "dynamic", "") ++ "}" } },
        &.{ both, .{ one_segment, "\"segments\":{\"0\":" ++ seg("528384", "dynamic", "") ++ ",\"1\":" ++ seg("524288", "4096", "") ++ "}" } },
        &.{ both, .{ one_segment, "\"segments\":{\"0\":" ++ seg("524288", "4096", ",\"flags\":[\"backup-final\"]") ++ ",\"1\":" ++ seg("528384", "4096", "") ++ "}" } },
        &.{ .{ "\"segments\":[\"0\"]", "\"segments\":[\"0\",\"2\"]" }, .{ one_segment, "\"segments\":{\"0\":" ++ seg("524288", "4096", "") ++ ",\"2\":" ++ seg("528384", "dynamic", "") ++ "}" } },
    };
    for (cases, 0..) |c, i| testing.expectError(error.InvalidMetadata, parse(c)) catch |err| {
        std.debug.print("case {d}\n", .{i});
        return err;
    };
}

test "slots with other stripe counts or salt sizes are listed but never tried" {
    for ([_]Edit{ .{ "\"stripes\":4000", "\"stripes\":3999" }, .{ "yS73LTVrYLWUBMJjlFNygnZLfpwAlzUByVoHeH9mkGE=", "yS73LTVrYLWUBMJjlFNygg==" } }) |e| {
        const image = try imageWith(&.{e});
        defer gpa.free(image);
        var memory: luks.MemoryStorage = .{ .bytes = image };
        var v = try luks.Volume.open(context, memory.storage());
        defer v.deinit();
        try testing.expect(v.doc.keyslot(0).?.unlock == null);
        var key: luks.SecretKey = .{};
        try testing.expectError(error.UnsupportedKeyslot, v.unlock(support.passphrase, null, &key));
    }
}

fn expectOpenError(want: anyerror, image: []u8) !void {
    var memory: luks.MemoryStorage = .{ .bytes = image };
    if (luks.Volume.open(context, memory.storage())) |opened| {
        var v = opened;
        v.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(want, err);
}

/// One header copy of `size` bytes at `at`, claiming to be `claimed` bytes in.
fn placeCopy(image: []u8, at: usize, size: usize, claimed: u64, json: []const u8) void {
    const copy = image[at..][0..size];
    std.mem.writeInt(u64, copy[8..16], size, .big);
    std.mem.writeInt(u64, copy[256..264], claimed, .big);
    @memset(copy[4096..], 0);
    @memcpy(copy[4096..][0..json.len], json);
    support.fixChecksum(copy);
}

test "binary headers with correct checksums and wrong version, size or place" {
    const pristine = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(pristine);
    const image = try gpa.dupe(u8, pristine);
    defer gpa.free(image);
    const json = support.jsonOf(pristine);

    for ([_]usize{ 0, 0x4000 }) |at| image[at + 7] = 1;
    support.fixChecksums(image, 0x4000);
    try expectOpenError(error.UnsupportedVersion, image);

    // 20 KiB is not a size a second copy can be found at. Everything else fits it.
    @memcpy(image, pristine);
    const odd = try edited(json, &.{ .{ "\"json_size\":\"12288\"", "\"json_size\":\"16384\"" }, .{ "\"offset\":\"32768\"", "\"offset\":\"40960\"" }, .{ "\"keyslots_size\":\"491520\"", "\"keyslots_size\":\"483328\"" } });
    defer gpa.free(odd);
    placeCopy(image, 0, 0x5000, 0, odd);
    try expectOpenError(error.InvalidHeader, image);

    // Each copy claims to be the other's place.
    @memcpy(image, pristine);
    placeCopy(image, 0, 0x4000, 0x4000, json);
    placeCopy(image, 0x4000, 0x4000, 0, json);
    try expectOpenError(error.InvalidHeader, image);

    // No first copy, and a second one twice as large as where it lies allows.
    @memcpy(image, pristine);
    const large = try edited(json, &.{ .{ "\"json_size\":\"12288\"", "\"json_size\":\"28672\"" }, .{ "\"offset\":\"32768\"", "\"offset\":\"65536\"" }, .{ "\"keyslots_size\":\"491520\"", "\"keyslots_size\":\"458752\"" } });
    defer gpa.free(large);
    @memset(image[0..0x4000], 0);
    placeCopy(image, 0x4000, 0x8000, 0x4000, large);
    try expectOpenError(error.NotLuks, image);
}

test "preferred slots are tried first, and a passphrase has a largest size" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(30);
    var key: luks.SecretKey = .{};
    defer key.wipe();
    {
        var v = try luks.Volume.open(context, memory.storage());
        defer v.deinit();
        _ = try v.unlock(support.passphrase, null, &key);
        _ = try v.addKey(rng.entropy(), &key, support.passphrase, null, support.cheap);
        try testing.expectEqual(@as(u5, 0), try v.unlock(support.passphrase, null, &key));
    }
    const old = support.jsonOf(image);
    const at = std.mem.indexOf(u8, old, "\"1\":{\"type\":\"luks2\",").? + "\"1\":{".len;
    const json = try std.mem.concat(gpa, u8, &.{ old[0..at], "\"priority\":2,", old[at..] });
    defer gpa.free(json);
    support.setJson(image, json);
    var v = try luks.Volume.open(context, memory.storage());
    defer v.deinit();
    try testing.expectEqual(@as(u5, 1), try v.unlock(support.passphrase, null, &key));

    const long = try gpa.alloc(u8, luks.volume.max_passphrase + 1);
    defer gpa.free(long);
    @memset(long, 'x');
    try testing.expectError(error.PassphraseTooLong, v.unlock(long, null, &key));
}

test "nothing changes or decrypts a volume with requirements this library does not know" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(31);
    var key: luks.SecretKey = .{};
    defer key.wipe();
    {
        var v = try luks.Volume.open(context, memory.storage());
        defer v.deinit();
        _ = try v.unlock(support.passphrase, null, &key);
    }
    const marked = try imageWith(&.{.{ "\"keyslots_size\"", "\"requirements\":{\"mandatory\":[\"x\"]},\"keyslots_size\"" }});
    defer gpa.free(marked);
    const before = try gpa.dupe(u8, marked);
    defer gpa.free(before);
    memory = .{ .bytes = marked };
    var v = try luks.Volume.open(context, memory.storage());
    defer v.deinit();
    const want = error.UnsupportedRequirements;
    try testing.expectError(want, v.addKey(rng.entropy(), &key, "x", null, support.cheap));
    try testing.expectError(want, v.removeKey(rng.entropy(), 0, .{ .allow_last = true }));
    try testing.expectError(want, v.repair(rng.entropy()));
    try testing.expectError(want, v.layout());
    try testing.expectEqualSlices(u8, before, marked);
}

test "several segments are not data this library reads; offset 0 means detached" {
    const image = try imageWith(&.{
        .{ "\"segments\":[\"0\"]", "\"segments\":[\"0\",\"1\"]" },
        .{ one_segment, "\"segments\":{\"0\":" ++ seg("524288", "4096", "") ++ ",\"1\":" ++ seg("528384", "dynamic", "") ++ "}" },
    });
    defer gpa.free(image);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var v = try luks.Volume.open(context, memory.storage());
    defer v.deinit();
    try testing.expectError(error.UnsupportedSegment, v.layout());
    try testing.expect(!v.isDetached());

    const detached = try imageWith(&.{.{ "\"offset\":\"524288\"", "\"offset\":\"0\"" }});
    defer gpa.free(detached);
    var other: luks.MemoryStorage = .{ .bytes = detached };
    var w = try luks.Volume.open(context, other.storage());
    defer w.deinit();
    try testing.expect(w.isDetached());
}

test "removing a slot overwrites every sector of its area" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(32);
    var v = try luks.Volume.open(context, memory.storage());
    defer v.deinit();
    const area = v.doc.keyslot(0).?.area;
    const range = image[@intCast(area.offset)..][0..@intCast(area.size)];
    const old = try gpa.dupe(u8, range);
    defer gpa.free(old);
    try v.removeKey(rng.entropy(), 0, .{ .allow_last = true });
    // The last sectors of the area were never used and are zero in the fixture.
    var i: usize = 0;
    while (i < luks.af.splitSize(32)) : (i += 512) try testing.expect(!std.mem.eql(u8, old[i..][0..512], range[i..][0..512]));
}

test "another writer is noticed even with the same sequence number" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(33);
    // The salt, which every write draws anew; then the volume's own identity.
    for ([_]usize{ 104, 168 }) |field| {
        var v = try luks.Volume.open(context, memory.storage());
        defer v.deinit();
        for ([_]usize{ 0, 0x4000 }) |at| image[at + field] ^= 1;
        support.fixChecksums(image, 0x4000);
        try testing.expectError(error.ConcurrentUpdate, v.removeKey(rng.entropy(), 0, .{ .allow_last = true }));
    }
}

test "written headers: two salts, a version 4 UUID; a stuck random source makes no key" {
    const image = try gpa.alloc(u8, 0x91000);
    defer gpa.free(image);
    @memset(image, 0xee);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var rng: support.TestEntropy = .init(34);
    const o: luks.FormatOptions = .{ .slot = support.cheap, .data_offset = 0x90000 };
    const Stuck = struct {
        fn fill(_: *anyopaque, buf: []u8) luks.Entropy.Error!void {
            @memset(buf, 0x42);
        }
    };
    try testing.expectError(error.EntropyUnavailable, luks.format(context, memory.storage(), .{ .ptr = &memory, .fillFn = Stuck.fill }, "pass", o));
    try testing.expect(std.mem.allEqual(u8, image, 0xee));
    var v = try luks.format(context, memory.storage(), rng.entropy(), "pass", o);
    defer v.deinit();
    try testing.expect(!std.mem.eql(u8, image[104..168], image[0x4000 + 104 ..][0..64]));
    const uuid = v.uuid();
    try testing.expectEqual(@as(u8, '4'), uuid[14]);
    try testing.expect(std.mem.indexOfScalar(u8, "89ab", uuid[19]) != null);
}

test "backup wants two good copies; restore wants room before it writes" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    const saved = try gpa.alloc(u8, support.data_offset);
    defer gpa.free(saved);
    @memset(saved, 0);
    var saved_memory: luks.MemoryStorage = .{ .bytes = saved };
    {
        var v = try luks.Volume.open(context, memory.storage());
        defer v.deinit();
        try v.backup(saved_memory.storage());
    }
    var rng: support.TestEntropy = .init(35);
    const small = try gpa.alloc(u8, support.data_offset - 512);
    defer gpa.free(small);
    @memset(small, 0);
    var small_memory: luks.MemoryStorage = .{ .bytes = small };
    try testing.expectError(error.EndOfStorage, luks.restore(context, small_memory.storage(), saved_memory.storage(), rng.entropy(), .{ .force = true }));
    try testing.expect(std.mem.allEqual(u8, small, 0));

    image[4100] ^= 1;
    var v = try luks.Volume.open(context, memory.storage());
    defer v.deinit();
    try testing.expectError(error.HeaderDamaged, v.backup(saved_memory.storage()));
}

test "sector cipher: the key schedule is wiped, numbers wrap at 2^64, a data unit has a largest size" {
    var bytes: [8192]u8 = @splat(7);
    var memory: luks.MemoryStorage = .{ .bytes = &bytes };
    var bottom: luks.StorageDevice = .{ .storage = memory.storage() };
    var key: [64]u8 = undefined;
    for (&key, 0..) |*k, i| k.* = @intCast(i);
    var scratch: [512]u8 = undefined;
    var crypt = try luks.CryptDevice.init(try bottom.device(512), .{ .offset = 0, .size = null, .iv_tweak = 0, .sector_size = 512 }, &key, &scratch);
    crypt.deinit();
    try testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&crypt.cipher), 0));

    const c: luks.SectorCipher = try .init(&key);
    const plain: [1024]u8 = @splat(9);
    var across: [1024]u8 = undefined;
    try c.sectors(true, 512, std.math.maxInt(u64), &across, &plain);
    var zero: [512]u8 = undefined;
    try c.sectors(true, 512, 0, &zero, plain[0..512]);
    try testing.expectEqualSlices(u8, &zero, across[512..]);

    const x: luks.xts.Xts(std.crypto.core.aes.Aes256) = .init(&key);
    const big = try gpa.alloc(u8, luks.xts.max_unit + 16);
    defer gpa.free(big);
    try testing.expectError(error.InvalidLength, x.crypt(true, &@as([16]u8, @splat(0)), big, big));
}

test "a gap that is too small for a slot is passed over" {
    const pristine = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(pristine);
    var memory: luks.MemoryStorage = .{ .bytes = pristine };
    var rng: support.TestEntropy = .init(36);
    var key: luks.SecretKey = .{};
    defer key.wipe();
    {
        var v = try luks.Volume.open(context, memory.storage());
        defer v.deinit();
        _ = try v.unlock(support.passphrase, null, &key);
    }
    // 64 KiB free before slot 0; the new one needs 128.
    const image = try imageWith(&.{.{ "\"offset\":\"32768\"", "\"offset\":\"98304\"" }});
    defer gpa.free(image);
    memory = .{ .bytes = image };
    var v = try luks.Volume.open(context, memory.storage());
    defer v.deinit();
    try testing.expectEqual(@as(u5, 1), try v.addKey(rng.entropy(), &key, "x", null, support.cheap));
    try testing.expectEqual(@as(u64, 98304 + 131072), v.doc.keyslot(1).?.area.offset);
}
