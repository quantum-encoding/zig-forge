//! Headers made to hurt: every edit here carries a correct checksum, as an attacker's would.
const std = @import("std");
const luks = @import("zig_luks");
const support = @import("testing_support.zig");
const testing = std.testing;
const gpa = testing.allocator;

/// Limits low enough that a mutated cost cannot stall the tests.
const context: luks.Context = .{ .gpa = gpa, .limits = .{
    .pbkdf2_iterations = 2000,
    .argon2_memory_kib = 2048,
    .argon2_work_kib = 16384,
    .argon2_lanes = 4,
} };

fn openEdited(gz: []const u8, from: []const u8, to: []const u8) !luks.Volume {
    const image = try support.unpack(gz);
    defer gpa.free(image);
    const old = support.jsonOf(image);
    if (std.mem.indexOf(u8, old, from) == null) return error.PatternNotFound;
    const json = try std.mem.replaceOwned(u8, gpa, old, from, to);
    defer gpa.free(json);
    support.setJson(image, json);
    var memory: luks.MemoryStorage = .{ .bytes = image };
    return luks.Volume.open(context, memory.storage());
}

test "metadata that contradicts itself is refused" {
    const cases = [_][2][]const u8{
        // Areas: inside the header, past the key slot area, empty, overflowing, too small.
        .{ "\"offset\":\"32768\"", "\"offset\":\"16384\"" },
        .{ "\"size\":\"131072\"", "\"size\":\"491521\"" },
        .{ "\"size\":\"131072\"", "\"size\":\"492032\"" }, // one sector too long
        .{ "\"size\":\"131072\"", "\"size\":\"0\"" },
        .{ "\"size\":\"131072\"", "\"size\":\"18446744073709551615\"" },
        .{ "\"size\":\"131072\"", "\"size\":\"4096\"" },
        .{ "\"offset\":\"32768\"", "\"offset\":\"32769\"" },
        // Numbers that are not plain decimal.
        .{ "\"size\":\"131072\"", "\"size\":\"+131072\"" },
        .{ "\"size\":\"131072\"", "\"size\":\"131_072\"" },
        .{ "\"size\":\"131072\"", "\"size\":131072" },
        .{ "\"size\":\"131072\"", "\"size\":\"18446744073709551616\"" },
        .{ "\"stripes\":4000", "\"stripes\":-4000" },
        .{ "\"stripes\":4000", "\"stripes\":4e3" },
        // Digests: owning nothing, or shorter than any real one.
        .{ "\"keyslots\":[\"0\"]", "\"keyslots\":[]" },
        .{ "\"keyslots\":[\"0\"]", "\"keyslots\":[\"1\"]" },
        .{ "\"segments\":[\"0\"]", "\"segments\":[]" },
        // Segments: over the header, misaligned.
        .{ "\"offset\":\"524288\"", "\"offset\":\"32768\"" },
        .{ "\"offset\":\"524288\"", "\"offset\":\"524289\"" },
        .{ "\"sector_size\":512", "\"sector_size\":0" },
        // Structure: a duplicate key, a second name for slot 0, an id out of range.
        .{ "\"tokens\":{}", "\"tokens\":{},\"tokens\":{}" },
        .{ "\"keyslots\":{\"0\"", "\"keyslots\":{\"00\"" },
        .{ "\"keyslots\":{\"0\"", "\"keyslots\":{\"32\"" },
        .{ "\"tokens\":{}", "\"tokens\":{\"0\":{\"type\":\"x\",\"keyslots\":[\"7\"]}}" },
        .{ "\"json_size\":\"12288\"", "\"json_size\":\"12289\"" },
        .{ "\"tokens\":{}", "\"tokens\":[]" },
        // Empty strings where a name belongs; cryptsetup refuses them as well.
        .{ "\"stripes\":4000,\"hash\":\"sha512\"", "\"stripes\":4000,\"hash\":\"\"" },
        .{ "\"encryption\":\"aes-xts-plain64\"", "\"encryption\":\"\"" },
    };
    for (cases) |c| {
        testing.expectError(error.InvalidMetadata, openEdited(support.fixture_pbkdf2, c[0], c[1])) catch |err| {
            std.debug.print("case {s} -> {s}\n", .{ c[0], c[1] });
            return err;
        };
    }
    // Renamed wherever it is referred to, slot "00" would be consistent, and a second slot 0.
    try testing.expectError(error.InvalidMetadata, openEdited(support.fixture_pbkdf2, "\"0\"", "\"00\""));
}

