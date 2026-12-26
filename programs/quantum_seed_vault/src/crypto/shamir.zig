//! Shamir Secret Sharing over GF(2^8), the shares' portable format, and words for their bytes
//! (not SLIP-39).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

/// Fill `buf` with cryptographically secure random bytes from the operating
/// system CSPRNG. Portable across the native (macOS) test target and the
/// Raspberry Pi (arm-linux) release target.
fn fillSecureRandom(buf: []u8) error{EntropyUnavailable}!void {
    switch (builtin.os.tag) {
        .linux => {
            var i: usize = 0;
            while (i < buf.len) {
                const rc = std.os.linux.getrandom(buf[i..].ptr, buf.len - i, 0);
                switch (std.os.linux.errno(rc)) {
                    .SUCCESS => i += rc,
                    .INTR => continue,
                    else => return error.EntropyUnavailable,
                }
            }
        },
        // macOS / *BSD: arc4random_buf is a libc CSPRNG that cannot fail.
        else => std.c.arc4random_buf(buf.ptr, buf.len),
    }
}

/// Error types for SSS operations
pub const ShamirError = error{
    InvalidThreshold,
    InsufficientShares,
    /// Shares of different sets, or one that was changed.
    MismatchedShares,
    DuplicateShare,
    CorruptedShare,
    ChecksumMismatch,
    OutOfMemory,
    InvalidSecret,
};

/// A single share of a split secret
pub const Share = struct {
    /// Share index (1-255)
    index: u8,
    /// Share data bytes
    data: []u8,
    /// Threshold required for recovery
    threshold: u8,
    /// Total shares in the set
    total: u8,
    /// Allocator used for this share
    allocator: Allocator,

    const Self = @This();

    /// Create a share from raw data
    pub fn init(allocator: Allocator, index: u8, data: []const u8, threshold: u8, total: u8) !Self {
        const owned_data = try allocator.dupe(u8, data);
        return Self{
            .index = index,
            .data = owned_data,
            .threshold = threshold,
            .total = total,
            .allocator = allocator,
        };
    }

    /// Free share memory
    pub fn deinit(self: *Self) void {
        std.crypto.secureZero(u8, self.data);
        self.allocator.free(self.data);
        self.data = &[_]u8{};
    }

    /// Serialize share to portable format
    /// Format: [version:1][threshold:1][total:1][index:1][len:4][data][crc:4]
    pub fn serialize(self: *const Self, allocator: Allocator) ![]u8 {
        const header_size = 8; // version + threshold + total + index + len(4)
        const total_size = header_size + self.data.len + 4; // + crc

        var buffer = try allocator.alloc(u8, total_size);
        errdefer allocator.free(buffer);

        var pos: usize = 0;

        // Version
        buffer[pos] = 1;
        pos += 1;

        // Threshold
        buffer[pos] = self.threshold;
        pos += 1;

        // Total
        buffer[pos] = self.total;
        pos += 1;

        // Index
        buffer[pos] = self.index;
        pos += 1;

        // Data length (little-endian)
        const len: u32 = @intCast(self.data.len);
        buffer[pos] = @truncate(len);
        buffer[pos + 1] = @truncate(len >> 8);
        buffer[pos + 2] = @truncate(len >> 16);
        buffer[pos + 3] = @truncate(len >> 24);
        pos += 4;

        // Data
        @memcpy(buffer[pos..][0..self.data.len], self.data);
        pos += self.data.len;

        // CRC32
        const crc = std.hash.Crc32.hash(buffer[0..pos]);
        buffer[pos] = @truncate(crc);
        buffer[pos + 1] = @truncate(crc >> 8);
        buffer[pos + 2] = @truncate(crc >> 16);
        buffer[pos + 3] = @truncate(crc >> 24);

        return buffer;
    }

    /// The header, one byte and the CRC.
    const min_serialized = 8 + 1 + 4;

    /// Deserialize from portable format
    pub fn deserialize(allocator: Allocator, bytes: []const u8) !Self {
        if (bytes.len < min_serialized) return error.CorruptedShare;

        var pos: usize = 0;

        // Version check
        if (bytes[pos] != 1) return error.CorruptedShare;
        pos += 1;

        const threshold = bytes[pos];
        pos += 1;

        const total = bytes[pos];
        pos += 1;

        const index = bytes[pos];
        pos += 1;

        // Data length
        const len: u32 = @as(u32, bytes[pos]) |
            (@as(u32, bytes[pos + 1]) << 8) |
            (@as(u32, bytes[pos + 2]) << 16) |
            (@as(u32, bytes[pos + 3]) << 24);
        pos += 4;

        if (len != bytes.len - pos - 4) return error.CorruptedShare;

        // Verify CRC
        const stored_crc: u32 = @as(u32, bytes[pos + len]) |
            (@as(u32, bytes[pos + len + 1]) << 8) |
            (@as(u32, bytes[pos + len + 2]) << 16) |
            (@as(u32, bytes[pos + len + 3]) << 24);
        const computed_crc = std.hash.Crc32.hash(bytes[0 .. pos + len]);
        if (stored_crc != computed_crc) return error.ChecksumMismatch;

        // The CRC covers the header too, but anybody can compute one.
        if (threshold < 2 or threshold > total or index == 0 or index > total) return error.CorruptedShare;

        // Copy data
        const data = try allocator.dupe(u8, bytes[pos..][0..len]);

        return Self{
            .index = index,
            .data = data,
            .threshold = threshold,
            .total = total,
            .allocator = allocator,
        };
    }
};

