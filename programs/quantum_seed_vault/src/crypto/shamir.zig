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
    /// The secret is not the one that was split: a share is wrong, but nothing says which.
    WrongShares,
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
    /// Drawn once for all shares of a secret. Null in a share of format 1, whose data has no tag.
    set: ?[2]u8 = null,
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

    // Format 1: [1][threshold][total][index][length: 4][data][crc: 4], of the secret alone.
    // Format 2: [2][threshold][total][index][set: 2][data][crc: 4], of the secret and its tag.
    // Numbers are little-endian. The CRC-32 is of all that is before it.

    /// In format 1 for a share that has no set. The caller owns the bytes, and wipes them.
    pub fn serialize(self: *const Self, allocator: Allocator) ![]u8 {
        var header: [8]u8 = undefined;
        header[1..4].* = .{ self.threshold, self.total, self.index };
        const header_len: usize = if (self.set) |set| len: {
            header[0] = 2;
            header[4..6].* = set;
            break :len 6;
        } else len: {
            header[0] = 1;
            std.mem.writeInt(u32, header[4..8], std.math.cast(u32, self.data.len) orelse return error.InvalidSecret, .little);
            break :len 8;
        };
        const buffer = try allocator.alloc(u8, header_len + self.data.len + 4);
        @memcpy(buffer[0..header_len], header[0..header_len]);
        @memcpy(buffer[header_len..][0..self.data.len], self.data);
        const end = header_len + self.data.len;
        std.mem.writeInt(u32, buffer[end..][0..4], std.hash.Crc32.hash(buffer[0..end]), .little);
        return buffer;
    }

    /// Reads both formats.
    pub fn deserialize(allocator: Allocator, bytes: []const u8) !Self {
        // One byte of data
        if (bytes.len < 6 + 1 + 4) return error.CorruptedShare;
        const header_len: usize = switch (bytes[0]) {
            1 => 8,
            2 => 6,
            else => return error.CorruptedShare,
        };
        const least_data: usize = if (bytes[0] == 1) 1 else 1 + tag_len;
        if (bytes.len < header_len + least_data + 4) return error.CorruptedShare;
        const data = bytes[header_len .. bytes.len - 4];
        if (bytes[0] == 1 and std.mem.readInt(u32, bytes[4..8], .little) != data.len) return error.CorruptedShare;

        if (std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little) != std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]))
            return error.ChecksumMismatch;

        // The CRC covers the header too, but anybody can compute one.
        const threshold, const total, const index = bytes[1..4].*;
        if (threshold < 2 or threshold > total or index == 0 or index > total) return error.CorruptedShare;

        var share: Self = try .init(allocator, index, data, threshold, total);
        if (bytes[0] == 2) share.set = bytes[4..6].*;
        return share;
    }
};

const tag_len = 4;