test "a digest of length zero does not accept every passphrase" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    const old = support.jsonOf(image);
    const start = std.mem.indexOf(u8, old, "\"digest\":\"").? + 10;
    const end = std.mem.indexOfScalarPos(u8, old, start, '"').?;
    for ([_][]const u8{ "", "AA==", "AAAAAAAAAAAAAAAAAAAAAA==" }) |digest| {
        const json = try std.mem.concat(gpa, u8, &.{ old[0..start], digest, old[end..] });
        defer gpa.free(json);
        const copy = try gpa.dupe(u8, image);
        defer gpa.free(copy);
        support.setJson(copy, json);
        var memory: luks.MemoryStorage = .{ .bytes = copy };
        try testing.expectError(error.InvalidMetadata, luks.Volume.open(context, memory.storage()));
    }
}

fn expectUnlock(want: anyerror, from: []const u8, to: []const u8) !void {
    var v = try openEditedKept(from, to);
    defer v.deinit();
    var key: luks.SecretKey = .{};
    defer key.wipe();
    try testing.expectError(want, v.volume.unlock(support.passphrase, null, &key));
}

const Kept = struct {
    image: []u8,
    memory: *luks.MemoryStorage,
    volume: luks.Volume,
    fn deinit(k: *Kept) void {
        k.volume.deinit();
        gpa.destroy(k.memory);
        gpa.free(k.image);
    }
};

fn openEditedKept(from: []const u8, to: []const u8) !Kept {
    const image = try support.unpack(support.fixture_pbkdf2);
    errdefer gpa.free(image);
    const old = support.jsonOf(image);
    if (std.mem.indexOf(u8, old, from) == null) return error.PatternNotFound;
    const json = try std.mem.replaceOwned(u8, gpa, old, from, to);
    defer gpa.free(json);
    support.setJson(image, json);
    const memory = try gpa.create(luks.MemoryStorage);
    errdefer gpa.destroy(memory);
    memory.* = .{ .bytes = image };
    return .{ .image = image, .memory = memory, .volume = try .open(context, memory.storage()) };
}

test "costs, ciphers and requirements beyond this library are named, not obeyed" {
    try expectUnlock(error.KdfLimitExceeded, "\"iterations\":1000", "\"iterations\":4294967295");
    try expectUnlock(error.InvalidKdfParameters, "\"iterations\":1000", "\"iterations\":0");
    try expectUnlock(error.UnsupportedKeyslot, "\"type\":\"pbkdf2\",\"hash\":\"sha512\"", "\"type\":\"pbkdf2\",\"hash\":\"whirlpool\"");
    // The null cipher would store the volume key in the clear.
    try expectUnlock(error.UnsupportedKeyslot, "\"encryption\":\"aes-xts-plain64\"", "\"encryption\":\"cipher_null-ecb\"");
    try expectUnlock(error.UnsupportedRequirements, "\"keyslots_size\"", "\"requirements\":{\"mandatory\":[\"online-reencrypt-v2\"]},\"keyslots_size\"");

    var null_cipher = try openEditedKept("\"encryption\":\"aes-xts-plain64\"", "\"encryption\":\"cipher_null-ecb\"");
    defer null_cipher.deinit();
    try testing.expectError(error.UnsupportedCipher, null_cipher.volume.layout());
    var integrity = try openEditedKept("\"sector_size\":512", "\"sector_size\":512,\"integrity\":{\"type\":\"hmac(sha256)\",\"journal_encryption\":\"none\",\"journal_integrity\":\"none\"}");
    defer integrity.deinit();
    try testing.expectError(error.UnsupportedSegment, integrity.volume.layout());
    var odd = try openEditedKept("\"sector_size\":512", "\"sector_size\":1536");
    defer odd.deinit();
    try testing.expectError(error.UnsupportedSectorSize, odd.volume.layout());
}