/// GF(2^8) with x^8 + x^4 + x^3 + x + 1 (0x11B). No tables: which entry of a table is read tells
/// about the operands, which are bytes of the secret, to whoever shares the cache.
pub const GF256 = struct {
    pub inline fn add(a: u8, b: u8) u8 {
        return a ^ b;
    }

    pub inline fn sub(a: u8, b: u8) u8 {
        return a ^ b;
    }

    pub fn multiply(a: u8, b: u8) u8 {
        var product: u8 = 0;
        var x = a;
        for (0..8) |i| {
            product ^= x & (0 -% ((b >> @intCast(i)) & 1));
            x = (x << 1) ^ (0x1B & (0 -% (x >> 7)));
        }
        return product;
    }

    pub fn divide(a: u8, b: u8) u8 {
        std.debug.assert(b != 0);
        // b^254, the inverse
        var inverse: u8 = 1;
        var square = b;
        for (0..7) |_| {
            square = multiply(square, square);
            inverse = multiply(inverse, square);
        }
        return multiply(a, inverse);
    }
};

/// Shamir Secret Sharing implementation
pub const SSS = struct {
    /// Split a secret into n shares with threshold k
    /// Returns array of shares - caller must free each share and the array
    pub fn split(
        allocator: Allocator,
        secret: []const u8,
        threshold: u8,
        num_shares: u8,
    ) ![]Share {
        if (threshold < 2) return error.InvalidThreshold;
        if (threshold > num_shares) return error.InvalidThreshold;
        if (secret.len == 0) return error.InvalidSecret;

        // Allocate shares. Initialize every entry to an empty slice up front so
        // the errdefer below has well-defined `data.len` for shares not yet built.
        const shares = try allocator.alloc(Share, num_shares);
        for (shares) |*s| {
            s.* = Share{
                .index = 0,
                .data = &[_]u8{},
                .threshold = threshold,
                .total = num_shares,
                .allocator = allocator,
            };
        }
        errdefer {
            for (shares) |*s| {
                if (s.data.len > 0) s.deinit();
            }
            allocator.free(shares);
        }

        // Shamir Secret Sharing: for each secret byte we need ONE polynomial of
        // degree (threshold-1),
        //   f(x) = secret_byte + a1*x + a2*x^2 + ... + a_{k-1}*x^{k-1}
        // and the SAME coefficients must be evaluated at every share's x. Drawing
        // fresh coefficients per share (the previous defect) puts each share on a
        // different polynomial, so Lagrange interpolation in combine() cannot
        // recover the secret.
        //
        // Draw all coefficients once, up front: `coeffs[byte_idx * num_coeffs + j]`
        // is a_{j+1} for secret byte `byte_idx`.
        const num_coeffs: usize = @as(usize, threshold) - 1; // threshold >= 2, so >= 1
        const coeffs = try allocator.alloc(u8, secret.len * num_coeffs);
        defer {
            // Coefficients are secret material (they define the polynomial through
            // the secret) — zero before freeing.
            std.crypto.secureZero(u8, coeffs);
            allocator.free(coeffs);
        }
        try fillSecureRandom(coeffs);

        for (shares, 0..) |*share, share_idx| {
            const x: u8 = @intCast(share_idx + 1);
            const share_data = try allocator.alloc(u8, secret.len);
            errdefer allocator.free(share_data);

            for (secret, 0..) |secret_byte, byte_idx| {
                // Evaluate the byte's polynomial at this share's x.
                var y = secret_byte;
                var x_power: u8 = x; // x^1, x^2, ...
                const base = byte_idx * num_coeffs;

                for (0..num_coeffs) |j| {
                    const coef = coeffs[base + j];
                    y = GF256.add(y, GF256.multiply(coef, x_power));
                    x_power = GF256.multiply(x_power, x);
                }

                share_data[byte_idx] = y;
            }

            share.* = Share{
                .index = x,
                .data = share_data,
                .threshold = threshold,
                .total = num_shares,
                .allocator = allocator,
            };
        }

        return shares;
    }

    /// Recover the secret from at least `threshold` shares of one set. The caller owns it, and has
    /// to wipe it. Shares that do not belong together are an error where that can be seen: in their
    /// numbers and lengths, or because there are more than `threshold` of them and one does not
    /// fit the others. With exactly `threshold` of them nothing tells a wrong share from a right
    /// one, and what comes out is not the secret.
    pub fn combine(allocator: Allocator, shares: []const Share) ![]u8 {
        if (shares.len == 0) return error.InsufficientShares;

        const first = shares[0];
        const threshold = first.threshold;
        if (threshold < 2 or threshold > first.total) return error.InvalidThreshold;
        if (first.data.len == 0) return error.CorruptedShare;
        if (shares.len < threshold) return error.InsufficientShares;
        for (shares, 0..) |share, i| {
            if (share.index == 0 or share.index > share.total) return error.CorruptedShare;
            if (share.threshold != threshold or share.total != first.total or share.data.len != first.data.len) return error.MismatchedShares;
            for (shares[0..i]) |other| if (other.index == share.index) return error.DuplicateShare;
        }

        const enough = shares[0..threshold];
        for (shares[threshold..]) |share| {
            var different: u8 = 0;
            for (share.data, 0..) |byte, at| different |= byte ^ interpolate(enough, at, share.index);
            if (different != 0) return error.MismatchedShares;
        }

        const secret = try allocator.alloc(u8, first.data.len);
        for (secret, 0..) |*byte, at| byte.* = interpolate(enough, at, 0);
        return secret;
    }

    /// The value at `x` of the polynomial through byte `at` of the shares (Lagrange).
    fn interpolate(shares: []const Share, at: usize, x: u8) u8 {
        var result: u8 = 0;
        for (shares, 0..) |share_i, i| {
            var numerator: u8 = 1;
            var denominator: u8 = 1;
            for (shares, 0..) |share_j, j| {
                if (i == j) continue;
                numerator = GF256.multiply(numerator, GF256.sub(x, share_j.index));
                denominator = GF256.multiply(denominator, GF256.sub(share_i.index, share_j.index));
            }
            result = GF256.add(result, GF256.multiply(share_i.data[at], GF256.divide(numerator, denominator)));
        }
        return result;
    }
};