/// Shared together with the secret, so that fewer shares than the threshold tell nothing of it.
fn tagOf(secret: []const u8) [tag_len]u8 {
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    defer std.crypto.secureZero(u8, std.mem.asBytes(&hash));
    hash.update("quantum-seed-vault share 2");
    hash.update(secret);
    var digest: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &digest);
    hash.final(&digest);
    return digest[0..tag_len].*;
}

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
    /// Split a secret into n shares with threshold k, in format 2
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

        const tagged = try allocator.alloc(u8, secret.len + tag_len);
        defer {
            std.crypto.secureZero(u8, tagged);
            allocator.free(tagged);
        }
        @memcpy(tagged[0..secret.len], secret);
        tagged[secret.len..][0..tag_len].* = tagOf(secret);
        var set: [2]u8 = undefined;
        try fillSecureRandom(&set);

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
        const coeffs = try allocator.alloc(u8, tagged.len * num_coeffs);
        defer {
            // Coefficients are secret material (they define the polynomial through
            // the secret) — zero before freeing.
            std.crypto.secureZero(u8, coeffs);
            allocator.free(coeffs);
        }
        try fillSecureRandom(coeffs);

        for (shares, 0..) |*share, share_idx| {
            const x: u8 = @intCast(share_idx + 1);
            const share_data = try allocator.alloc(u8, tagged.len);
            errdefer allocator.free(share_data);

            for (tagged, 0..) |secret_byte, byte_idx| {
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
                .set = set,
                .allocator = allocator,
            };
        }

        return shares;
    }

    pub const Recovered = struct {
        secret: []u8,
        /// Whether a wrong share would have been noticed. False for exactly `threshold` shares of
        /// format 1: the secret may then be a wrong one.
        checked: bool,
        allocator: Allocator,

        pub fn deinit(self: *Recovered) void {
            std.crypto.secureZero(u8, self.secret);
            self.allocator.free(self.secret);
            self.* = undefined;
        }
    };

    /// Recover the secret from at least `threshold` shares of one set. Shares that do not belong
    /// together are an error, but see `Recovered.checked`.
    pub fn combine(allocator: Allocator, shares: []const Share) !Recovered {
        if (shares.len == 0) return error.InsufficientShares;

        const first = shares[0];
        const threshold = first.threshold;
        if (threshold < 2 or threshold > first.total) return error.InvalidThreshold;
        const secret_len = std.math.sub(usize, first.data.len, if (first.set == null) 0 else tag_len) catch 0;
        if (secret_len == 0) return error.CorruptedShare;
        if (shares.len < threshold) return error.InsufficientShares;
        for (shares, 0..) |share, i| {
            if (share.index == 0 or share.index > share.total) return error.CorruptedShare;
            if (share.threshold != threshold or share.total != first.total or share.data.len != first.data.len or
                !std.meta.eql(share.set, first.set)) return error.MismatchedShares;
            for (shares[0..i]) |other| if (other.index == share.index) return error.DuplicateShare;
        }

        const enough = shares[0..threshold];
        for (shares[threshold..]) |share| {
            var different: u8 = 0;
            for (share.data, 0..) |byte, at| different |= byte ^ interpolate(enough, at, share.index);
            if (different != 0) return error.MismatchedShares;
        }

        const secret = try allocator.alloc(u8, secret_len);
        errdefer {
            std.crypto.secureZero(u8, secret);
            allocator.free(secret);
        }
        for (secret, 0..) |*byte, at| byte.* = interpolate(enough, at, 0);

        if (first.set != null) {
            var different: u8 = 0;
            for (tagOf(secret), secret_len..) |byte, at| different |= byte ^ interpolate(enough, at, 0);
            if (different != 0) return error.WrongShares;
        }
        return .{ .secret = secret, .checked = first.set != null or shares.len > threshold, .allocator = allocator };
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

/// One word for each byte. Not SLIP-39, whatever the name says: another list.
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

    /// The whole serialized share for format 2. Of a share of format 1 only the data, as it always
    /// was: its numbers have to be written down too, and no checksum is among the words.
    pub fn shareToMnemonic(allocator: Allocator, share: *const Share) ![]const []const u8 {
        if (share.data.len == 0) return error.InvalidSecret;
        if (share.set == null) return wordsOf(allocator, share.data);

        const bytes = try share.serialize(allocator);
        defer {
            std.crypto.secureZero(u8, bytes);
            allocator.free(bytes);
        }
        return wordsOf(allocator, bytes);
    }

    fn wordsOf(allocator: Allocator, bytes: []const u8) ![]const []const u8 {
        const words = try allocator.alloc([]const u8, bytes.len);
        for (words, bytes) |*word, byte| word.* = WORDLIST[byte];
        return words;
    }

    /// The share of format 2 that the words are.
    pub fn wordsToShare(allocator: Allocator, words: []const []const u8) !Share {
        const bytes = try mnemonicToShareSimple(allocator, words);
        defer {
            std.crypto.secureZero(u8, bytes);
            allocator.free(bytes);
        }
        if (bytes[0] != 2) return error.CorruptedShare;
        return Share.deserialize(allocator, bytes);
    }

    /// A share of format 1 from its words and its numbers, which are not among them.
    pub fn mnemonicToShare(allocator: Allocator, words: []const []const u8, index: u8, threshold: u8, total: u8) !Share {
        return .{
            .index = index,
            .data = try mnemonicToShareSimple(allocator, words),
            .threshold = threshold,
            .total = total,
            .allocator = allocator,
        };
    }

    /// The bytes that the words stand for.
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

    var recovered = try SSS.combine(allocator, &[_]Share{ s1, s2 });
    defer recovered.deinit();

    try std.testing.expectEqualSlices(u8, &[_]u8{0x53}, recovered.secret);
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
            var recovered = try SSS.combine(allocator, subset);
            defer recovered.deinit();
            try std.testing.expectEqualSlices(u8, secret, recovered.secret);
            try std.testing.expect(recovered.checked);
        }
        {
            const subset = shares[(cfg.n - cfg.k)..cfg.n];
            var recovered = try SSS.combine(allocator, subset);
            defer recovered.deinit();
            try std.testing.expectEqualSlices(u8, secret, recovered.secret);
            try std.testing.expect(recovered.checked);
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
        try std.testing.expect(!std.mem.eql(u8, s.data[0..secret.len], &secret));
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
        var secret = try SSS.combine(allocator, &.{ shares[a], shares[b], shares[c] });
        defer secret.deinit();
        try std.testing.expectEqualStrings("not a real seed!", secret.secret);
    };
    var secret = try SSS.combine(allocator, &shares);
    defer secret.deinit();
    try std.testing.expectEqualStrings("not a real seed!", secret.secret);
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
    const of_text = try SSS.split(allocator, text, 2, 2);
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

    var recovered = try SSS.combine(allocator, of_text);
    recovered.deinit();
    const after = seen.*;
    try std.testing.expect(std.mem.indexOf(u8, &after, text) == null);
}

