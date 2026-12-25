//! Helpers shared by the test files.
const std = @import("std");
const luks = @import("zig_luks");
const gpa = std.testing.allocator;

pub const passphrase = "correct horse";
pub const fixture_argon2 = @embedFile("testdata/argon2id-aes256-4096.luks2.gz");
pub const fixture_pbkdf2 = @embedFile("testdata/pbkdf2-aes128-512.luks2.gz");
pub const data_offset = 524288;
pub const data_size = 16384;

/// Unpack a fixture; the caller frees it.
pub fn unpack(gz: []const u8) ![]u8 {
    var in: std.Io.Reader = .fixed(gz);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var d: std.compress.flate.Decompress = .init(&in, .gzip, &window);
    const image = try d.reader.allocRemaining(gpa, .limited(4 << 20));
    errdefer gpa.free(image);
    try std.testing.expectEqual(@as(usize, data_offset + data_size), image.len);
    return image;
}

/// What tools/make_fixtures.sh stored in the volumes: the output of `seq 1 100000`, cut.
pub fn plaintext(out: *[data_size]u8) void {
    var w: std.Io.Writer = .fixed(out);
    var n: u32 = 1;
    while (true) : (n += 1) w.print("{d}\n", .{n}) catch return; // full: what fitted is there
}

/// Reproducible bytes for tests. Never a source for real keys.
pub const TestEntropy = struct {
    rng: std.Random.DefaultCsprng,
    fail: bool = false,

    pub fn init(seed: u8) TestEntropy {
        return .{ .rng = .init(@splat(seed)) };
    }
    pub fn entropy(t: *TestEntropy) luks.Entropy {
        return .{ .ptr = t, .fillFn = fill };
    }
    fn fill(p: *anyopaque, buf: []u8) luks.Entropy.Error!void {
        const t: *TestEntropy = @ptrCast(@alignCast(p));
        if (t.fail) return error.EntropyUnavailable;
        t.rng.fill(buf);
    }
};

/// Recompute the checksums of both header copies after a test edited them, as an attacker would.
pub fn fixChecksums(image: []u8, hdr_size: usize) void {
    fixChecksum(image[0..hdr_size]);
    fixChecksum(image[hdr_size..][0..hdr_size]);
}

pub fn fixChecksum(copy: []u8) void {
    @memset(copy[448..512], 0);
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(copy, &d, .{});
    copy[448..480].* = d;
}

/// Replace the JSON of both copies of a 16 KiB header and fix the checksums.
pub fn setJson(image: []u8, json: []const u8) void {
    for ([_]usize{ 0, 0x4000 }) |at| {
        const area = image[at + 4096 .. at + 0x4000];
        @memset(area, 0);
        @memcpy(area[0..json.len], json);
    }
    fixChecksums(image, 0x4000);
}

pub fn jsonOf(image: []const u8) []const u8 {
    return std.mem.sliceTo(image[4096..0x4000], 0);
}

/// The lowest costs `SlotOptions` allows, to keep tests quick.
pub const cheap: luks.SlotOptions = .{ .kdf = .{ .argon2 = .{ .time = 4, .memory_kib = 32, .lanes = 1 } } };