/// One word for each byte of a share. Not SLIP-39, whatever the name says: another list, no
/// checksum, and not the share's number and threshold.
pub const SLIP39 = struct {
    const WORDLIST = [256][]const u8{
        "abandon",    "ability",    "about",       "above",       "absent",    "absorb",      "abstract",   "absurd",
        "access",     "accident",   "account",     "accuse",      "achieve",   "acid",        "acoustic",   "acquire",
        "across",     "act",        "action",      "active",      "activity",  "actor",       "actual",     "acuity",
        "acute",      "admire",     "admit",       "adobe",       "adopt",     "adorable",    "adore",      "adorn",
        "adult",      "advance",    "advice",      "advise",      "aerobic",   "affair",      "afford",     "afraid",
        "after",      "again",      "against",     "age",         "aged",      "agent",       "ages",       "agile",
        "aging",      "agitate",    "ago",         "agony",       "agree",     "agreed",      "agrees",     "ahead",
        "aiding",     "aim",        "aint",        "air",         "airy",      "aisle",       "ajar",       "alarm",
        "alas",       "album",      "alcohol",     "alert",       "algebra",   "alias",       "alien",      "align",
        "alike",      "alive",      "all",         "allay",       "allege",    "alley",       "alliance",   "allied",
        "allow",      "alloy",      "allure",      "ally",        "alma",      "almighty",    "almost",     "alms",
        "aloft",      "alone",      "along",       "aloof",       "aloud",     "alpha",       "already",    "also",
        "altar",      "alter",      "always",      "am",          "amateur",   "amaze",       "amazed",     "amazing",
        "ambiance",   "ambiguous",  "ambition",    "amble",       "ambrose",   "ambulance",   "amend",      "amended",
        "amends",     "amenity",    "america",     "american",    "amid",      "amidst",      "amigo",      "amine",
        "amir",       "amiss",      "amity",       "ammonia",     "amnesiac",  "amnesty",     "among",      "amongst",
        "amount",     "amour",      "amp",         "ampere",      "ampersand", "amphibian",   "ample",      "amplified",
        "amplifier",  "amplifies",  "amplify",     "amuck",       "amulet",    "amuse",       "amused",     "amusement",
        "amusing",    "an",         "ana",         "anachronism", "anaerobic", "anagram",     "anal",       "analgesic",
        "analog",     "analogue",   "analogy",     "analyses",    "analysis",  "analyst",     "analytic",   "analytical",
        "analyze",    "analyzed",   "analyzer",    "analyzes",    "analyzing", "anarchy",     "ancestor",   "ancestral",
        "ancestry",   "anchor",     "anchored",    "anchoring",   "anchovy",   "ancient",     "ancillary",  "and",
        "andante",    "andiron",    "androgynous", "android",     "anecdotal", "anecdote",    "anemia",     "anemone",
        "anesthetic", "anew",       "anfractuous", "angel",       "angelic",   "angelica",    "anger",      "angered",
        "angering",   "angers",     "angle",       "angled",      "angler",    "angles",      "angleworm",  "anglian",
        "angling",    "anglo",      "angora",      "angst",       "anguish",   "anguished",   "angular",    "angularity",
        "angulose",   "anhydride",  "anhydrous",   "anil",        "aniline",   "anility",     "anima",      "animadversion",
        "animal",     "animalcule", "animalism",   "animality",   "animalize", "animally",    "animals",    "animas",
        "animate",    "animated",   "animatedly",  "animateness", "animater",  "animates",    "animating",  "animation",
        "animator",   "anime",      "animism",     "animist",     "animistic", "animosity",   "animus",     "anion",
        "anise",      "aniseed",    "anisette",    "anisic",      "anisoic",   "anisotropic", "anisotropy", "anisyl",
        "anitchrist", "anitra",     "ank",         "ankle",       "anklebone", "anklet",      "anklets",    "anklung",
    };

    /// Convert share bytes to mnemonic words
    /// Encodes share.data as 8-bit groups, each mapped to a word index
    pub fn shareToMnemonic(allocator: Allocator, share: *const Share) ![]const []const u8 {
        if (share.data.len == 0) return error.InvalidSecret;

        // Allocate array of word strings (one per byte)
        const words = try allocator.alloc([]const u8, share.data.len);
        errdefer allocator.free(words);

        // Convert each byte to a word
        for (share.data, 0..) |byte, i| {
            words[i] = WORDLIST[byte];
        }

        return words;
    }

    /// Convert mnemonic words back to share bytes
    /// Requires metadata about the share (index, threshold, total) to reconstruct it
    pub fn mnemonicToShare(allocator: Allocator, words: []const []const u8, index: u8, threshold: u8, total: u8) !Share {
        if (words.len == 0) return error.InvalidSecret;

        const data = try mnemonicToShareSimple(allocator, words);
        return Share{
            .index = index,
            .data = data,
            .threshold = threshold,
            .total = total,
            .allocator = allocator,
        };
    }

    /// Convert mnemonic words back to share (simplified version)
    /// This version only needs the words and derives metadata from context
    pub fn mnemonicToShareSimple(allocator: Allocator, words: []const []const u8) ![]u8 {
        if (words.len == 0) return error.InvalidSecret;

        const data = try allocator.alloc(u8, words.len);
        errdefer {
            std.crypto.secureZero(u8, data);
            allocator.free(data);
        }
        for (words, data) |word, *byte| {
            byte.* = for (WORDLIST, 0..) |list_word, number| {
                if (std.mem.eql(u8, word, list_word)) break @intCast(number);
            } else return error.CorruptedShare;
        }
        return data;
    }
};