fn readAll(allocator: Allocator, comptime n: usize, hex: [n][]const u8) ![n]Share {
    var shares: [n]Share = undefined;
    var buf: [64]u8 = undefined;
    for (&shares, hex) |*share, text| share.* = try Share.deserialize(allocator, try std.fmt.hexToBytes(&buf, text));
    return shares;
}

test "shares and words that the code before format 2 wrote are read" {
    // Made with commit 49ec5694: split("not a real seed!", 2, 3), serialize, shareToMnemonic.
    const allocator = std.testing.allocator;
    var shares = try readAll(allocator, 3, .{
        "01020301100000005bb949524f5b5d265213ad5b23b0d7ffe59e40f2",
        "010203021000000004d80ec43dd62ce307922123e9d41986afdef282",
        "0102030310000000310e33b613ad03a034edac0baf01aa585c27001e",
    });
    defer for (&shares) |*s| s.deinit();
    for ([_]struct { usize, usize }{ .{ 0, 1 }, .{ 0, 2 }, .{ 2, 1 } }) |pair| {
        var recovered = try SSS.combine(allocator, &.{ shares[pair[0]], shares[pair[1]] });
        defer recovered.deinit();
        try std.testing.expectEqualStrings("not a real seed!", recovered.secret);
        try std.testing.expect(!recovered.checked);
    }
    var all = try SSS.combine(allocator, &shares);
    defer all.deinit();
    try std.testing.expect(all.checked);

    var words: [16][]const u8 = undefined;
    var it = std.mem.tokenizeScalar(u8, "absent animal acoustic angler aisle anima aged animateness absurd ana advance advise anime aniline admire ample", ' ');
    for (&words) |*w| w.* = it.next().?;
    var from_words = try SLIP39.mnemonicToShare(allocator, &words, 2, 2, 3);
    defer from_words.deinit();
    try std.testing.expectEqualSlices(u8, shares[1].data, from_words.data);
    try std.testing.expectError(error.CorruptedShare, SLIP39.wordsToShare(allocator, &words));

    const again = try shares[1].serialize(allocator);
    defer allocator.free(again);
    // Nobody wrote a whole share of format 1 in words.
    const whole = try SLIP39.wordsOf(allocator, again);
    defer allocator.free(whole);
    try std.testing.expectError(error.CorruptedShare, SLIP39.wordsToShare(allocator, whole));
    try std.testing.expectEqualStrings("010203021000000004d80ec43dd62ce307922123e9d41986afdef282", &std.fmt.bytesToHex(again[0..28].*, .lower));
}