/// Parse the fixture's metadata with one extra, well-formed and otherwise legal field.
fn parseWith(comptime open: []const u8, middle: []const u8, comptime close: []const u8, repeat: usize) !void {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    const size = 0x400000;
    // The room for a flood needs the largest header, so everything behind it moves back.
    var json = try gpa.dupe(u8, support.jsonOf(image));
    defer gpa.free(json);
    for ([_][2][]const u8{
        .{ "\"json_size\":\"12288\"", "\"json_size\":\"4190208\"" },
        .{ "\"offset\":\"32768\"", "\"offset\":\"8388608\"" },
        .{ "\"offset\":\"524288\"", "\"offset\":\"16777216\"" },
    }) |edit| {
        const next = try std.mem.replaceOwned(u8, gpa, json, edit[0], edit[1]);
        gpa.free(json);
        json = next;
    }
    const area = try gpa.alloc(u8, size - luks.header.bin_size);
    defer gpa.free(area);
    @memset(area, 0);
    var w: std.Io.Writer = .fixed(area);
    try w.print("{s},\"extra\":[", .{json[0 .. json.len - 1]});
    for (0..repeat) |_| try w.writeAll(open);
    try w.writeAll(middle);
    for (0..repeat) |_| try w.writeAll(close);
    try w.writeAll("]}");
    var d = try luks.metadata.Document.parse(gpa, area, size);
    d.deinit();
}

test "nesting and token floods: well-formed JSON is refused past the limits and not before" {
    // The document and "extra" are two levels already.
    try parseWith("[", "", "]", 30);
    try testing.expectError(error.InvalidMetadata, parseWith("[", "", "]", 31));
    try testing.expectError(error.InvalidMetadata, parseWith("[", "", "]", 2_000_000));
    try testing.expectError(error.InvalidMetadata, parseWith("{\"a\":", "0", "}", 500_000));
    try parseWith("0,", "0", "", 65_000);
    try testing.expectError(error.InvalidMetadata, parseWith("0,", "0", "", 66_000));
    try testing.expectError(error.InvalidMetadata, parseWith("0,", "0", "", 2_000_000));
}