/// Secure memory operations
pub const SecureMem = struct {
    /// Zero memory before freeing
    pub fn secureZero(data: []u8) void {
        std.crypto.secureZero(u8, data);
    }

    /// Compare in constant time (timing-safe)
    pub fn secureCompare(a: []const u8, b: []const u8) bool {
        if (a.len != b.len) return false;
        var result: u8 = 0;
        for (a, b) |byte_a, byte_b| {
            result |= byte_a ^ byte_b;
        }
        return result == 0;
    }
};

// Tests
test "GF256 basic operations" {
    // Addition is XOR
    try std.testing.expectEqual(@as(u8, 0x12), GF256.add(0x10, 0x02));

    // Multiplication
    try std.testing.expectEqual(@as(u8, 0), GF256.multiply(0, 5));
    try std.testing.expect(GF256.multiply(2, 3) != 0);

    // Division: a / b * b = a
    const a: u8 = 0x53;
    const b: u8 = 0x17;
    const quotient = GF256.divide(a, b);
    try std.testing.expectEqual(a, GF256.multiply(quotient, b));
}

test "GF256 multiply matches FIPS-197 worked examples (external vector)" {
    // The field used here is GF(2^8) with the AES/Rijndael reduction polynomial
    // x^8 + x^4 + x^3 + x + 1 (0x11B) — identical to FIPS-197. The published
    // worked examples in FIPS-197 §4.2 ("Multiplication") are byte-exact external
    // vectors for GF256.multiply / xtime.
    // FIPS-197 §4.2: {57} • {83} = {c1}
    try std.testing.expectEqual(@as(u8, 0xc1), GF256.multiply(0x57, 0x83));
    // FIPS-197 §4.2: {57} • {13} = {fe}
    try std.testing.expectEqual(@as(u8, 0xfe), GF256.multiply(0x57, 0x13));
    // FIPS-197 xtime ladder for {57}: •02=ae, •04=47, •08=8e, •10=07
    try std.testing.expectEqual(@as(u8, 0xae), GF256.multiply(0x57, 0x02));
    try std.testing.expectEqual(@as(u8, 0x47), GF256.multiply(0x57, 0x04));
    try std.testing.expectEqual(@as(u8, 0x8e), GF256.multiply(0x57, 0x08));
    try std.testing.expectEqual(@as(u8, 0x07), GF256.multiply(0x57, 0x10));
    // Multiplicative identity
    try std.testing.expectEqual(@as(u8, 0x57), GF256.multiply(0x57, 0x01));
}

