//! Published vectors. Sources and hashes: src/testdata/SOURCES.md.
const std = @import("std");
const builtin = @import("builtin");
const luks = @import("zig_luks");
const testing = std.testing;
const gpa = testing.allocator;

fn unhex(buf: []u8, text: []const u8) ![]u8 {
    return std.fmt.hexToBytes(buf, text);
}

test "XTS: NIST CAVP and IEEE 1619 vectors, both directions" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("testdata/xts.txt"), '\n');
    var count: usize = 0;
    var as_sectors: usize = 0;
    while (lines.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        _ = f.next().?;
        var buf: [4][512]u8 = undefined;
        const key = try unhex(&buf[0], f.next().?);
        const tweak = try unhex(&buf[1], f.next().?);
        const pt = try unhex(&buf[2], f.next().?);
        const ct = try unhex(&buf[3], f.next().?);
        var out: [512]u8 = undefined;
        inline for (.{ std.crypto.core.aes.Aes128, std.crypto.core.aes.Aes256 }) |Aes| {
            const X = luks.xts.Xts(Aes);
            if (key.len == X.key_length) {
                const x: X = .init(key[0..X.key_length]);
                try x.crypt(true, tweak[0..16], out[0..pt.len], pt);
                try testing.expectEqualSlices(u8, ct, out[0..pt.len]);
                try x.crypt(false, tweak[0..16], out[0..pt.len], out[0..pt.len]); // in place
                try testing.expectEqualSlices(u8, pt, out[0..pt.len]);
            }
        }
        // A 512-byte unit with a number below 2^64 is exactly one plain64 sector.
        if (pt.len == 512 and std.mem.allEqual(u8, tweak[8..16], 0)) {
            const c: luks.SectorCipher = try .init(key);
            try c.sectors(true, 512, std.mem.readInt(u64, tweak[0..8], .little), &out, pt);
            try testing.expectEqualSlices(u8, ct, &out);
            as_sectors += 1;
        }
        count += 1;
    }
    try testing.expectEqual(@as(usize, 264), count);
    try testing.expect(as_sectors >= 4);
}

test "XTS: lengths that are not whole blocks, and sectors that are not sectors, are refused" {
    const x: luks.xts.Xts(std.crypto.core.aes.Aes128) = .init(&@as([32]u8, @splat(1)));
    var buf: [4096]u8 = @splat(0);
    const t: [16]u8 = @splat(0);
    for ([_]usize{ 0, 1, 15, 17, 511 }) |n| try testing.expectError(error.InvalidLength, x.crypt(true, &t, buf[0..n], buf[0..n]));
    try testing.expectError(error.InvalidLength, x.crypt(true, &t, buf[0..32], buf[0..16]));
    const c: luks.SectorCipher = try .init(&@as([32]u8, @splat(1)));
    for ([_]u32{ 0, 16, 256, 513, 1536, 8192 }) |ss| try testing.expectError(error.InvalidLength, c.sectors(true, ss, 0, &buf, &buf));
    try testing.expectError(error.InvalidLength, c.sectors(true, 4096, 0, buf[0..512], buf[0..512]));
    for ([_]usize{ 0, 16, 31, 33, 48, 63 }) |n| try testing.expectError(error.UnsupportedKeySize, luks.SectorCipher.init(buf[0..n]));
}

fn derive(kdf: luks.Kdf, password: []const u8, salt: []const u8, out: []u8) !void {
    return luks.kdf.derive(gpa, testing.io, kdf, .{}, password, salt, out);
}

test "Argon2: the reference implementation's test values" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("testdata/argon2.txt"), '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const variant = std.meta.stringToEnum(luks.Kdf.Variant, f.next().?).?;
        const time = try std.fmt.parseInt(u32, f.next().?, 10);
        const memory = try std.fmt.parseInt(u32, f.next().?, 10);
        const lanes = try std.fmt.parseInt(u32, f.next().?, 10);
        const password = f.next().?;
        const salt = f.next().?;
        // 64 MiB passes take seconds each without optimisation; the 256 KiB rows always run.
        if (memory > 256 and builtin.mode == std.builtin.OptimizeMode.Debug) continue;
        var want: [32]u8 = undefined;
        _ = try unhex(&want, f.next().?);
        const kdf: luks.Kdf = .{ .argon2 = .{ .variant = variant, .time = time, .memory_kib = memory, .lanes = lanes } };
        var got: [32]u8 = undefined;
        try derive(kdf, password, salt, &got);
        try testing.expectEqualSlices(u8, &want, &got);
        // The freestanding path, lanes in sequence, must agree.
        try luks.kdf.derive(gpa, std.Io.failing, kdf, .{}, password, salt, &got);
        try testing.expectEqualSlices(u8, &want, &got);
        count += 1;
    }
    try testing.expect(count >= 4);
}

test "Argon2: RFC 9106 section 5.2 and 5.3 (std's primitive, with secret and associated data)" {
    // LUKS2 uses neither input, so this goes to std.crypto directly: it is the primitive the
    // KDF above wraps.
    const cases = .{
        .{ .argon2i, "c814d9d1dc7f37aa13f0d77f2494bda1c8de6b016dd388d29952a4c4672b6ce8" },
        .{ .argon2id, "0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659" },
    };
    inline for (cases) |c| {
        var want: [32]u8 = undefined;
        _ = try unhex(&want, c[1]);
        var got: [32]u8 = undefined;
        try std.crypto.pwhash.argon2.kdf(gpa, &got, &@as([32]u8, @splat(1)), &@as([16]u8, @splat(2)), .{
            .t = 3,
            .m = 32,
            .p = 4,
            .secret = &@as([8]u8, @splat(3)),
            .ad = &@as([12]u8, @splat(4)),
        }, c[0], testing.io);
        try testing.expectEqualSlices(u8, &want, &got);
    }
}