test "format 2 as computed with python-shamir-mnemonic, hashlib and zlib" {
    const allocator = std.testing.allocator;
    const hex = [3][]const u8{
        "02020301a55a8ece7cb97ca6fc3696871e8b0f84d2da9df58909517bf533",
        "02020302a55ab53664095b3775c394a15c98b1bc13cc49affd60830b32f8",
        "02020303a55a55976c9046b1fb90634a6260db5da5370599d1478a6ec0fd",
    };
    var shares = try readAll(allocator, 3, hex);
    defer for (&shares) |*s| s.deinit();
    var recovered = try SSS.combine(allocator, shares[1..]);
    defer recovered.deinit();
    try std.testing.expectEqualStrings("not a real seed!", recovered.secret);
    try std.testing.expect(recovered.checked);
    for (&shares, hex) |*share, text| {
        const bytes = try share.serialize(allocator);
        defer allocator.free(bytes);
        try std.testing.expectEqualStrings(text, &std.fmt.bytesToHex(bytes[0..30].*, .lower));
    }

    const words = try SLIP39.shareToMnemonic(allocator, &shares[0]);
    defer allocator.free(words);
    try std.testing.expectEqual(30, words.len);
    var back = try SLIP39.wordsToShare(allocator, words);
    defer back.deinit();
    try std.testing.expectEqualDeep(shares[0].set, back.set);
    try std.testing.expectEqualSlices(u8, shares[0].data, back.data);
    // Two words that changed places.
    const swapped = try allocator.dupe([]const u8, words);
    defer allocator.free(swapped);
    std.mem.swap([]const u8, &swapped[10], &swapped[11]);
    try std.testing.expectError(error.ChecksumMismatch, SLIP39.wordsToShare(allocator, swapped));
}

test "one wrong share among exactly as many as are needed is noticed" {
    const allocator = std.testing.allocator;
    const one = try SSS.split(allocator, "secret one", 2, 3);
    const two = try SSS.split(allocator, "secret two", 2, 3);
    defer for ([_][]Share{ one, two }) |shares| {
        for (shares) |*s| s.deinit();
        allocator.free(shares);
    };
    two[1].set = .{ one[0].set.?[0] ^ 1, 0 };
    try std.testing.expectError(error.MismatchedShares, SSS.combine(allocator, &.{ one[0], two[1] }));
    two[1].set = null;
    try std.testing.expectError(error.MismatchedShares, SSS.combine(allocator, &.{ one[0], two[1] }));
    two[1].set = one[0].set;
    try std.testing.expectError(error.WrongShares, SSS.combine(allocator, &.{ one[0], two[1] }));

    for (one[1].data) |*byte| {
        byte.* ^= 0x40;
        defer byte.* ^= 0x40;
        try std.testing.expectError(error.WrongShares, SSS.combine(allocator, one[0..2]));
    }

    // Too short to have a byte of secret besides the tag.
    var short = one[0..2].*;
    for (&short) |*s| s.data = s.data[0..tag_len];
    try std.testing.expectError(error.CorruptedShare, SSS.combine(allocator, &short));
    const bytes = try short[0].serialize(allocator);
    defer allocator.free(bytes);
    try std.testing.expectError(error.CorruptedShare, Share.deserialize(allocator, bytes));
}

test "each split draws the name of its set" {
    const allocator = std.testing.allocator;
    var first: ?[2]u8 = null;
    var different = false;
    for (0..8) |_| {
        const shares = try SSS.split(allocator, "abc", 2, 2);
        defer {
            for (shares) |*s| s.deinit();
            allocator.free(shares);
        }
        try std.testing.expectEqual(shares[0].set.?, shares[1].set.?);
        if (first) |f| different = different or !std.mem.eql(u8, &f, &shares[0].set.?);
        first = first orelse shares[0].set;
    }
    try std.testing.expect(different);
}