test "SSS combine recovers f(0) from a fixed GF(256) line (external hand-check)" {
    // Independent of split()'s RNG: construct shares that lie on a known degree-1
    // polynomial over GF(2^8) and verify Lagrange interpolation at x=0 returns the
    // secret. The share y-values are derived purely from FIPS-197 field arithmetic:
    //   f(x) = {53} + {17}·x
    //   f(1) = {53} XOR ({17}•{01}) = {53} XOR {17} = {44}
    //   f(2) = {53} XOR ({17}•{02})                    ({17}•{02}=xtime{17}={2e})
    //        = {53} XOR {2e} = {7d}
    // combine([(1,{44}),(2,{7d})]) must yield the secret {53}.
    const allocator = std.testing.allocator;
    // Sanity on the derived y-values via the (externally-anchored) field ops.
    try std.testing.expectEqual(@as(u8, 0x2e), GF256.multiply(0x17, 0x02));
    try std.testing.expectEqual(@as(u8, 0x44), GF256.add(0x53, GF256.multiply(0x17, 0x01)));
    try std.testing.expectEqual(@as(u8, 0x7d), GF256.add(0x53, GF256.multiply(0x17, 0x02)));

    var s1 = try Share.init(allocator, 1, &[_]u8{0x44}, 2, 2);
    defer s1.deinit();
    var s2 = try Share.init(allocator, 2, &[_]u8{0x7d}, 2, 2);
    defer s2.deinit();

    const recovered = try SSS.combine(allocator, &[_]Share{ s1, s2 });
    defer allocator.free(recovered);

    try std.testing.expectEqualSlices(u8, &[_]u8{0x53}, recovered);
}