test "short storage at every interesting length is an error" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    for ([_]usize{ 0, 1, 511, 4095, 4096, 0x3fff, 0x4000, 0x7fff, 0x8000, 0x8000 + 512, 524287 }) |n| {
        var memory: luks.MemoryStorage = .{ .bytes = image[0..n] };
        if (luks.Volume.open(context, memory.storage())) |opened| {
            var v = opened;
            v.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

/// Open whatever this is and use everything it offers; errors are fine, crashes are not.
fn exercise(image: []u8) !void {
    var memory: luks.MemoryStorage = .{ .bytes = image };
    var v = luks.Volume.open(context, memory.storage()) catch |err| {
        return if (err == error.OutOfMemory) err else {};
    };
    defer v.deinit();
    _ = v.label();
    _ = v.uuid();
    _ = v.subsystem();
    _ = v.isDetached();
    const area = try gpa.alloc(u8, @intCast(v.binary.hdr_size - luks.header.bin_size));
    defer gpa.free(area);
    v.doc.render(area) catch {};
    if (v.layout()) |layout| {
        var lower: luks.StorageDevice = .{ .storage = memory.storage() };
        var scratch: [4096]u8 = undefined;
        if (luks.CryptDevice.init(try lower.device(512), layout, &@as([32]u8, @splat(3)), &scratch)) |made| {
            var crypt = made;
            defer crypt.deinit();
            const dev = crypt.device();
            var one: [4096]u8 = undefined;
            try dev.read(dev.sector_count - 1, one[0..dev.sector_size]);
        } else |_| {}
    } else |_| {}
}

fn mutate(pristine: []const u8, seed: u64, count: usize, result: *anyerror!void) void {
    result.* = mutateAll(pristine, seed, count);
}

fn mutateAll(pristine: []const u8, seed: u64, count: usize) !void {
    const image = try gpa.dupe(u8, pristine);
    defer gpa.free(image);
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    image[0x4000] ^= 1; // one copy is enough, and half the hashing
    const json_len = support.jsonOf(pristine).len;
    const interesting = "0123456789\"{}[]:,-e.\\\x00 abn";
    for (0..count) |_| {
        @memcpy(image[0..0x4000], pristine[0..0x4000]);
        const json = image[4096..][0..json_len];
        for (0..r.intRangeAtMost(usize, 1, 4)) |_| switch (r.uintLessThan(u8, 5)) {
            0 => json[r.uintLessThan(usize, json_len)] = interesting[r.uintLessThan(usize, interesting.len)],
            1 => json[r.uintLessThan(usize, json_len)] ^= @as(u8, 1) << r.int(u3),
            2 => { // copy a run elsewhere: duplicates and splices
                const n = r.intRangeAtMost(usize, 1, 40);
                const from = r.uintLessThan(usize, json_len - n);
                const to = r.uintLessThan(usize, json_len - n);
                std.mem.copyForwards(u8, json[to..][0..n], pristine[4096 + from ..][0..n]);
            },
            3 => { // change one digit
                const at = std.mem.indexOfAnyPos(u8, json, r.uintLessThan(usize, json_len), "0123456789") orelse continue;
                json[at] = r.intRangeAtMost(u8, '0', '9');
            },
            else => image[r.uintLessThan(usize, 512)] = r.int(u8), // binary header
        };
        support.fixChecksum(image[0..0x4000]);
        try exercise(image);
    }
}

test "mutated headers with correct checksums never crash (20000 mutants)" {
    const pristine = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(pristine);
    var threads: [4]std.Thread = undefined;
    var results: [4]anyerror!void = @splat({});
    var started: usize = 0;
    for (&threads, &results, 0..) |*t, *result, seed| {
        t.* = std.Thread.spawn(.{}, mutate, .{ pristine, seed, 5000, result }) catch break;
        started += 1;
    }
    for (threads[0..started]) |t| t.join();
    try testing.expectEqual(threads.len, started);
    for (results) |result| try result;
}

/// One fuzz input: edits to cryptsetup's metadata, or an area made from nothing.
fn fuzzMetadata(real: []const u8, smith: *testing.Smith) !void {
    var area: [0x3000]u8 = @splat(0);
    if (smith.value(u8) == 0) {
        _ = smith.slice(area[0 .. area.len - 1]);
    } else {
        @memcpy(area[0..real.len], real);
        for (0..smith.valueRangeAtMost(u8, 1, 8)) |_| {
            var piece: [24]u8 = undefined;
            const n = smith.slice(&piece);
            const at = smith.valueRangeAtMost(u16, 0, @intCast(real.len));
            @memcpy(area[at..][0..n], piece[0..n]);
        }
    }
    var d = luks.metadata.Document.parse(gpa, &area, 0x4000) catch return;
    defer d.deinit();
    // What was accepted must survive being written and changed.
    var copy = d.clone(gpa) catch |err| switch (err) {
        error.MetadataTooLarge => return,
        else => return err,
    };
    defer copy.deinit();
    try testing.expectEqual(d.keyslots.len, copy.keyslots.len);
    if (copy.keyslots.len != 0) {
        const id = copy.keyslots.items[0].id;
        try copy.removeKeyslot(id);
        try testing.expect(copy.keyslot(id) == null);
    }
}

test "fuzz: metadata" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    try testing.fuzz(support.jsonOf(image), fuzzMetadata, .{});
}

test "a digest salt of any size but 32 bytes is refused" {
    const image = try support.unpack(support.fixture_pbkdf2);
    defer gpa.free(image);
    const old = support.jsonOf(image);
    const digests = std.mem.indexOf(u8, old, "\"digests\":").?;
    const start = std.mem.indexOfPos(u8, old, digests, "\"salt\":\"").? + 8;
    const end = std.mem.indexOfScalarPos(u8, old, start, '"').?;
    for ([_][]const u8{ "", "AAAA", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" }) |salt| {
        const json = try std.mem.concat(gpa, u8, &.{ old[0..start], salt, old[end..] });
        defer gpa.free(json);
        const copy = try gpa.dupe(u8, image);
        defer gpa.free(copy);
        support.setJson(copy, json);
        var memory: luks.MemoryStorage = .{ .bytes = copy };
        try testing.expectError(error.InvalidMetadata, luks.Volume.open(context, memory.storage()));
    }
}