test "PBKDF2: RFC 7914 section 11 (SHA-256) and RFC 6070 (SHA-1)" {
    const cases = .{
        .{ luks.Hash.sha256, 1, "passwd", "salt", "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783" },
        .{ luks.Hash.sha256, 80000, "Password", "NaCl", "4ddcd8f60b98be21830cee5ef22701f9641a4418d04c0414aeff08876b34ab56a1d425a1225833549adb841b51c9b3176a272bdebba1d078478f62b397f33c8d" },
        .{ luks.Hash.sha1, 4096, "password", "salt", "4b007901b765489abead49d926f721d065a429c1" },
        .{ luks.Hash.sha1, 4096, "passwordPASSWORDpassword", "saltSALTsaltSALTsaltSALTsaltSALTsalt", "3d2eec4fe41c849b80c8d83662c0e44a8b291a964cf2f07038" },
    };
    inline for (cases) |c| {
        var want_buf: [64]u8 = undefined;
        const want = try unhex(&want_buf, c[4]);
        var got: [64]u8 = undefined;
        try derive(.{ .pbkdf2 = .{ .hash = c[0], .iterations = c[1] } }, c[2], c[3], got[0..want.len]);
        try testing.expectEqualSlices(u8, want, got[0..want.len]);
    }
}

test "KDF costs over the limits are refused before any work" {
    const check = luks.kdf.check;
    const max = std.math.maxInt(u32);
    try testing.expectError(error.KdfLimitExceeded, check(.{ .pbkdf2 = .{ .hash = .sha256, .iterations = max } }, .{}));
    try testing.expectError(error.InvalidKdfParameters, check(.{ .pbkdf2 = .{ .hash = .sha256, .iterations = 0 } }, .{}));
    const base: luks.Kdf.Argon2 = .{ .time = 4, .memory_kib = 1024 * 1024, .lanes = 4 };
    try check(.{ .argon2 = base }, .{}); // cryptsetup's default
    var a = base;
    a.memory_kib = max;
    a.time = 1;
    try testing.expectError(error.KdfLimitExceeded, check(.{ .argon2 = a }, .{}));
    a.memory_kib = 4 * 1024 * 1024 + 1; // within the work limit, over the memory limit alone
    try testing.expectError(error.KdfLimitExceeded, check(.{ .argon2 = a }, .{}));
    a.memory_kib -= 1;
    try check(.{ .argon2 = a }, .{});
    a = base;
    a.time = max;
    try testing.expectError(error.KdfLimitExceeded, check(.{ .argon2 = a }, .{}));
    a = base;
    a.lanes = 17;
    try testing.expectError(error.KdfLimitExceeded, check(.{ .argon2 = a }, .{}));
    a = base;
    a.time = 0;
    try testing.expectError(error.InvalidKdfParameters, check(.{ .argon2 = a }, .{}));
    a = base;
    a.memory_kib = 31;
    try testing.expectError(error.InvalidKdfParameters, check(.{ .argon2 = a }, .{}));
}

test "KDF: more lanes than Argon2 defines is an error even when the caller's limits allow it" {
    const max = std.math.maxInt(u32);
    const limits: luks.kdf.Limits = .{ .argon2_memory_kib = max, .argon2_lanes = max, .argon2_work_kib = std.math.maxInt(u64) };
    const a: luks.Kdf = .{ .argon2 = .{ .time = 1, .memory_kib = 1 << 27, .lanes = 1 << 24 } };
    try testing.expectError(error.InvalidKdfParameters, luks.kdf.check(a, limits));
}

test "PBKDF2: passwords longer than a hash block, against OpenSSL" {
    // hashlib.pbkdf2_hmac(name, b"k" * n, b"0123456789abcdef" * 2, iterations, 32), OpenSSL 3.0.
    // The first takes minutes when every iteration hashes the whole password again.
    const cases = .{
        .{ luks.Hash.sha256, 65536, 20000, "093dcfcebaede0e62969782ef1c5bc3044373304092cafe76ce7f436937e57a2" },
        .{ luks.Hash.sha512, 129, 2000, "de220853d2603c2afd62e888a7d84a392fc63a2602f1c31ebef2de96aa89f00e" },
        .{ luks.Hash.@"sha3-256", 137, 1000, "e56a06c3c322d86591bb8f6febd7aabc5256ddc6a6225396a88fc10ab113ec54" },
        .{ luks.Hash.@"blake2b-512", 200, 1000, "4a3297f15fc024709f4dabb5e24454f2af02fbfc7e2b9e5a7eb6dd082f7a9876" },
    };
    inline for (cases) |c| {
        const password = try gpa.alloc(u8, c[1]);
        defer gpa.free(password);
        @memset(password, 'k');
        var want: [32]u8 = undefined;
        _ = try unhex(&want, c[3]);
        var got: [32]u8 = undefined;
        try derive(.{ .pbkdf2 = .{ .hash = c[0], .iterations = c[2] } }, password, "0123456789abcdef0123456789abcdef", &got);
        try testing.expectEqualSlices(u8, &want, &got);
    }
}