test "SSS split then combine roundtrips (shared-polynomial regression)" {
    const allocator = std.testing.allocator;

    const secret = "correct horse battery staple \x00\xff\x10";

    // Try several (threshold, total) configurations.
    const configs = [_]struct { k: u8, n: u8 }{
        .{ .k = 2, .n = 3 },
        .{ .k = 3, .n = 5 },
        .{ .k = 5, .n = 5 },
        .{ .k = 2, .n = 2 },
    };

    for (configs) |cfg| {
        const shares = try SSS.split(allocator, secret, cfg.k, cfg.n);
        defer {
            for (shares) |*s| s.deinit();
            allocator.free(shares);
        }

        // Every threshold-sized subset must recover the exact secret. If shares
        // were on different polynomials (the old defect) this fails.
        // Check the first k, and the last k.
        {
            const subset = shares[0..cfg.k];
            const recovered = try SSS.combine(allocator, subset);
            defer allocator.free(recovered);
            try std.testing.expectEqualSlices(u8, secret, recovered);
        }
        {
            const subset = shares[(cfg.n - cfg.k)..cfg.n];
            const recovered = try SSS.combine(allocator, subset);
            defer allocator.free(recovered);
            try std.testing.expectEqualSlices(u8, secret, recovered);
        }
    }
}

test "SSS shares are not the raw secret (polynomial actually applied)" {
    const allocator = std.testing.allocator;
    const secret = [_]u8{ 0xde, 0xad, 0xbe, 0xef };

    const shares = try SSS.split(allocator, &secret, 3, 4);
    defer {
        for (shares) |*s| s.deinit();
        allocator.free(shares);
    }

    // With a degree-2 polynomial and non-zero coefficients (overwhelmingly likely),
    // no share's data should equal the plaintext secret.
    for (shares) |s| {
        try std.testing.expect(!std.mem.eql(u8, s.data, &secret));
        try std.testing.expect(s.index != 0);
    }
}

test "Share serialization roundtrip" {
    const allocator = std.testing.allocator;

    var share = try Share.init(allocator, 1, "test data", 3, 5);
    defer share.deinit();

    const serialized = try share.serialize(allocator);
    defer allocator.free(serialized);

    var deserialized = try Share.deserialize(allocator, serialized);
    defer deserialized.deinit();

    try std.testing.expectEqual(share.index, deserialized.index);
    try std.testing.expectEqual(share.threshold, deserialized.threshold);
    try std.testing.expectEqual(share.total, deserialized.total);
    try std.testing.expectEqualSlices(u8, share.data, deserialized.data);
}

test "shares and secret as python-shamir-mnemonic 0.3.0 has them" {
    // _interpolate() of that library through 3 points: 1, 2 and 0, where the secret is.
    const allocator = std.testing.allocator;
    var data: [5][16]u8 = undefined;
    var shares: [5]Share = undefined;
    for (&shares, &data, reference_shares, 1..) |*share, *bytes, hex, index| {
        _ = try std.fmt.hexToBytes(bytes, hex);
        share.* = .{ .index = @intCast(index), .data = bytes, .threshold = 3, .total = 5, .allocator = allocator };
    }
    for (0..5) |a| for (0..5) |b| for (0..5) |c| {
        if (a == b or b == c or a == c) continue;
        const secret = try SSS.combine(allocator, &.{ shares[a], shares[b], shares[c] });
        defer allocator.free(secret);
        try std.testing.expectEqualStrings("not a real seed!", secret);
    };
    const secret = try SSS.combine(allocator, &shares);
    defer allocator.free(secret);
    try std.testing.expectEqualStrings("not a real seed!", secret);
}

const reference_shares = [5][]const u8{
    "00112233445566778899aabbccddeeff",
    "0f1e2d3c4b5a69788796a5b4c3d2e1f0",
    "61607b2f6e2f7d6a6e632f7c6a6a6b2e",
    "6e8f3ff0aea288bb0aaf2fcda34d6b5b",
    "00f169e38bd79ca9e35aa5050af5e185",
};

test "shares that do not belong together are errors" {
    const allocator = std.testing.allocator;
    var one = [_]u8{ 1, 2, 3 };
    var two = [_]u8{ 4, 5, 6 };
    var short = [_]u8{ 4, 5 };
    const a: Share = .{ .index = 1, .data = &one, .threshold = 2, .total = 3, .allocator = allocator };
    const Case = struct { Share, anyerror };
    var cases: [6]Case = @splat(.{ .{ .index = 2, .data = &two, .threshold = 2, .total = 3, .allocator = allocator }, error.MismatchedShares });
    cases[0][0].data = &short;
    cases[1][0].threshold = 3;
    cases[2][0].total = 4;
    cases[3] = .{ a, error.DuplicateShare };
    cases[4][0].index = 0;
    cases[4][1] = error.CorruptedShare;
    cases[5][0].index = 4;
    cases[5][1] = error.CorruptedShare;
    for (cases) |case| try std.testing.expectError(case[1], SSS.combine(allocator, &.{ a, case[0] }));

    var no_threshold = a;
    no_threshold.threshold = 0;
    try std.testing.expectError(error.InvalidThreshold, SSS.combine(allocator, &.{no_threshold}));
    no_threshold.threshold = 1;
    try std.testing.expectError(error.InvalidThreshold, SSS.combine(allocator, &.{no_threshold}));
    try std.testing.expectError(error.InsufficientShares, SSS.combine(allocator, &.{a}));

    // A share too many tells that one of them is of another set.
    const shares = try SSS.split(allocator, "abc", 2, 3);
    defer {
        for (shares) |*s| s.deinit();
        allocator.free(shares);
    }
    shares[2].data[1] ^= 1;
    try std.testing.expectError(error.MismatchedShares, SSS.combine(allocator, shares));
}

test "a serialized share has its length and its numbers in range" {
    const allocator = std.testing.allocator;
    var share = try Share.init(allocator, 1, "data", 2, 3);
    defer share.deinit();
    const good = try share.serialize(allocator);
    defer allocator.free(good);

    var buf: [32]u8 = undefined;
    // Threshold, total, index; the CRC is right.
    for ([_][3]u8{ .{ 0, 3, 1 }, .{ 1, 3, 1 }, .{ 4, 3, 1 }, .{ 2, 3, 0 }, .{ 2, 3, 4 } }) |numbers| {
        const bad = buf[0..good.len];
        @memcpy(bad, good);
        bad[1..4].* = numbers;
        std.mem.writeInt(u32, bad[bad.len - 4 ..][0..4], std.hash.Crc32.hash(bad[0 .. bad.len - 4]), .little);
        try std.testing.expectError(error.CorruptedShare, Share.deserialize(allocator, bad));
    }
    // Lengths, up to one that is too large to add to on 32-bit machines such as the Pi Zero.
    for ([_]u32{ 0, 3, 5, 0x7fff_ffff, 0xffff_fff8, 0xffff_ffff }) |length| {
        const bad = buf[0..good.len];
        @memcpy(bad, good);
        std.mem.writeInt(u32, bad[4..8], length, .little);
        try std.testing.expectError(error.CorruptedShare, Share.deserialize(allocator, bad));
    }
    @memcpy(buf[0..good.len], good);
    for ([_]usize{ 0, good.len - 1, good.len + 1 }) |length| {
        try std.testing.expectError(error.CorruptedShare, Share.deserialize(allocator, buf[0..length]));
    }
}

test "words are read back as the bytes they stand for, and no others are read" {
    const allocator = std.testing.allocator;
    var all: [256]u8 = undefined;
    for (&all, 0..) |*b, i| b.* = @intCast(i);
    const share: Share = .{ .index = 1, .data = &all, .threshold = 2, .total = 3, .allocator = allocator };
    const words = try SLIP39.shareToMnemonic(allocator, &share);
    defer allocator.free(words);
    var back = try SLIP39.mnemonicToShare(allocator, words, 1, 2, 3);
    defer back.deinit();
    try std.testing.expectEqualSlices(u8, &all, back.data);
    try std.testing.expectError(error.CorruptedShare, SLIP39.mnemonicToShareSimple(allocator, &.{ "about", "anlagen" }));
}

test "freed memory holds nothing of a share or a secret" {
    // Of use in ReleaseFast and ReleaseSmall: with checks on, freed memory is overwritten anyway.
    const Static = struct {
        var buffer: [4096]u8 = undefined;
    };
    var fixed: std.heap.FixedBufferAllocator = .init(&Static.buffer);
    const allocator = fixed.allocator();
    const text = "find this if you can";

    var share = try Share.init(allocator, 1, text, 2, 3);
    share.deinit();
    const shares = try SSS.split(allocator, &@as([64]u8, @splat(0)), 2, 2);
    var kept: [2][64]u8 = undefined;
    for (shares, &kept) |*s, *k| {
        k.* = s.data[0..64].*;
        s.deinit();
    }
    // Of the secret 0 the share of x = 1 is the coefficients themselves.
    const seen: *volatile [4096]u8 = &Static.buffer;
    const copy = seen.*;
    try std.testing.expect(std.mem.indexOf(u8, &copy, text) == null);
    for (&kept) |*k| try std.testing.expect(std.mem.indexOf(u8, &copy, k[0..16]) == null);
}
