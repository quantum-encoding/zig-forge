//! zsss - Shamir Secret Sharing
//!
//! Cryptographically secure secret splitting using Shamir's Secret Sharing scheme
//! over GF(2^8). Any k-1 shares reveal nothing about the secret: no share carries a
//! function of it (see Share for the version-2 format).
//!
//! Usage:
//!   zsss split -t 3 -n 5 -i secret.bin -o shares/      # Split into 5 shares, need 3 to recover
//!   zsss combine -s share1.dat -s share3.dat -s share5.dat -o recovered.bin
//!   zsss verify -s share1.dat                          # Verify share checksum
//!
//! Security:
//!   - Uses GF(2^8) finite field arithmetic (same as SLIP-39)
//!   - Cryptographic RNG for polynomial coefficients, the digest key and the set identifier
//!   - A random set identifier per split; shares of different splits are refused
//!   - A 4-byte HMAC-SHA256 digest shared with the secret (SLIP-39's construction), checked
//!     in constant time once a threshold of shares has recovered it
//!   - Every share past the threshold must lie on the recovered polynomial
//!   - CRC32 per share for transport errors only
//!   - Constant-time field operations (branchless and table-free, slip39.gfMul)

const std = @import("std");
const crypto = std.crypto;
const mem = std.mem;
const Allocator = mem.Allocator;
const builtin = @import("builtin");
const slip39 = @import("slip39.zig");
const stego = @import("stego.zig");
const ticket = @import("ticket.zig");

/// Raised when the OS CSPRNG cannot deliver the requested entropy. Secret-
/// sharing / key-generation callers MUST propagate this and abort — never
/// proceed with a partially-filled (predictable) buffer.
pub const RandomError = error{RandomFailure};

/// Wall-clock seconds since the Unix epoch (this Zig std.time exposes only
/// duration constants, so we read CLOCK_REALTIME via libc directly). Used
/// for wire timestamps that downstream consumers already trust — never for
/// an attacker-controlled security comparison.
fn wallClockSeconds() i64 {
    if (builtin.os.tag == .windows) return @import("win_file.zig").wallClockSeconds();
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0) return 0;
    return @intCast(ts.sec);
}

/// Cross-platform cryptographic random bytes. Goes direct to the OS
/// CSPRNG — getrandom syscall on Linux (including Android, all API
/// levels), arc4random on Darwin/BSD, BCryptGenRandom on Windows,
/// /dev/urandom anywhere else.
///
/// Returns error.RandomFailure if the buffer could not be fully filled
/// (e.g. seccomp-blocked getrandom, fd-exhausted /dev/urandom). Callers
/// that use the output as secret material must NOT ignore this.
fn fillRandomBytes(buf: []u8) RandomError!void {
    switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos, .freebsd, .netbsd, .openbsd, .dragonfly => {
            // arc4random_buf cannot fail on these platforms.
            std.c.arc4random_buf(buf.ptr, buf.len);
        },
        .linux => {
            // SYS_getrandom is unconditional in Linux 3.17+ and Android
            // 7.0+; using the syscall wrapper instead of std.c.getrandom
            // avoids the libc-version gate (which excludes Android < API 28).
            var filled: usize = 0;
            while (filled < buf.len) {
                const rc = std.os.linux.getrandom(buf.ptr + filled, buf.len - filled, 0);
                if (rc == 0) return error.RandomFailure; // no progress
                if (@as(isize, @bitCast(rc)) < 0) return error.RandomFailure;
                filled += rc;
            }
        },
        .windows => if (!@import("win_random.zig").fill(buf)) return error.RandomFailure,
        .wasi => if (std.os.wasi.random_get(buf.ptr, buf.len) != .SUCCESS) return error.RandomFailure,
        else => {
            const fd = std.c.open("/dev/urandom", .{ .ACCMODE = .RDONLY }, 0);
            if (fd < 0) return error.RandomFailure;
            defer _ = std.c.close(fd);
            var filled: usize = 0;
            while (filled < buf.len) {
                const n = std.c.read(fd, buf.ptr + filled, buf.len - filled);
                if (n <= 0) return error.RandomFailure;
                filled += @intCast(n);
            }
        },
    }
}

/// GF(2^8) Finite Field Arithmetic
/// Irreducible polynomial: x^8 + x^4 + x^3 + x + 1 (0x11B), the same field as SLIP-39.
///
/// Multiplication and inversion are slip39.zig's branchless, table-free gfMul / gfInv: no
/// secret byte selects a branch or a memory address (a log/exp table indexed by share bytes
/// is a cache-timing signal), and there is no table, so nothing needs initialising and no
/// global state is shared between threads.
pub const GF256 = struct {
    /// Does nothing: the field has no tables. Kept so existing callers still compile.
    pub fn init() void {}

    /// Addition in GF(2^8) is XOR
    pub inline fn add(a: u8, b: u8) u8 {
        return a ^ b;
    }

    /// Subtraction in GF(2^8) is also XOR (same as addition)
    pub inline fn sub(a: u8, b: u8) u8 {
        return a ^ b;
    }

    /// Multiplication, constant-time in both operands.
    pub fn multiply(a: u8, b: u8) u8 {
        return slip39.gfMul(a, b);
    }

    /// Division a / b, constant-time in `a`. `b` must be non-zero; at every call site it is a
    /// product of share-index differences, which are public.
    pub fn divide(a: u8, b: u8) u8 {
        if (b == 0) @panic("GF256: division by zero");
        return slip39.gfDiv(a, b);
    }

    /// Multiplicative inverse (a^254), constant-time; `a` must be non-zero.
    pub fn inverse(a: u8) u8 {
        if (a == 0) @panic("GF256: inverse of zero");
        return slip39.gfInv(a);
    }

    /// Power: base^exp by square-and-multiply. Constant-time in `base`; the loop follows the
    /// bits of `exp`.
    pub fn power(base: u8, exp: u8) u8 {
        var result: u8 = 1;
        var square = base;
        var e = exp;
        while (e != 0) : (e >>= 1) {
            if (e & 1 != 0) result = multiply(result, square);
            square = multiply(square, square);
        }
        return result;
    }
};

/// The native share format's version byte. Only this version is read or written.
pub const SHARE_FORMAT_VERSION: u8 = 2;

/// The version byte of the format SHARE_FORMAT_VERSION replaced, which carried
/// SHA256(secret)[0..4] in every share. Such shares are refused with error.LegacyShareFormat:
/// the backup must be re-made.
pub const LEGACY_SHARE_FORMAT_VERSION: u8 = 1;

/// True for bytes that are (or claim to be) a version-1 share. Only the version byte is
/// read: a damaged old share is still reported as an old share, not as a CRC error.
pub fn isLegacyShare(bytes: []const u8) bool {
    return bytes.len > 0 and bytes[0] == LEGACY_SHARE_FORMAT_VERSION;
}

/// Bytes of the random identifier every share of one split carries.
pub const SET_ID_LEN = 16;

/// What is shared is not the secret alone but the payload
///     digest(4) || R(16) || secret,
/// where R is random and digest = HMAC-SHA256(key = R, msg = secret)[0..4] (SLIP-39's digest
/// construction). Every byte of the payload is shared with its own random polynomial, so
/// fewer than `threshold` shares reveal nothing about it, the digest included; once the
/// payload is recovered the digest is checked in constant time.
pub const DIGEST_LEN = 4;
pub const DIGEST_KEY_LEN = 16;
pub const PAYLOAD_OVERHEAD = DIGEST_LEN + DIGEST_KEY_LEN;

/// version(1) + threshold(1) + total(1) + index(1) + set_id(16) + data_len(4)
const SHARE_HEADER_LEN = 4 + SET_ID_LEN + 4;
const SHARE_CRC_LEN = 4;

/// The first DIGEST_LEN bytes of HMAC-SHA256(key = digest_key, msg = secret).
fn payloadDigest(digest_key: *const [DIGEST_KEY_LEN]u8, secret: []const u8) [DIGEST_LEN]u8 {
    var mac: [crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    defer crypto.secureZero(u8, &mac);
    crypto.auth.hmac.sha2.HmacSha256.create(&mac, secret, digest_key);
    return mac[0..DIGEST_LEN].*;
}

/// One share of a native (non-SLIP-39) split. Wire format, version 2:
///
///     version(1) = 2 | threshold(1) | total(1) | index(1) | set_id(16)
///     | data_len(4, LE) | data(data_len) | crc32(4, LE, over everything before it)
///
/// `data` is this share's y-values of the payload (see PAYLOAD_OVERHEAD), so
/// data_len = secret length + PAYLOAD_OVERHEAD. Nothing in a share is a function of the
/// secret: set_id is random, and the CRC only catches transport errors.
pub const Share = struct {
    /// Share format version; always SHARE_FORMAT_VERSION.
    version: u8 = SHARE_FORMAT_VERSION,
    /// Threshold (k) - minimum shares needed to recover
    threshold: u8,
    /// Total shares (n) created
    total_shares: u8,
    /// This share's index (1-255)
    index: u8,
    /// Random identifier from the OS CSPRNG, identical in every share of one split, so
    /// shares of different splits (even of the same secret) are refused before combining.
    set_id: [SET_ID_LEN]u8,
    /// The share data (y-values of the payload for this x-coordinate)
    data: []u8,
    /// CRC32 checksum of all above fields
    checksum: u32,

    /// Serialize share to bytes. `data` must be at most maxInt(u32) bytes (split ensures it).
    pub fn serialize(self: *const Share, allocator: Allocator) ![]u8 {
        const data_len = std.math.cast(u32, self.data.len) orelse return error.SecretTooLong;
        const buffer = try allocator.alloc(u8, SHARE_HEADER_LEN + self.data.len + SHARE_CRC_LEN);
        buffer[0] = self.version;
        buffer[1] = self.threshold;
        buffer[2] = self.total_shares;
        buffer[3] = self.index;
        @memcpy(buffer[4..][0..SET_ID_LEN], &self.set_id);
        std.mem.writeInt(u32, buffer[4 + SET_ID_LEN ..][0..4], data_len, .little);
        @memcpy(buffer[SHARE_HEADER_LEN..][0..self.data.len], self.data);
        const crc_at = SHARE_HEADER_LEN + self.data.len;
        std.mem.writeInt(u32, buffer[crc_at..][0..4], std.hash.Crc32.hash(buffer[0..crc_at]), .little);
        return buffer;
    }

    /// Deserialize share from bytes. Refuses a version-1 share (LegacyShareFormat, before
    /// anything else is checked), any other version but SHARE_FORMAT_VERSION
    /// (UnsupportedVersion), a length that does not match the bytes or is too short to hold
    /// a payload (ShareTooShort), and a CRC mismatch (ChecksumMismatch).
    pub fn deserialize(allocator: Allocator, bytes: []const u8) !Share {
        if (isLegacyShare(bytes)) return error.LegacyShareFormat;
        if (bytes.len == 0) return error.ShareTooShort;
        if (bytes[0] != SHARE_FORMAT_VERSION) return error.UnsupportedVersion;
        if (bytes.len < SHARE_HEADER_LEN + SHARE_CRC_LEN) return error.ShareTooShort;

        const data_len = std.mem.readInt(u32, bytes[4 + SET_ID_LEN ..][0..4], .little);
        // Compare against what remains, never `pos + data_len + 4`: on a 32-bit target that
        // wraps for a length near 2^32.
        if (data_len != bytes.len - SHARE_HEADER_LEN - SHARE_CRC_LEN) return error.ShareTooShort;
        if (data_len <= PAYLOAD_OVERHEAD) return error.ShareTooShort;

        const crc_at = SHARE_HEADER_LEN + data_len;
        const stored_crc = std.mem.readInt(u32, bytes[crc_at..][0..4], .little);
        if (stored_crc != std.hash.Crc32.hash(bytes[0..crc_at])) return error.ChecksumMismatch;

        return Share{
            .version = bytes[0],
            .threshold = bytes[1],
            .total_shares = bytes[2],
            .index = bytes[3],
            .set_id = bytes[4..][0..SET_ID_LEN].*,
            .data = try allocator.dupe(u8, bytes[SHARE_HEADER_LEN..][0..data_len]),
            .checksum = stored_crc,
        };
    }

    pub fn deinit(self: *Share, allocator: Allocator) void {
        // A volatile wipe: a plain @memset before free is a dead store the optimiser may drop.
        crypto.secureZero(u8, self.data);
        allocator.free(self.data);
    }
};

/// Shamir Secret Sharing implementation
pub const SSS = struct {
    /// Split a secret into n shares with threshold k (2 <= k <= n <= 255). Returns array of
    /// Share structures. A threshold of 1 is refused: every share would hold the payload, and
    /// with it the secret, in the clear.
    pub fn split(
        allocator: Allocator,
        secret: []const u8,
        threshold: u8,
        num_shares: u8,
    ) ![]Share {
        if (threshold < 2) return error.ThresholdTooLow;
        if (threshold > num_shares) return error.ThresholdExceedsShares;
        if (secret.len == 0) return error.EmptySecret;
        if (secret.len > std.math.maxInt(u32) - PAYLOAD_OVERHEAD) return error.SecretTooLong;

        // The payload digest(4) || R(16) || secret, every byte of which is shared.
        const payload = try allocator.alloc(u8, PAYLOAD_OVERHEAD + secret.len);
        defer {
            crypto.secureZero(u8, payload);
            allocator.free(payload);
        }
        const digest_key = payload[DIGEST_LEN..PAYLOAD_OVERHEAD];
        try fillRandomBytes(digest_key);
        @memcpy(payload[PAYLOAD_OVERHEAD..], secret);
        payload[0..DIGEST_LEN].* = payloadDigest(digest_key[0..DIGEST_KEY_LEN], secret);

        var set_id: [SET_ID_LEN]u8 = undefined;
        try fillRandomBytes(&set_id);

        // Allocate shares. Only shares[0..initialized] hold an allocated `data`.
        const shares = try allocator.alloc(Share, num_shares);
        var initialized: usize = 0;
        errdefer {
            for (shares[0..initialized]) |*share| share.deinit(allocator);
            allocator.free(shares);
        }

        // Initialize share metadata
        for (shares, 1..) |*share, x| {
            share.* = Share{
                .threshold = threshold,
                .total_shares = num_shares,
                .index = @intCast(x),
                .set_id = set_id,
                .data = try allocator.alloc(u8, payload.len),
                .checksum = 0,
            };
            initialized += 1;
        }

        // Allocate polynomial coefficients; coeffs[0] is a payload byte, the rest determine it.
        var coeffs = try allocator.alloc(u8, threshold);
        defer {
            crypto.secureZero(u8, coeffs);
            allocator.free(coeffs);
        }

        // Process each byte of the payload independently
        for (payload, 0..) |payload_byte, byte_idx| {
            // Build polynomial: f(x) = payload_byte + a1*x + a2*x^2 + ... + a(k-1)*x^(k-1)
            coeffs[0] = payload_byte;

            // Generate random coefficients using cryptographic RNG.
            // On RNG failure we MUST abort — proceeding would emit shares
            // from uninitialized/predictable coefficients (weak or broken).
            try fillRandomBytes(coeffs[1..]);

            // Evaluate polynomial at x = 1, 2, 3, ..., n to create shares
            for (shares) |*share| {
                share.data[byte_idx] = evaluatePolynomial(coeffs, share.index);
            }
        }

        // Compute checksums
        for (shares) |*share| {
            const serialized = try share.serialize(allocator);
            defer {
                crypto.secureZero(u8, serialized);
                allocator.free(serialized);
            }
            share.checksum = std.mem.readInt(u32, serialized[serialized.len - 4 ..][0..4], .little);
        }

        return shares;
    }

    /// Combine k or more shares to recover the secret. The first k shares determine the
    /// polynomial; every further share must lie on it, or the set is refused with
    /// InconsistentShares (a corrupt share, or one from another split), never ignored.
    pub fn combine(allocator: Allocator, shares: []const Share) ![]u8 {
        if (shares.len == 0) return error.NoShares;
        if (shares.len < shares[0].threshold) return error.InsufficientShares;

        GF256.init();

        // Verify all shares have same parameters
        const threshold = shares[0].threshold;
        const set_id = shares[0].set_id;
        const data_len = shares[0].data.len;

        // A threshold below 2 is never produced by `split` (it rejects k < 2)
        // and would make the scheme degenerate; reject it so a corrupt or
        // crafted share set can never drive the interpolation with a
        // nonsensical k.
        if (threshold < 2) return error.InsufficientShares;

        // The payload holds the digest, its key and at least one secret byte.
        if (data_len <= PAYLOAD_OVERHEAD) return error.DataLengthMismatch;

        // The x-coordinate (share index) must be a valid evaluation point.
        // `split` assigns indices 1..n; index 0 is the secret position itself
        // and never a real share. A zero index here means corrupt/foreign data.
        if (shares[0].index == 0) return error.DuplicateShareIndex;

        for (shares[1..]) |share| {
            if (share.threshold != threshold or share.total_shares != shares[0].total_shares) return error.ThresholdMismatch;
            // The set identifier is random and public; comparing it leaks nothing.
            if (!mem.eql(u8, &share.set_id, &set_id)) return error.SetIdMismatch;
            if (share.data.len != data_len) return error.DataLengthMismatch;
            if (share.index == 0) return error.DuplicateShareIndex;
        }

        // Check for duplicate x-coordinates. Two shares with the same index
        // make a Lagrange denominator factor (x_i - x_j) zero, which would
        // hit GF256.divide's division-by-zero @panic. Reject before any math.
        for (shares, 0..) |share_i, i| {
            for (shares[i + 1 ..]) |share_j| {
                if (share_i.index == share_j.index) return error.DuplicateShareIndex;
            }
        }

        // The recovered payload: digest || R || secret.
        const payload = try allocator.alloc(u8, data_len);
        defer {
            crypto.secureZero(u8, payload);
            allocator.free(payload);
        }

        // The first 'threshold' shares determine the polynomial (any k shares work).
        // shares.len >= threshold was checked above.
        const basis = shares[0..threshold];
        var weights: [std.math.maxInt(u8)]u8 = undefined;

        // Reconstruct each byte using Lagrange interpolation at x = 0
        lagrangeWeights(basis, 0, weights[0..threshold]);
        for (0..data_len) |byte_idx| {
            payload[byte_idx] = evaluateAt(basis, weights[0..threshold], byte_idx);
        }

        // Every further share must be the polynomial's value at its own index. The
        // difference is accumulated over all bytes and tested once.
        for (shares[threshold..]) |extra| {
            lagrangeWeights(basis, extra.index, weights[0..threshold]);
            var diff: u8 = 0;
            for (0..data_len) |byte_idx| {
                diff |= evaluateAt(basis, weights[0..threshold], byte_idx) ^ extra.data[byte_idx];
            }
            if (diff != 0) return error.InconsistentShares;
        }

        // The digest binds the secret to R; it is computable only from a recovered payload.
        var expected = payloadDigest(payload[DIGEST_LEN..PAYLOAD_OVERHEAD], payload[PAYLOAD_OVERHEAD..]);
        defer crypto.secureZero(u8, &expected);
        if (!crypto.timing_safe.eql([DIGEST_LEN]u8, expected, payload[0..DIGEST_LEN].*)) {
            return error.SecretVerificationFailed;
        }

        return allocator.dupe(u8, payload[PAYLOAD_OVERHEAD..]);
    }

    /// Evaluate polynomial at point x using Horner's method
    /// f(x) = c0 + c1*x + c2*x^2 + ... = c0 + x*(c1 + x*(c2 + ...))
    fn evaluatePolynomial(coeffs: []const u8, x: u8) u8 {
        var result: u8 = 0;
        var i = coeffs.len;
        while (i > 0) {
            i -= 1;
            result = GF256.add(GF256.multiply(result, x), coeffs[i]);
        }
        return result;
    }

    /// Lagrange basis values L_i(x) for the polynomial through the points at shares[i].index:
    /// L_i(x) = prod_{j!=i}( (x - x_j) / (x_i - x_j) ), written into weights[i]. Indices are
    /// public and pairwise distinct (combine checks), so no divisor is zero.
    fn lagrangeWeights(shares: []const Share, x: u8, weights: []u8) void {
        for (shares, weights, 0..) |share_i, *weight, i| {
            var numerator: u8 = 1;
            var denominator: u8 = 1;

            for (shares, 0..) |share_j, j| {
                if (i == j) continue;

                // numerator *= (x - x_j); subtraction in GF(2^8) is XOR
                numerator = GF256.multiply(numerator, GF256.sub(x, share_j.index));

                // denominator *= (x_i - x_j)
                denominator = GF256.multiply(denominator, GF256.sub(share_i.index, share_j.index));
            }

            weight.* = GF256.divide(numerator, denominator);
        }
    }

    /// The polynomial's value for one byte position: sum_i( y_i * L_i(x) ), with the L_i(x)
    /// from lagrangeWeights. Constant-time in the share bytes.
    fn evaluateAt(shares: []const Share, weights: []const u8, byte_idx: usize) u8 {
        var result: u8 = 0;
        for (shares, weights) |share, weight| {
            result = GF256.add(result, GF256.multiply(share.data[byte_idx], weight));
        }
        return result;
    }
};

// =============================================================================
// CLI Interface
// =============================================================================

const Config = struct {
    command: Command = .help,
    threshold: u8 = 3,
    num_shares: u8 = 5,
    input_file: ?[]const u8 = null,
    output_path: ?[]const u8 = null,
    share_files: std.ArrayList([]const u8) = .empty,
    hex_mode: bool = false,
    slip39_mode: bool = false,
    verbose: bool = false,

    // SLIP-39 options
    /// Passphrase that keys the Feistel encryption of the master secret. Empty
    /// string when absent, per spec ("Passphrase").
    passphrase: ?[]const u8 = null,
    /// Group configuration as "TofN[,TofN...]"; when absent a single group is
    /// derived from -t/-n.
    groups_spec: ?[]const u8 = null,
    /// Number of groups required to reconstruct the master secret.
    group_threshold: u8 = 1,
    /// PBKDF2 iteration exponent; total iterations are 10000 << e.
    iteration_exponent: u4 = 1,
    /// Extendable backup flag; new shares SHOULD set it (spec footnote 10).
    extendable: bool = true,
    allocator: Allocator = undefined,
    // Steganography options
    image_file: ?[]const u8 = null,
    password: ?[]const u8 = null,
    layer_slot: ?u8 = null, // Layer slot for multi-layer steganography (0-255)
    /// The image already holds data in other layers, and the caller knows which.
    add_layer: bool = false,

    /// Where a password or passphrase comes from when it is not an argument.
    password_from: SecretSource = .none,
    passphrase_from: SecretSource = .none,

    /// Every option given, for refusing the ones the command has no use for.
    given: std.EnumSet(Option) = .empty,

    // Ticket options
    event_id: ?[]const u8 = null,
    ticket_count: u16 = 1, // Number of tickets to create
    ticket_tier: ?[]const u8 = null,
    seat_prefix: ?[]const u8 = null, // e.g., "A-" for seats A-1, A-2, etc.
    password_length: u8 = 16, // Length of generated passwords
    /// The organizer's key pair, as `ticket keygen` writes it: signing key and public key.
    key_file: ?[]const u8 = null,
    organizer_file: ?[]const u8 = null,
    /// Unix time.
    expires_at: ?i64 = null,

    const Command = enum {
        split,
        combine,
        verify,
        stego_embed,
        stego_extract,
        ticket_keygen,
        ticket_create,
        ticket_verify,
        ticket_info,
        ticket_capacity,
        help,
        version,

        fn words(command: Command) []const u8 {
            return switch (command) {
                .stego_embed => "stego embed",
                .stego_extract => "stego extract",
                .ticket_keygen => "ticket keygen",
                .ticket_create => "ticket create",
                .ticket_verify => "ticket verify",
                .ticket_info => "ticket info",
                .ticket_capacity => "ticket capacity",
                else => @tagName(command),
            };
        }

        /// The options that mean something to this command.
        fn options(command: Command) std.EnumSet(Option) {
            return .initMany(switch (command) {
                .split => &.{ .threshold, .shares, .input, .output, .hex, .slip39, .format, .groups, .group_threshold, .iteration_exponent, .no_extendable, .passphrase, .passphrase_file, .ask_passphrase, .verbose },
                .combine => &.{ .share, .output, .slip39, .format, .passphrase, .passphrase_file, .ask_passphrase, .verbose },
                .verify => &.{ .share, .verbose },
                .stego_embed => &.{ .image, .input, .output, .layer, .add, .password, .password_file, .ask_password, .verbose },
                .stego_extract => &.{ .image, .output, .layer, .password, .password_file, .ask_password, .verbose },
                .ticket_keygen => &.{ .output, .password, .password_file, .ask_password, .verbose },
                .ticket_create => &.{ .image, .event, .key, .count, .tier, .seat_prefix, .expires, .pwd_length, .output, .password, .password_file, .ask_password, .verbose },
                .ticket_verify => &.{ .image, .organizer, .event, .password, .password_file, .ask_password, .verbose },
                .ticket_info => &.{ .image, .password, .password_file, .ask_password, .verbose },
                .ticket_capacity => &.{ .image, .verbose },
                .help, .version => &.{},
            });
        }
    };

    fn deinit(self: *Config) void {
        // Free duplicated strings
        if (self.input_file) |f| self.allocator.free(f);
        if (self.output_path) |p| self.allocator.free(p);
        if (self.image_file) |i| self.allocator.free(i);
        if (self.password) |pw| {
            // A stego or ticket password, wiped like the passphrase below.
            std.crypto.secureZero(u8, @constCast(pw));
            self.allocator.free(pw);
        }
        if (self.passphrase) |pp| {
            // The passphrase is secret material; do not leave it on the heap.
            std.crypto.secureZero(u8, @constCast(pp));
            self.allocator.free(pp);
        }
        self.password_from.deinit(self.allocator);
        self.passphrase_from.deinit(self.allocator);
        if (self.groups_spec) |g| self.allocator.free(g);
        if (self.event_id) |e| self.allocator.free(e);
        if (self.key_file) |k| self.allocator.free(k);
        if (self.organizer_file) |o| self.allocator.free(o);
        if (self.ticket_tier) |t| self.allocator.free(t);
        if (self.seat_prefix) |s| self.allocator.free(s);
        for (self.share_files.items) |s| self.allocator.free(s);
        self.share_files.deinit(self.allocator);
    }
};

const Option = enum {
    threshold,
    shares,
    input,
    output,
    share,
    image,
    password,
    password_file,
    ask_password,
    layer,
    add,
    event,
    count,
    tier,
    seat_prefix,
    pwd_length,
    key,
    organizer,
    expires,
    hex,
    slip39,
    format,
    passphrase,
    passphrase_file,
    ask_passphrase,
    groups,
    group_threshold,
    iteration_exponent,
    no_extendable,
    verbose,
};

const option_names = [_]struct { []const u8, Option }{
    .{ "-t", .threshold },                      .{ "--threshold", .threshold },
    .{ "-n", .shares },                         .{ "--shares", .shares },
    .{ "-i", .input },                          .{ "--input", .input },
    .{ "-o", .output },                         .{ "--output", .output },
    .{ "-s", .share },                          .{ "--share", .share },
    .{ "--image", .image },                     .{ "-p", .password },
    .{ "--password", .password },               .{ "--password-file", .password_file },
    .{ "--ask-password", .ask_password },       .{ "-l", .layer },
    .{ "--layer", .layer },                     .{ "--add", .add },
    .{ "-e", .event },                          .{ "--event", .event },
    .{ "-c", .count },                          .{ "--count", .count },
    .{ "--tier", .tier },                       .{ "--seat-prefix", .seat_prefix },
    .{ "--pwd-length", .pwd_length },           .{ "--hex", .hex },
    .{ "--slip39", .slip39 },                   .{ "--format", .format },
    .{ "--passphrase", .passphrase },           .{ "--passphrase-file", .passphrase_file },
    .{ "--ask-passphrase", .ask_passphrase },   .{ "--groups", .groups },
    .{ "--group-threshold", .group_threshold }, .{ "--iteration-exponent", .iteration_exponent },
    .{ "--no-extendable", .no_extendable },     .{ "-v", .verbose },
    .{ "--verbose", .verbose },                 .{ "--key", .key },
    .{ "--organizer", .organizer },             .{ "--expires", .expires },
};

/// Where to get a password that is not on the command line.
const SecretSource = union(enum) {
    none,
    ask,
    file: []const u8,

    fn deinit(self: SecretSource, allocator: Allocator) void {
        switch (self) {
            .file => |path| allocator.free(path),
            else => {},
        }
    }
};

/// Print what is wrong with the command line.
fn usage(comptime format: []const u8, args: anytype) error{Usage} {
    std.debug.print("Error: " ++ format ++ "\n", args);
    return error.Usage;
}

fn parseArgs(allocator: Allocator, init: std.process.Init) !Config {
    // initAllocator: Windows (and WASI without libc) decode the command line into
    // a buffer; elsewhere it allocates nothing. Every argument kept is duped.
    var args_iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args_iter.deinit();
    _ = args_iter.next(); // Skip program name

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    while (args_iter.next()) |arg| try args.append(allocator, arg);
    return parse(allocator, args.items);
}

/// Read a command line. Anything it does not understand, or that the command
/// has no use for, is an error: an option passed over would leave a secret less
/// protected than the person asked for.
fn parse(allocator: Allocator, args: []const []const u8) !Config {
    var config = Config{ .allocator = allocator };
    errdefer config.deinit();
    var has_command = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (mem.eql(u8, arg, "--help") or mem.eql(u8, arg, "-h")) {
            config.command = .help;
            return config;
        }
        if (mem.eql(u8, arg, "--version") or mem.eql(u8, arg, "-V")) {
            config.command = .version;
            return config;
        }
        if (arg.len < 2 or arg[0] != '-') {
            if (!has_command) {
                has_command = true;
                config.command = try parseCommand(args, &i);
            } else switch (config.command) {
                .combine, .verify => try config.share_files.append(allocator, try allocator.dupe(u8, arg)),
                else => return usage("'{s}' is not expected here", .{arg}),
            }
            continue;
        }

        const option = for (option_names) |entry| {
            if (mem.eql(u8, entry[0], arg)) break entry[1];
        } else return usage("unknown option '{s}' (see zsss --help)", .{arg});
        if (config.given.contains(option) and option != .share and option != .verbose)
            return usage("'{s}' is given twice", .{arg});
        config.given.insert(option);

        switch (option) {
            .hex => config.hex_mode = true,
            .slip39 => config.slip39_mode = true,
            .no_extendable => config.extendable = false,
            .verbose => config.verbose = true,
            .add => config.add_layer = true,
            .ask_password => config.password_from = try oneSource(config.password_from, .ask, arg),
            .ask_passphrase => config.passphrase_from = try oneSource(config.passphrase_from, .ask, arg),
            else => {
                i += 1;
                if (i == args.len) return usage("'{s}' needs a value", .{arg});
                try takeValue(&config, option, arg, args[i]);
            },
        }
    }

    try checkOptions(&config);
    return config;
}

fn parseCommand(args: []const []const u8, i: *usize) error{Usage}!Config.Command {
    const word = args[i.*];
    if (mem.eql(u8, word, "split")) return .split;
    if (mem.eql(u8, word, "combine")) return .combine;
    if (mem.eql(u8, word, "verify")) return .verify;
    const stego_word = mem.eql(u8, word, "stego");
    if (!stego_word and !mem.eql(u8, word, "ticket")) return usage("unknown command '{s}' (see zsss --help)", .{word});
    i.* += 1;
    const second = if (i.* < args.len) args[i.*] else "";
    const commands: []const struct { []const u8, Config.Command } = if (stego_word)
        &.{ .{ "embed", .stego_embed }, .{ "extract", .stego_extract } }
    else
        &.{ .{ "keygen", .ticket_keygen }, .{ "create", .ticket_create }, .{ "verify", .ticket_verify }, .{ "info", .ticket_info }, .{ "capacity", .ticket_capacity } };
    for (commands) |entry| if (mem.eql(u8, entry[0], second)) return entry[1];
    return usage("unknown command '{s} {s}' (see zsss --help)", .{ word, second });
}

fn oneSource(now: SecretSource, next: SecretSource, arg: []const u8) error{Usage}!SecretSource {
    if (now != .none) return usage("'{s}': the same secret is given in two ways", .{arg});
    return next;
}

fn takeValue(config: *Config, option: Option, arg: []const u8, value: []const u8) !void {
    const allocator = config.allocator;
    const number = struct {
        fn of(comptime T: type, name: []const u8, text: []const u8) error{Usage}!T {
            return std.fmt.parseInt(T, text, 10) catch
                usage("'{s}' needs a number from 0 to {d}, not '{s}'", .{ name, std.math.maxInt(T), text });
        }
    }.of;
    switch (option) {
        .threshold => config.threshold = try number(u8, arg, value),
        .shares => config.num_shares = try number(u8, arg, value),
        .layer => config.layer_slot = try number(u8, arg, value),
        .count => config.ticket_count = try number(u16, arg, value),
        .pwd_length => config.password_length = try number(u8, arg, value),
        .expires => config.expires_at = try number(i64, arg, value),
        .key => config.key_file = try allocator.dupe(u8, value),
        .organizer => config.organizer_file = try allocator.dupe(u8, value),
        .group_threshold => config.group_threshold = try number(u8, arg, value),
        .iteration_exponent => config.iteration_exponent = try number(u4, arg, value),
        .input => config.input_file = try allocator.dupe(u8, value),
        .output => config.output_path = try allocator.dupe(u8, value),
        .image => config.image_file = try allocator.dupe(u8, value),
        .password => config.password = try allocator.dupe(u8, value),
        .passphrase => config.passphrase = try allocator.dupe(u8, value),
        .event => config.event_id = try allocator.dupe(u8, value),
        .tier => config.ticket_tier = try allocator.dupe(u8, value),
        .seat_prefix => config.seat_prefix = try allocator.dupe(u8, value),
        .share => {
            const path = try allocator.dupe(u8, value);
            errdefer allocator.free(path);
            try config.share_files.append(allocator, path);
        },
        .password_file => {
            _ = try oneSource(config.password_from, .ask, arg);
            config.password_from = .{ .file = try allocator.dupe(u8, value) };
        },
        .passphrase_file => {
            _ = try oneSource(config.passphrase_from, .ask, arg);
            config.passphrase_from = .{ .file = try allocator.dupe(u8, value) };
        },
        .groups => {
            config.groups_spec = try allocator.dupe(u8, value);
            config.slip39_mode = true;
        },
        .format => if (mem.eql(u8, value, "slip39")) {
            config.slip39_mode = true;
        } else if (!mem.eql(u8, value, "binary") and !mem.eql(u8, value, "bin")) {
            return usage("'--format' is slip39 or binary, not '{s}'", .{value});
        },
        // The options without a value, which `parse` handles.
        .hex, .slip39, .no_extendable, .verbose, .add, .ask_password, .ask_passphrase => unreachable,
    }
}

/// Refuse options the command, or the share format chosen, does not use.
fn checkOptions(config: *const Config) error{Usage}!void {
    const command = config.command;
    var unused = config.given.differenceWith(command.options()).iterator();
    if (unused.next()) |option| {
        const name = longName(option);
        if (option == .password and (command == .split or command == .combine))
            return usage("'{s}' has no '{s}'; the option that protects shares is '--passphrase' (with --slip39)", .{ command.words(), name });
        return usage("'{s}' has no '{s}'", .{ command.words(), name });
    }
    const given = config.given;
    if (config.password != null and config.password_from != .none or config.passphrase != null and config.passphrase_from != .none)
        return usage("the same secret is given in two ways", .{});
    var stdin: usize = 0;
    for ([_]?[]const u8{ config.input_file, config.image_file, config.key_file, config.organizer_file }) |path| stdin += @intFromBool(isStdin(path));
    for (config.share_files.items) |path| stdin += @intFromBool(isStdin(path));
    for ([_]SecretSource{ config.password_from, config.passphrase_from }) |from| switch (from) {
        .file => |path| stdin += @intFromBool(isStdin(path)),
        else => {},
    };
    if (stdin > 1) return usage("'-', standard input, can be read only once", .{});
    if (command != .split) return;
    const only_slip39: std.EnumSet(Option) = .initMany(&.{ .passphrase, .passphrase_file, .ask_passphrase, .group_threshold, .iteration_exponent, .no_extendable });
    var misplaced = given.intersectWith(only_slip39).iterator();
    if (!config.slip39_mode) if (misplaced.next()) |option|
        return usage("'{s}' works only with --slip39; the binary format would ignore it", .{longName(option)});
    if (config.slip39_mode and config.hex_mode) return usage("'--hex' is for the binary format; SLIP-39 shares are words", .{});
    if (config.groups_spec != null and (given.contains(.threshold) or given.contains(.shares)))
        return usage("'--groups' sets the thresholds and counts itself; leave out -t and -n", .{});
}

fn isStdin(path: ?[]const u8) bool {
    return if (path) |p| mem.eql(u8, p, "-") else false;
}

fn longName(option: Option) []const u8 {
    for (option_names) |entry| if (entry[1] == option and mem.startsWith(u8, entry[0], "--")) return entry[0];
    return "";
}

/// Read the password and passphrase that are not on the command line.
fn getSecrets(config: *Config) !void {
    // A new secret is typed twice: a slip would lock it away for good.
    const making = config.command == .split or config.command == .stego_embed or config.command == .ticket_keygen;
    if (config.password_from != .none) config.password = try getSecret(config.allocator, config.password_from, if (config.command == .ticket_keygen or config.command == .ticket_create) "Password of the organizer's key" else "Password", making);
    if (config.passphrase_from != .none) config.passphrase = try getSecret(config.allocator, config.passphrase_from, "Passphrase", making);
    if (config.given.contains(.password) or config.given.contains(.passphrase))
        std.debug.print("Note: other users of this computer can see what is on a command line. " ++
            "--ask-password, --password-file and their --…passphrase forms keep it off.\n", .{});
    if (!making) return;
    for ([_]?[]const u8{ config.password, config.passphrase }) |secret| if (secret) |text| if (text.len == 0)
        return usage("the password is empty and would protect nothing", .{});
}

fn getSecret(allocator: Allocator, source: SecretSource, what: []const u8, twice: bool) ![]const u8 {
    switch (source) {
        .none => unreachable,
        .file => |path| {
            const data = readFileAlloc(allocator, path, 4096) catch |err| {
                std.debug.print("Error reading '{s}': {t}\n", .{ path, err });
                return err;
            };
            defer wipeFree(allocator, data);
            // The line break an editor or echo puts at the end is no part of it.
            var text: []const u8 = data;
            if (mem.endsWith(u8, text, "\n")) text = text[0 .. text.len - 1];
            if (mem.endsWith(u8, text, "\r")) text = text[0 .. text.len - 1];
            return allocator.dupe(u8, text);
        },
        .ask => {
            var first: [prompt.max_len]u8 = undefined;
            defer crypto.secureZero(u8, &first);
            const text = try askOrSay(what, "", &first);
            if (twice) {
                var second: [prompt.max_len]u8 = undefined;
                defer crypto.secureZero(u8, &second);
                if (!mem.eql(u8, text, try askOrSay(what, " again", &second))) {
                    std.debug.print("Error: the two do not match\n", .{});
                    return error.Mismatch;
                }
            }
            return allocator.dupe(u8, text);
        },
    }
}

fn askOrSay(what: []const u8, again: []const u8, buf: *[prompt.max_len]u8) ![]const u8 {
    return prompt.ask(what, again, buf) catch |err| {
        std.debug.print("Error: {s}\n", .{switch (err) {
            error.NoTerminal => "there is no terminal to ask on; use a password file",
            error.TooLong => "that is too long",
            error.Canceled => "canceled",
            error.NotText => "that key gives no character that a password can hold",
        }});
        return err;
    };
}

// =============================================================================
// File I/O Helpers (Zig 0.16 compatible). POSIX here; Windows in win_file.zig,
// with the same no-symlink-following guarantee.
// =============================================================================

const win_file = @import("win_file.zig");
const prompt = @import("prompt.zig");
const Watch = @import("interrupt.zig").Watch;

/// Wipe and free bytes that may be a secret or a share.
fn wipeFree(allocator: Allocator, bytes: []u8) void {
    crypto.secureZero(u8, bytes);
    allocator.free(bytes);
}

/// The whole file, or an error: a file that cannot be read to its end is never
/// returned as if it ended there. No copy of its bytes is left behind.
fn readFileAlloc(allocator: Allocator, path: []const u8, max_size: usize) ![]u8 {
    var file = if (builtin.os.tag == .windows)
        try win_file.Reader.open(allocator, path)
    else
        try PosixReader.open(allocator, path);
    defer file.close();

    var buffer = try allocator.alloc(u8, 4096);
    defer wipeFree(allocator, buffer);
    var len: usize = 0;
    while (true) {
        if (len == buffer.len) {
            const larger = try allocator.alloc(u8, buffer.len * 2);
            @memcpy(larger[0..len], buffer);
            wipeFree(allocator, buffer);
            buffer = larger;
        }
        const n = try file.read(buffer[len..]);
        if (n == 0) return allocator.dupe(u8, buffer[0..len]);
        len += n;
        if (len > max_size) return error.FileTooBig;
    }
}

/// Which file it is, whatever its name becomes. Null where the system is not asked.
const FileId = struct { device: u64, inode: u64 };

/// Write a file that must not exist yet, for its owner's eyes only. An existing
/// one, a link included, is error.FileExists and stays as it is: it may be the
/// last copy of another share. A file that cannot be written whole is removed.
/// Only the last part of `path` is protected from links; folders on the way are
/// followed.
fn createFile(allocator: Allocator, path: []const u8, data: []const u8) !?FileId {
    if (builtin.os.tag != .windows) return posixCreateFile(allocator, path, data);
    try win_file.createFile(allocator, path, data);
    return null;
}

/// Whether something, even a link to nothing, has this name.
fn nameTaken(allocator: Allocator, path: []const u8) !bool {
    if (builtin.os.tag == .windows) return win_file.nameTaken(allocator, path);
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    // NONBLOCK: opening a pipe does not wait for the other end.
    const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true }, @as(std.c.mode_t, 0));
    if (fd >= 0) {
        _ = std.c.close(fd);
        return true;
    }
    return switch (std.c.errno(fd)) {
        // No such name, or none possible: creating it says what is wrong.
        .NOENT, .NOTDIR, .NAMETOOLONG => false,
        else => true,
    };
}

/// Remove a file this program made. False when it is still there, or when another
/// file has its name by now, which stays.
fn removeFile(allocator: Allocator, path: []const u8, id: ?FileId) bool {
    if (builtin.os.tag == .windows) return win_file.removeFile(allocator, path);
    const path_z = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(path_z);
    if (id) |made| {
        const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true }, @as(std.c.mode_t, 0));
        if (fd < 0) return std.c.errno(fd) == .NOENT;
        defer _ = std.c.close(fd);
        const now = fileId(fd) orelse return false;
        if (now.device != made.device or now.inode != made.inode) return false;
    }
    return std.c.unlink(path_z.ptr) == 0;
}

fn fileId(fd: std.c.fd_t) ?FileId {
    if (comptime builtin.os.tag.isDarwin()) {
        var stat: std.c.Stat = undefined;
        if (std.c.fstat(fd, &stat) != 0) return null;
        return .{ .device = @as(u32, @bitCast(stat.dev)), .inode = stat.ino };
    }
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &stat)) != .SUCCESS) return null;
        return .{ .device = @as(u64, stat.dev_major) << 32 | stat.dev_minor, .inode = stat.ino };
    }
    return null;
}

/// On a Mac, a folder can hand every new file in it to other people through an
/// access control list, whatever the file's mode says. These make files and folders
/// that take nothing from it, from their first moment.
const mac_acl = struct {
    const Property = enum(c_int) { mode = 4, acl = 5 };
    const no_inherit = 1 << 17;
    extern "c" fn acl_init(c_int) ?*anyopaque;
    extern "c" fn acl_free(*anyopaque) c_int;
    extern "c" fn acl_get_flagset_np(*anyopaque, *?*anyopaque) c_int;
    extern "c" fn acl_add_flag_np(?*anyopaque, c_int) c_int;
    extern "c" fn filesec_init() ?*anyopaque;
    extern "c" fn filesec_free(*anyopaque) void;
    extern "c" fn filesec_set_property(*anyopaque, Property, *const anyopaque) c_int;
    extern "c" fn openx_np([*:0]const u8, c_int, ?*anyopaque) c_int;
    extern "c" fn mkdirx_np([*:0]const u8, ?*anyopaque) c_int;

    const Security = struct {
        acl: *anyopaque,
        filesec: *anyopaque,

        fn init(mode: std.c.mode_t) error{OutOfMemory}!Security {
            const acl = acl_init(0) orelse return error.OutOfMemory;
            errdefer _ = acl_free(acl);
            const filesec = filesec_init() orelse return error.OutOfMemory;
            errdefer filesec_free(filesec);
            var flags: ?*anyopaque = null;
            if (acl_get_flagset_np(acl, &flags) != 0 or acl_add_flag_np(flags, no_inherit) != 0 or
                filesec_set_property(filesec, .mode, &mode) != 0 or
                filesec_set_property(filesec, .acl, @ptrCast(&acl)) != 0) return error.OutOfMemory;
            return .{ .acl = acl, .filesec = filesec };
        }

        fn deinit(self: Security) void {
            filesec_free(self.filesec);
            _ = acl_free(self.acl);
        }
    };

    /// A disk without such lists, whose folders have none to hand on.
    fn noLists(errno: std.c.E) bool {
        return errno == .OPNOTSUPP or errno == .INVAL;
    }
};

const is_mac = builtin.os.tag == .macos;

fn posixOpenNew(path: [*:0]const u8) error{OutOfMemory}!std.c.fd_t {
    // EXCL refuses every existing name, a planted symlink included.
    const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true };
    if (is_mac) {
        const security: mac_acl.Security = try .init(0o600);
        defer security.deinit();
        const fd = mac_acl.openx_np(path, @bitCast(flags), security.filesec);
        if (fd >= 0 or !mac_acl.noLists(std.c.errno(fd))) return fd;
    }
    return std.c.open(path, flags, @as(std.c.mode_t, 0o600));
}

fn makeDirectory(allocator: Allocator, path: []const u8) !void {
    return if (builtin.os.tag == .windows)
        win_file.makeDirectory(allocator, path)
    else
        posixMakeDirectory(allocator, path);
}

const PosixReader = struct {
    fd: std.c.fd_t,

    fn open(allocator: Allocator, path: []const u8) !PosixReader {
        const path_z = try allocator.dupeSentinel(u8, path, 0); // dupeZ is gone in Zig 0.17; dupeSentinel exists on 0.16 too
        defer allocator.free(path_z);
        // NOFOLLOW: refuse to read through a symlink planted at the input path. "-"
        // is standard input.
        if (mem.eql(u8, path, "-")) return .{ .fd = 0 };
        const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, @as(std.c.mode_t, 0));
        if (fd < 0) return switch (std.c.errno(fd)) {
            .NOENT, .NOTDIR => error.FileNotFound,
            .ACCES, .PERM => error.NoPermission,
            .LOOP => error.IsSymbolicLink,
            else => error.OpenFailed,
        };
        return .{ .fd = fd };
    }

    fn close(self: *PosixReader) void {
        if (self.fd != 0) _ = std.c.close(self.fd);
    }

    fn read(self: *PosixReader, buffer: []u8) error{ReadFailed}!usize {
        while (true) {
            const n = std.c.read(self.fd, buffer.ptr, buffer.len);
            if (n >= 0) return @intCast(n);
            if (std.c.errno(n) != .INTR) return error.ReadFailed;
        }
    }
};

fn posixCreateFile(allocator: Allocator, path: []const u8, data: []const u8) !?FileId {
    const path_z = try allocator.dupeSentinel(u8, path, 0); // dupeZ is gone in Zig 0.17; dupeSentinel exists on 0.16 too
    defer allocator.free(path_z);

    const fd = try posixOpenNew(path_z.ptr);
    if (fd < 0) return if (std.c.errno(fd) == .EXIST) error.FileExists else error.CreateFileFailed;
    writeWhole(fd, data) catch |err| {
        const id = fileId(fd);
        _ = std.c.close(fd);
        _ = removeFile(allocator, path, id);
        return err;
    };
    // Not before the data: on FAT and exFAT, macOS gives a file another number with
    // its first bytes.
    const id = fileId(fd);
    if (std.c.close(fd) != 0) {
        _ = removeFile(allocator, path, id);
        return error.WriteFailed;
    }
    return id;
}

fn writeWhole(fd: std.c.fd_t, data: []const u8) error{WriteFailed}!void {
    var written: usize = 0;
    while (written < data.len) {
        const n = std.c.write(fd, data.ptr + written, data.len - written);
        if (n < 0 and std.c.errno(n) == .INTR) continue;
        if (n <= 0) return error.WriteFailed;
        written += @intCast(n);
    }
    if (std.c.fsync(fd) != 0) return error.WriteFailed;
}

/// Have the names in a folder outlast a power failure, and on a Mac also what the
/// drive itself still holds back. The files in it have been flushed to the drive.
/// False where that cannot be done.
fn flushFolder(allocator: Allocator, path: []const u8) !bool {
    // Windows has no such call; its file systems keep a journal of names.
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return true;
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, @as(std.c.mode_t, 0));
    // A folder one may write in but not read cannot be flushed.
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    const full_fsync = 51; // F_FULLFSYNC
    if (comptime builtin.os.tag.isDarwin()) if (std.c.fcntl(fd, full_fsync, @as(c_int, 0)) == 0) return true;
    const result = std.c.fsync(fd);
    return if (result == 0) true else switch (std.c.errno(result)) {
        // Some network and foreign file systems have no flush for folders.
        .INVAL, .OPNOTSUPP, .ACCES, .PERM, .BADF => false,
        else => error.WriteFailed,
    };
}

extern "c" fn mkdir(path: [*:0]const u8, mode: std.c.mode_t) c_int;

fn posixMakeDirectory(allocator: Allocator, path: []const u8) !void {
    const path_z = try allocator.dupeSentinel(u8, path, 0); // dupeZ is gone in Zig 0.17; dupeSentinel exists on 0.16 too
    defer allocator.free(path_z);

    var result: c_int = -1;
    if (is_mac) {
        const security: mac_acl.Security = try .init(0o700);
        defer security.deinit();
        result = mac_acl.mkdirx_np(path_z.ptr, security.filesec);
        if (result != 0 and mac_acl.noLists(std.c.errno(result))) result = mkdir(path_z.ptr, 0o700);
    } else result = mkdir(path_z.ptr, 0o700);
    if (result != 0) {
        const err = std.c.errno(result);
        // Ignore EEXIST (directory already exists)
        if (err != .EXIST) return error.MkdirFailed;
    }
}

/// Files written together: all of them, each new, or none.
const FileSet = struct {
    allocator: Allocator,
    paths: std.ArrayList([]u8) = .empty,
    contents: std.ArrayList([]u8) = .empty,

    fn deinit(self: *FileSet) void {
        for (self.paths.items) |p| self.allocator.free(p);
        for (self.contents.items) |c| wipeFree(self.allocator, c);
        self.paths.deinit(self.allocator);
        self.contents.deinit(self.allocator);
    }

    /// Takes over `data`, also when it fails.
    fn add(self: *FileSet, path: []const u8, data: []u8) !void {
        self.contents.append(self.allocator, data) catch |err| {
            wipeFree(self.allocator, data);
            return err;
        };
        const copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(copy);
        try self.paths.append(self.allocator, copy);
    }

    /// Write the files, read them back, and have them outlast a power failure. A signal
    /// to end is heeded between two files, when what was written can be removed.
    fn write(self: *const FileSet) !void {
        var taken: usize = 0;
        for (self.paths.items) |path| if (try nameTaken(self.allocator, path)) {
            std.debug.print("Error: '{s}' exists already\n", .{path});
            taken += 1;
        };
        if (taken > 0) {
            std.debug.print("Nothing was written: an existing file is never replaced. Choose another place, or move it away yourself. " ++
                "If zsss was stopped while it wrote these, the set is not complete: do not rely on it.\n", .{});
            return error.FileExists;
        }
        const made = try self.allocator.alloc(?FileId, self.paths.items.len);
        defer self.allocator.free(made);
        var watch: Watch = .start();
        defer watch.stop();
        var written: usize = 0;
        self.writeAll(&watch, made, &written) catch |err| {
            var kept: usize = 0;
            for (self.paths.items[0..written], made[0..written]) |path, id| if (!removeFile(self.allocator, path, id)) {
                std.debug.print("Error: '{s}' could not be removed again, or is another file by now. Look at it yourself.\n", .{path});
                kept += 1;
            };
            if (err == error.Interrupted) std.debug.print("Stopped.\n", .{});
            if (kept == 0) std.debug.print("Nothing was kept.\n", .{});
            return err;
        };
    }

    fn writeAll(self: *const FileSet, watch: *const Watch, made: []?FileId, written: *usize) !void {
        for (self.paths.items, self.contents.items, made) |path, data, *id| {
            if (watch.seen()) return error.Interrupted;
            id.* = createFile(self.allocator, path, data) catch |err| {
                std.debug.print("Error writing '{s}': {t}\n", .{ path, err });
                return err;
            };
            written.* += 1;
        }
        for (self.paths.items, self.contents.items) |path, data| {
            if (watch.seen()) return error.Interrupted;
            const back = readFileAlloc(self.allocator, path, data.len) catch |err| {
                std.debug.print("Error reading '{s}' back: {t}\n", .{ path, err });
                return err;
            };
            defer wipeFree(self.allocator, back);
            if (!mem.eql(u8, back, data)) {
                std.debug.print("Error: '{s}' reads back different\n", .{path});
                return error.ReadBackFailed;
            }
        }
        var flushed = true;
        for (self.paths.items, 0..) |path, i| {
            const folder = std.fs.path.dirname(path) orelse ".";
            if (i > 0 and mem.eql(u8, folder, std.fs.path.dirname(self.paths.items[i - 1]) orelse ".")) continue;
            // The folder above holds this one's name, which may be new.
            for ([_][]const u8{ folder, std.fs.path.dirname(folder) orelse "." }, 0..) |f, above| {
                const done = flushFolder(self.allocator, f) catch |err| {
                    std.debug.print("Error: the folder '{s}' cannot be flushed to the disk\n", .{f});
                    return err;
                };
                if (above == 0 and !done) flushed = false;
            }
        }
        if (!flushed) std.debug.print("Note: this folder cannot be flushed to the disk. Eject the disk or shut down properly before you rely on these files.\n", .{});
        if (watch.seen()) return error.Interrupted;
    }
};

/// Write one result, as FileSet does.
fn writeResult(allocator: Allocator, path: []const u8, data: []const u8) !void {
    var set: FileSet = .{ .allocator = allocator };
    defer set.deinit();
    try set.add(path, try allocator.dupe(u8, data));
    try set.write();
}

/// Refuse a result that cannot be stored before anything is done for it.
fn requireFree(allocator: Allocator, path: []const u8) !void {
    if (!try nameTaken(allocator, path)) return;
    std.debug.print("Error: '{s}' exists already. An existing file is never replaced: choose another name with -o.\n", .{path});
    return error.FileExists;
}

/// A native share file's bytes: as they are, or decoded when the file holds the
/// hex digits `split --hex` writes. Never ambiguous: a share starts with its
/// version byte, 1 or 2, which is no digit. The result is the caller's.
fn shareBytes(allocator: Allocator, contents: []const u8) ![]u8 {
    const text = mem.trim(u8, contents, " \t\r\n");
    const hex = text.len >= 2 and text.len % 2 == 0 and for (text) |c| {
        if (!std.ascii.isHex(c)) break false;
    } else true;
    if (!hex) return allocator.dupe(u8, contents);
    const bytes = try allocator.alloc(u8, text.len / 2);
    errdefer wipeFree(allocator, bytes);
    _ = try std.fmt.hexToBytes(bytes, text);
    return bytes;
}

fn printHelp() void {
    const help =
        \\zsss - Shamir Secret Sharing & Event Tickets
        \\
        \\Split secrets into shares using Shamir's Secret Sharing scheme.
        \\Create signed event tickets, up to 256 in one image.
        \\
        \\USAGE:
        \\  zsss split -t <threshold> -n <shares> -i <input> -o <output_dir> [--slip39]
        \\  zsss combine -s <share1> -s <share2> ... -o <output>
        \\  zsss verify -s <share>
        \\  zsss stego embed --image <png> -i <data> -o <output.png> [-p password] [-l layer]
        \\  zsss stego extract --image <png> -o <output> [-p password] [-l layer]
        \\  zsss ticket keygen -o <name> --ask-password
        \\  zsss ticket create --image <png> --event <id> --key <name.key> -c <count> -o <output>
        \\  zsss ticket verify --image <png> --organizer <name.pub> [--event <id>] --ask-password
        \\  zsss ticket info --image <png> --ask-password
        \\  zsss ticket capacity --image <png>
        \\
        \\COMMANDS:
        \\  split            Split a secret into n shares with threshold k
        \\  combine          Recover secret from k or more shares
        \\  verify           Verify share integrity (checksum)
        \\  stego embed      Embed data into a PNG image using LSB steganography
        \\  stego extract    Extract hidden data from a PNG image
        \\  ticket keygen    Make an organizer's key: <name>.key signs tickets and is
        \\                   protected by a password, <name>.pub checks them
        \\  ticket create    Sign tickets and hide them in an image (up to 256)
        \\  ticket verify    Check a ticket: signature, event and expiry
        \\  ticket info      Show what a ticket says, without checking it
        \\  ticket capacity  Check how many tickets an image can hold
        \\
        \\Files are written for their owner only, and an existing file is never replaced.
        \\On a disk without permissions (FAT, exFAT), whoever has the disk can read them.
        \\
        \\OPTIONS:
        \\  -t, --threshold <k>   Minimum shares needed to recover (default: 3)
        \\  -n, --shares <n>      Total number of shares to create (default: 5)
        \\  -i, --input <file>    Input secret file (or data to embed for stego)
        \\  -o, --output <path>   Output file or directory
        \\  -s, --share <file>    Share file (can be repeated)
        \\  --image <png>         PNG image file (for steganography/tickets)
        \\  --ask-password        Ask for the password on the terminal
        \\  --password-file <f>   Read the password from a file ("-": standard input)
        \\  -p, --password <pwd>  The password itself; other users of the computer can
        \\                        see it there
        \\  --add                 The image already holds data in other layers
        \\  -l, --layer <0-255>   Layer slot for multi-layer embedding
        \\  -e, --event <id>      Event identifier for tickets
        \\  -c, --count <n>       Number of tickets to create (max 256)
        \\  --tier <name>         Ticket tier (e.g., "VIP", "General")
        \\  --seat-prefix <str>   Seat prefix (e.g., "A-" for A-1, A-2, ...)
        \\  --key <file>          The organizer's key that signs tickets; the password
        \\                        options open it
        \\  --organizer <file>    The organizer's public key that checks tickets
        \\  --expires <time>      Tickets are valid before this Unix time
        \\  --pwd-length <n>      Length of the tickets' passwords (default: 16, least: 12)
        \\  --hex                 Write shares as hex digits; combine and verify read
        \\                        both forms
        \\  -v, --verbose         Verbose output
        \\  -h, --help            Show this help
        \\  -V, --version         Show version
        \\
        \\SLIP-39 OPTIONS (interoperable mnemonic shares):
        \\  --slip39              Use SLIP-0039 mnemonic shares instead of the
        \\                        binary format. On combine this is detected
        \\                        automatically from the share files.
        \\  --ask-passphrase      Ask for the passphrase on the terminal
        \\  --passphrase-file <f> Read it from a file ("-": standard input)
        \\  --passphrase <str>    Passphrase encrypting the master secret
        \\                        (printable ASCII only). Must match on recovery;
        \\                        a wrong passphrase yields a different secret
        \\                        with no error, by design.
        \\  --groups <spec>       Multi-group config, e.g. "1of1,3of5,2of3".
        \\                        Implies --slip39. Without it a single group is
        \\                        built from -t/-n.
        \\  --group-threshold <k> Groups required to recover (default: 1)
        \\  --iteration-exponent <e>
        \\                        PBKDF2 iteration exponent 0-15; total
        \\                        iterations are 10000 << e (default: 1)
        \\  --no-extendable       Clear the extendable backup flag, binding the
        \\                        identifier into the encryption salt (only for
        \\                        matching pre-2023 share sets)
        \\
        \\EXAMPLES:
        \\  # Split seed.bin into 5 shares, need 3 to recover
        \\  zsss split -t 3 -n 5 -i seed.bin -o ./shares/
        \\
        \\  # Recover using any 3 shares
        \\  zsss combine -s shares/share-1.sss -s shares/share-3.sss -s shares/share-5.sss -o recovered.bin
        \\
        \\  # Hide a share inside a PNG image
        \\  zsss stego embed --image vacation.png -i shares/share-1.sss -o photo1.png --ask-password
        \\
        \\  # Extract hidden share from PNG
        \\  zsss stego extract --image photo1.png -o extracted.sss --ask-password
        \\
        \\  # SLIP-39: 3-of-5 mnemonic shares of a BIP-32 seed, with a passphrase
        \\  zsss split --slip39 -t 3 -n 5 -i seed.bin -o ./shares/ --ask-passphrase
        \\
        \\  # SLIP-39: two of three groups, each with its own member threshold
        \\  zsss split --groups "1of1,3of5,2of3" --group-threshold 2 -i seed.bin -o ./shares/
        \\
        \\  # SLIP-39: recover (format detected from the files)
        \\  zsss combine -s shares/share-1.slip39 -s shares/share-3.slip39 \
        \\    -s shares/share-5.slip39 -o seed.bin --ask-passphrase
        \\
        \\  # Make the organizer's key once, then 100 tickets, each with its own password
        \\  zsss ticket keygen -o organizer --ask-password
        \\  zsss ticket create --image poster.png --event "CONCERT-2026" -c 100 \\
        \\    --key organizer.key --ask-password -o concert_tickets
        \\
        \\  # Check a ticket at the door
        \\  zsss ticket verify --image concert_tickets.png --event "CONCERT-2026" \\
        \\    --organizer organizer.pub --ask-password
        \\
        \\  # Check image capacity before creating tickets
        \\  zsss ticket capacity --image poster.png
        \\
        \\  # Create VIP tickets with seat assignments
        \\  zsss ticket create --image vip_poster.png --event "VIP-2026" -c 50 --tier VIP --seat-prefix "VIP-" \\
        \\    --key organizer.key --ask-password -o vip_tickets
        \\
        \\TICKET SYSTEM:
        \\  - One image holds up to 256 unique tickets (one per layer)
        \\  - Each attendee gets a unique password to access their ticket
        \\  - Image can be shared publicly; only password holders can use it
        \\  - Checking a ticket works offline, with the organizer's public key
        \\  - A password can be passed on: the door must note each ticket ID it lets in
        \\
        \\SECURITY:
        \\  - Uses GF(2^8) finite field (same as SLIP-39)
        \\  - Cryptographic RNG for all random values
        \\  - Hidden data: AES-256-GCM; the key and the places of the bits come from the
        \\    password through Argon2id (64 MiB, 3 passes)
        \\  - Tickets: Ed25519 signatures
        \\  - Each layer isolated (layer N uses pixels where index % 256 == N)
        \\
        \\zsss 0.1.0 - High-performance Secret Sharing & Event Tickets in Zig
        \\
    ;
    std.debug.print("{s}", .{help});
}

fn printVersion() void {
    std.debug.print("zsss 0.1.0\n", .{});
}

fn makeDirectoryOrSay(allocator: Allocator, path: []const u8) !void {
    makeDirectory(allocator, path) catch |err| {
        std.debug.print("Error: cannot make the folder '{s}'\n", .{path});
        return err;
    };
}

fn doSplit(allocator: Allocator, config: *const Config) !void {
    const input_file = config.input_file orelse {
        std.debug.print("Error: input file required (-i)\n", .{});
        return error.MissingInput;
    };

    const output_dir = config.output_path orelse ".";

    // Read secret from file
    const secret = readFileAlloc(allocator, input_file, 1024 * 1024) catch |err| {
        std.debug.print("Error reading input file: {}\n", .{err});
        return err;
    };
    defer {
        crypto.secureZero(u8, secret);
        allocator.free(secret);
    }

    // SLIP-39 is a different scheme from the plain Shamir path below (Feistel
    // encryption, digest share, f(255) as the secret), not a different
    // serialisation of it, so it branches before any splitting happens.
    if (config.slip39_mode) {
        try makeDirectoryOrSay(allocator, output_dir);
        return doSplitSlip39(allocator, config, secret, output_dir);
    }

    if (config.verbose) {
        std.debug.print("Splitting {d} byte secret into {d} shares (threshold: {d})\n", .{
            secret.len,
            config.num_shares,
            config.threshold,
        });
    }

    // Split the secret
    const shares = SSS.split(allocator, secret, config.threshold, config.num_shares) catch |err| {
        std.debug.print("Error: cannot make {d} shares with a threshold of {d}: {t}\n", .{ config.num_shares, config.threshold, err });
        return err;
    };
    defer {
        for (shares) |*share| {
            share.deinit(allocator);
        }
        allocator.free(shares);
    }

    // What is written must give the secret back, every share taken together.
    {
        const again = try SSS.combine(allocator, shares);
        defer wipeFree(allocator, again);
        if (!mem.eql(u8, again, secret)) return error.SecretVerificationFailed;
    }

    try makeDirectoryOrSay(allocator, output_dir);

    var files: FileSet = .{ .allocator = allocator };
    defer files.deinit();
    for (shares) |*share| {
        var filename_buf: [256]u8 = undefined;
        const filename = std.fmt.bufPrint(&filename_buf, "{s}/share-{d}.sss", .{
            output_dir,
            share.index,
        }) catch return error.NameTooLong;

        const serialized = try share.serialize(allocator);
        if (config.hex_mode) {
            defer wipeFree(allocator, serialized);
            const hex_buf = try allocator.alloc(u8, serialized.len * 2);
            const hex_chars = "0123456789abcdef";
            for (serialized, 0..) |byte, idx| {
                hex_buf[idx * 2] = hex_chars[byte >> 4];
                hex_buf[idx * 2 + 1] = hex_chars[byte & 0xF];
            }
            try files.add(filename, hex_buf);
        } else {
            try files.add(filename, serialized);
        }
    }
    try files.write();
    if (config.verbose) {
        for (files.paths.items, files.contents.items) |path, data| {
            std.debug.print("  Created: {s} ({d} bytes)\n", .{ path, data.len });
        }
    }

    std.debug.print("Successfully created {d} shares in {s}/ (binary format)\n", .{ config.num_shares, output_dir });
    std.debug.print("Set ID: {x}\n", .{&shares[0].set_id});
    std.debug.print("Threshold: {d} of {d} shares required to recover\n", .{
        config.threshold,
        config.num_shares,
    });
}

/// Parse a group configuration such as "1of1,3of5,2of3" into SLIP-39 group
/// specs. Each element is <member_threshold>of<member_count>.
fn parseGroupSpecs(allocator: Allocator, spec: []const u8) ![]slip39.GroupSpec {
    var groups: std.ArrayList(slip39.GroupSpec) = .empty;
    errdefer groups.deinit(allocator);

    var it = mem.tokenizeAny(u8, spec, ", ");
    while (it.next()) |item| {
        const sep = mem.indexOf(u8, item, "of") orelse return error.InvalidGroupSpec;
        const threshold = try std.fmt.parseInt(u8, item[0..sep], 10);
        const count = try std.fmt.parseInt(u8, item[sep + 2 ..], 10);
        try groups.append(allocator, .{ .member_threshold = threshold, .member_count = count });
    }

    if (groups.items.len == 0) return error.InvalidGroupSpec;
    return groups.toOwnedSlice(allocator);
}

/// Prove that new shares, written as words and read again, give the secret back:
/// a threshold of members from each of a threshold of groups.
fn checkSlip39(allocator: Allocator, shares: []const slip39.Share, passphrase: []const u8, secret: []const u8) !void {
    var words: std.ArrayList([]u8) = .empty;
    defer {
        for (words.items) |w| wipeFree(allocator, w);
        words.deinit(allocator);
    }
    for (shares) |share| {
        if (share.group_index >= share.group_threshold or share.member_index >= share.member_threshold) continue;
        const text = try share.toMnemonic(allocator);
        words.append(allocator, text) catch |err| {
            wipeFree(allocator, text);
            return err;
        };
    }
    const again = try slip39.combineMnemonics(allocator, @ptrCast(words.items), passphrase);
    defer wipeFree(allocator, again);
    if (!mem.eql(u8, again, secret)) return error.SecretVerificationFailed;
}

/// Split a master secret into SLIP-39 mnemonic shares.
///
/// Written to `<output_dir>/share-<n>.slip39` for a single group, or
/// `<output_dir>/share-g<group>-<member>.slip39` when several groups are used.
fn doSplitSlip39(allocator: Allocator, config: *const Config, secret: []const u8, output_dir: []const u8) !void {
    const groups = if (config.groups_spec) |spec|
        try parseGroupSpecs(allocator, spec)
    else
        try allocator.dupe(slip39.GroupSpec, &.{.{
            .member_threshold = config.threshold,
            .member_count = config.num_shares,
        }});
    defer allocator.free(groups);

    const passphrase = config.passphrase orelse "";

    const shares = slip39.generateShares(allocator, secret, .{
        .group_threshold = config.group_threshold,
        .groups = groups,
        .passphrase = passphrase,
        .extendable = config.extendable,
        .iteration_exponent = config.iteration_exponent,
    }) catch |err| {
        switch (err) {
            slip39.Error.InvalidMasterSecretLength => std.debug.print(
                "Error: SLIP-39 requires a master secret of at least 16 bytes with an even length; got {d} bytes\n",
                .{secret.len},
            ),
            slip39.Error.ThresholdOneWithMultipleMembers => std.debug.print(
                "Error: a group with member threshold 1 must have exactly 1 member (use 1of1)\n",
                .{},
            ),
            slip39.Error.InvalidGroupConfiguration => std.debug.print(
                "Error: --group-threshold ({d}) must be between 1 and the number of groups ({d})\n",
                .{ config.group_threshold, groups.len },
            ),
            slip39.Error.InvalidThreshold => std.debug.print(
                "Error: each group needs 1 <= threshold <= count <= 16\n",
                .{},
            ),
            slip39.Error.InvalidPassphrase => std.debug.print(
                "Error: the passphrase must contain only printable ASCII (code points 32-126)\n",
                .{},
            ),
            else => std.debug.print("Error generating SLIP-39 shares: {t}\n", .{err}),
        }
        return err;
    };
    defer slip39.freeShares(allocator, shares);

    try checkSlip39(allocator, shares, passphrase, secret);

    var files: FileSet = .{ .allocator = allocator };
    defer files.deinit();
    for (shares) |share| {
        var filename_buf: [256]u8 = undefined;
        const filename = if (groups.len == 1)
            std.fmt.bufPrint(&filename_buf, "{s}/share-{d}.slip39", .{
                output_dir,
                @as(usize, share.member_index) + 1,
            }) catch return error.NameTooLong
        else
            std.fmt.bufPrint(&filename_buf, "{s}/share-g{d}-{d}.slip39", .{
                output_dir,
                @as(usize, share.group_index) + 1,
                @as(usize, share.member_index) + 1,
            }) catch return error.NameTooLong;

        try files.add(filename, try share.toMnemonic(allocator));
    }
    try files.write();
    if (config.verbose) {
        for (files.paths.items) |path| std.debug.print("  Created: {s}\n", .{path});
    }

    std.debug.print("Successfully created {d} SLIP-39 shares in {s}/\n", .{ shares.len, output_dir });
    std.debug.print("Identifier: {d}  extendable: {}  iteration exponent: {d}\n", .{
        shares[0].identifier,
        config.extendable,
        config.iteration_exponent,
    });
    std.debug.print("Group threshold: {d} of {d} group(s)\n", .{ config.group_threshold, groups.len });
    for (groups, 1..) |g, i| {
        std.debug.print("  Group {d}: {d} of {d} member share(s)\n", .{ i, g.member_threshold, g.member_count });
    }
    if (config.passphrase != null) {
        std.debug.print("A passphrase was used: recovery requires the same passphrase.\n", .{});
    }
}

fn doCombine(allocator: Allocator, config: *Config) !void {
    if (config.share_files.items.len == 0) {
        std.debug.print("Error: at least one share file required (-s)\n", .{});
        return error.NoShares;
    }

    const output_file = config.output_path orelse "recovered.bin";
    try requireFree(allocator, output_file);

    // Load the raw file contents once: which scheme they belong to is decided
    // from the contents, so binary share files keep working untouched while
    // SLIP-39 mnemonics are recognised without a flag.
    var contents: std.ArrayList([]u8) = .empty;
    defer {
        for (contents.items) |c| {
            std.crypto.secureZero(u8, c);
            allocator.free(c);
        }
        contents.deinit(allocator);
    }

    for (config.share_files.items) |share_path| {
        const data = readFileAlloc(allocator, share_path, 1024 * 1024) catch |err| {
            std.debug.print("Error reading share file '{s}': {}\n", .{ share_path, err });
            return err;
        };
        contents.append(allocator, data) catch |err| {
            wipeFree(allocator, data);
            return err;
        };
    }

    if (config.slip39_mode or allAreSlip39Mnemonics(allocator, contents.items)) {
        return doCombineSlip39(allocator, config, contents.items, output_file);
    }

    // A passphrase means the person expects shares that need one.
    if (config.passphrase != null) return usage("these shares are in the binary format, which has no passphrase", .{});

    for (contents.items) |*data| {
        const bytes = try shareBytes(allocator, data.*);
        wipeFree(allocator, data.*);
        data.* = bytes;
    }

    // Load shares
    var shares: std.ArrayList(Share) = .empty;
    defer {
        for (shares.items) |*share| {
            share.deinit(allocator);
        }
        shares.deinit(allocator);
    }

    // An old-format share anywhere in the set is named first, whatever else is wrong.
    for (config.share_files.items, contents.items) |share_path, data| {
        if (isLegacyShare(data)) {
            printLegacyShare(share_path);
            return error.LegacyShareFormat;
        }
    }

    for (config.share_files.items, contents.items) |share_path, data| {
        var share = Share.deserialize(allocator, data) catch |err| {
            std.debug.print("Error parsing share file '{s}': {}\n", .{ share_path, err });
            return err;
        };

        shares.append(allocator, share) catch |err| {
            share.deinit(allocator);
            return err;
        };

        if (config.verbose) {
            std.debug.print("  Loaded share {d} from {s}\n", .{ share.index, share_path });
        }
    }

    if (config.verbose) {
        std.debug.print("Combining {d} shares...\n", .{shares.items.len});
    }

    // Check threshold
    if (shares.items.len < shares.items[0].threshold) {
        std.debug.print("Error: need at least {d} shares, only have {d}\n", .{
            shares.items[0].threshold,
            shares.items.len,
        });
        return error.InsufficientShares;
    }

    // Combine shares
    const secret = SSS.combine(allocator, shares.items) catch |err| {
        std.debug.print("Error combining shares: {}\n", .{err});
        return err;
    };
    defer {
        crypto.secureZero(u8, secret);
        allocator.free(secret);
    }

    // Write recovered secret
    try writeResult(allocator, output_file, secret);

    std.debug.print("Successfully recovered {d} byte secret to {s}\n", .{ secret.len, output_file });
}

/// True when every file's contents parse as a SLIP-39 mnemonic. Binary Shamir
/// share files never do, so this distinguishes the two formats without a flag.
fn allAreSlip39Mnemonics(allocator: Allocator, contents: []const []u8) bool {
    if (contents.len == 0) return false;
    for (contents) |data| {
        var share = slip39.Share.fromMnemonic(allocator, mem.trim(u8, data, " \t\r\n")) catch return false;
        share.deinit(allocator);
    }
    return true;
}

/// Recover a master secret from SLIP-39 mnemonics.
fn doCombineSlip39(allocator: Allocator, config: *const Config, contents: []const []u8, output_file: []const u8) !void {
    const mnemonics = try allocator.alloc([]const u8, contents.len);
    defer allocator.free(mnemonics);
    for (contents, 0..) |data, i| mnemonics[i] = mem.trim(u8, data, " \t\r\n");

    if (config.verbose) {
        for (mnemonics, config.share_files.items) |mnemonic, path| {
            var share = slip39.Share.fromMnemonic(allocator, mnemonic) catch |err| {
                std.debug.print("{s}: INVALID SLIP-39 mnemonic - {t}\n", .{ path, err });
                return err;
            };
            defer share.deinit(allocator);
            std.debug.print(
                "  Loaded {s}: group {d}/{d} (threshold {d}), member {d} (threshold {d})\n",
                .{
                    path,
                    @as(usize, share.group_index) + 1,
                    share.group_count,
                    share.group_threshold,
                    @as(usize, share.member_index) + 1,
                    share.member_threshold,
                },
            );
        }
    }

    const passphrase = config.passphrase orelse "";
    const secret = slip39.combineMnemonics(allocator, mnemonics, passphrase) catch |err| {
        switch (err) {
            slip39.Error.InvalidChecksum => std.debug.print(
                "Error: a mnemonic has an invalid checksum. Re-check the words; do not guess a correction.\n",
                .{},
            ),
            slip39.Error.WrongNumberOfGroups => std.debug.print(
                "Error: wrong number of groups supplied - exactly the group threshold is required.\n",
                .{},
            ),
            slip39.Error.WrongNumberOfShares => std.debug.print(
                "Error: a group has the wrong number of shares - exactly its member threshold is required.\n",
                .{},
            ),
            slip39.Error.InvalidDigest => std.debug.print(
                "Error: the digest check failed. These shares do not belong to one secret.\n",
                .{},
            ),
            slip39.Error.MismatchedShareParameters => std.debug.print(
                "Error: the mnemonics do not belong to the same set (identifier, flags or thresholds differ).\n",
                .{},
            ),
            else => std.debug.print("Error combining SLIP-39 shares: {t}\n", .{err}),
        }
        return err;
    };
    defer {
        std.crypto.secureZero(u8, secret);
        allocator.free(secret);
    }

    try writeResult(allocator, output_file, secret);

    std.debug.print("Successfully recovered {d} byte master secret to {s}\n", .{ secret.len, output_file });
    // There is no way to verify the passphrase (spec: "Passphrase
    // verification"), so a wrong one silently yields a different secret.
    std.debug.print("Note: SLIP-39 cannot verify a passphrase - a wrong one yields a different secret.\n", .{});
}

/// The CLI's report of a version-1 share, worded as zsss_error_message's
/// ZSSS_ERR_UNSUPPORTED_FORMAT_VERSION.
fn printLegacyShare(share_path: []const u8) void {
    std.debug.print(
        "{s}: OLD FORMAT - this share is in an older zsss format (version 1) that this " ++
            "version no longer reads; the backup must be re-made (recover the secret with the " ++
            "zsss that wrote it, then split it again with this one)\n",
        .{share_path},
    );
}

fn doVerify(allocator: Allocator, config: *Config) !void {
    if (config.share_files.items.len == 0) {
        std.debug.print("Error: share file required (-s)\n", .{});
        return error.NoShares;
    }

    var all_valid = true;

    for (config.share_files.items) |share_path| {
        const data = readFileAlloc(allocator, share_path, 1024 * 1024) catch |err| {
            std.debug.print("{s}: ERROR - cannot read file: {}\n", .{ share_path, err });
            all_valid = false;
            continue;
        };
        defer {
            std.crypto.secureZero(u8, data);
            allocator.free(data);
        }

        // A SLIP-39 mnemonic verifies against its RS1024 checksum instead of
        // the binary share's CRC32.
        if (slip39.Share.fromMnemonic(allocator, mem.trim(u8, data, " \t\r\n"))) |slip_share| {
            var mutable = slip_share;
            defer mutable.deinit(allocator);
            std.debug.print("{s}: VALID (SLIP-39)\n", .{share_path});
            if (config.verbose) {
                std.debug.print("  Identifier: {d}\n", .{slip_share.identifier});
                std.debug.print("  Extendable: {}\n", .{slip_share.extendable});
                std.debug.print("  Iteration exponent: {d}\n", .{slip_share.iteration_exponent});
                std.debug.print("  Group: {d} of {d} (threshold {d})\n", .{
                    @as(usize, slip_share.group_index) + 1,
                    slip_share.group_count,
                    slip_share.group_threshold,
                });
                std.debug.print("  Member: {d} (threshold {d})\n", .{
                    @as(usize, slip_share.member_index) + 1,
                    slip_share.member_threshold,
                });
                std.debug.print("  Share value: {d} bytes\n", .{slip_share.value.len});
            }
            continue;
        } else |_| {}

        const bytes = try shareBytes(allocator, data);
        defer wipeFree(allocator, bytes);
        const share = Share.deserialize(allocator, bytes) catch |err| {
            if (err == error.LegacyShareFormat) {
                printLegacyShare(share_path);
            } else {
                std.debug.print("{s}: INVALID - {}\n", .{ share_path, err });
            }
            all_valid = false;
            continue;
        };
        defer {
            var mutable_share = share;
            mutable_share.deinit(allocator);
        }

        std.debug.print("{s}: VALID\n", .{share_path});
        if (config.verbose) {
            std.debug.print("  Index: {d} of {d}\n", .{ share.index, share.total_shares });
            std.debug.print("  Threshold: {d}\n", .{share.threshold});
            std.debug.print("  Set ID: {x}\n", .{&share.set_id});
            std.debug.print("  Secret size: {d} bytes\n", .{share.data.len - PAYLOAD_OVERHEAD});
        }
    }

    if (!all_valid) {
        return error.VerificationFailed;
    }
}

/// Refuse to hide data where it would destroy what an image already holds. Data
/// under another password cannot be seen, only that zsss wrote the image.
fn checkCarrier(allocator: Allocator, png_data: []const u8, config: *const Config) !void {
    if (stego.extractFromPngWithLayer(allocator, png_data, config.password, config.layer_slot)) |found| {
        wipeFree(allocator, found);
        std.debug.print("Error: the image already holds data in this place, under this password. Use another image.\n", .{});
        return error.LayerOccupied;
    } else |_| {}
    if (!stego.writtenByZsss(png_data)) return;
    if (config.layer_slot == null) {
        std.debug.print("Error: zsss has already hidden something in this image, and this would destroy it. Use the original image, or another one.\n", .{});
        return error.LayerOccupied;
    }
    if (config.add_layer) return;
    std.debug.print("Error: zsss has already hidden something in this image. If all of it was given its own --layer, and none of them is {d}, say --add.\n", .{config.layer_slot.?});
    return error.LayerOccupied;
}

fn doStegoEmbed(allocator: Allocator, config: *const Config) !void {
    const input_file = config.input_file orelse {
        std.debug.print("Error: input file required (-i) - the data to embed\n", .{});
        return error.MissingInput;
    };

    const image_file = config.image_file orelse {
        std.debug.print("Error: image file required (--image) - the PNG carrier image\n", .{});
        return error.MissingImageFile;
    };

    const output_file = config.output_path orelse "stego_output.png";
    try requireFree(allocator, output_file);

    // Read the data to embed
    const secret_data = readFileAlloc(allocator, input_file, 10 * 1024 * 1024) catch |err| {
        std.debug.print("Error reading input file: {}\n", .{err});
        return err;
    };
    defer wipeFree(allocator, secret_data);
    if (secret_data.len == 0) {
        std.debug.print("Error: '{s}' is empty: there is nothing to hide\n", .{input_file});
        return error.EmptyInput;
    }

    // Read the carrier image
    const png_data = readFileAlloc(allocator, image_file, 100 * 1024 * 1024) catch |err| {
        std.debug.print("Error reading image file: {}\n", .{err});
        return err;
    };
    defer allocator.free(png_data);

    if (config.verbose) {
        std.debug.print("Embedding {d} bytes into {s}\n", .{ secret_data.len, image_file });
        if (config.password != null) {
            std.debug.print("  Using password encryption (AES-256-GCM)\n", .{});
        }
        if (config.layer_slot) |slot| {
            std.debug.print("  Using layer slot: {d}\n", .{slot});
        }
    }

    try checkCarrier(allocator, png_data, config);

    // Embed data (with layer support)
    const output_png = stego.embedInPngWithLayer(
        allocator,
        png_data,
        secret_data,
        config.password,
        config.layer_slot,
    ) catch |err| {
        switch (err) {
            stego.StegoError.UnsupportedPng => std.debug.print("Error: Unsupported carrier (needs 8-bit samples, no interlace, not indexed)\n", .{}),
            stego.StegoError.PngCrcMismatch => std.debug.print("Error: PNG integrity check failed (chunk CRC or zlib Adler-32)\n", .{}),
            stego.StegoError.ImageTooLarge => std.debug.print("Error: PNG exceeds the decode budget (16 megapixels)\n", .{}),
            else => std.debug.print("Error embedding data: {}\n", .{err}),
        }
        return err;
    };
    defer allocator.free(output_png);

    // What was hidden must come out again.
    {
        const again = try stego.extractFromPngWithLayer(allocator, output_png, config.password, config.layer_slot);
        defer wipeFree(allocator, again);
        if (!mem.eql(u8, again, secret_data)) return error.ReadBackFailed;
    }
    try writeResult(allocator, output_file, output_png);

    std.debug.print("Successfully embedded {d} bytes into {s}\n", .{ secret_data.len, output_file });
    if (config.password != null) {
        std.debug.print("Data encrypted with AES-256-GCM (password required to extract)\n", .{});
    }
    if (config.layer_slot) |slot| {
        std.debug.print("Layer slot: {d} (use same layer to extract)\n", .{slot});
    }
}

fn doStegoExtract(allocator: Allocator, config: *const Config) !void {
    const image_file = config.image_file orelse {
        std.debug.print("Error: image file required (--image) - the PNG with embedded data\n", .{});
        return error.MissingImageFile;
    };

    const output_file = config.output_path orelse "extracted_data.bin";
    try requireFree(allocator, output_file);

    // Read the stego image
    const png_data = readFileAlloc(allocator, image_file, 100 * 1024 * 1024) catch |err| {
        std.debug.print("Error reading image file: {}\n", .{err});
        return err;
    };
    defer allocator.free(png_data);

    if (config.verbose) {
        std.debug.print("Extracting data from {s}\n", .{image_file});
        if (config.password != null) {
            std.debug.print("  Using password for decryption\n", .{});
        }
        if (config.layer_slot) |slot| {
            std.debug.print("  Extracting from layer slot: {d}\n", .{slot});
        }
    }

    // Extract data (with layer support)
    var version: u8 = undefined;
    const extracted = stego.extractFromPngNotingVersion(
        allocator,
        png_data,
        config.password,
        config.layer_slot,
        &version,
    ) catch |err| {
        switch (err) {
            stego.StegoError.InvalidMagic => {
                if (config.layer_slot) |slot| {
                    std.debug.print("Error: No hidden data found at layer {d} (invalid magic)\n", .{slot});
                } else {
                    std.debug.print("Error: No hidden data found in image (invalid magic)\n", .{});
                }
            },
            stego.StegoError.DecryptionFailed => {
                std.debug.print("Error: Decryption failed - wrong password?\n", .{});
            },
            stego.StegoError.InvalidPassword => {
                std.debug.print("Error: Data is encrypted but no password was given (--ask-password, --password-file or -p)\n", .{});
            },
            stego.StegoError.UnsupportedPng => {
                std.debug.print("Error: Unsupported PNG (needs 8-bit samples, no interlace)\n", .{});
            },
            stego.StegoError.PngCrcMismatch => {
                std.debug.print("Error: PNG integrity check failed (chunk CRC or zlib Adler-32)\n", .{});
            },
            stego.StegoError.ImageTooLarge => {
                std.debug.print("Error: PNG exceeds the decode budget (16 megapixels)\n", .{});
            },
            else => {
                std.debug.print("Error extracting data: {}\n", .{err});
            },
        }
        return err;
    };
    defer wipeFree(allocator, extracted);

    try writeResult(allocator, output_file, extracted);

    std.debug.print("Successfully extracted {d} bytes to {s}\n", .{ extracted.len, output_file });
    if (config.password != null and version == 1)
        std.debug.print("Note: this image is in an old format, whose password can be guessed quickly by anyone who has the image. Hide the data again, under a new password.\n", .{});
}

// =============================================================================
// Ticket Commands
// =============================================================================

const max_image = 100 * 1024 * 1024;

fn readImage(allocator: Allocator, config: *const Config) ![]u8 {
    const path = config.image_file orelse {
        std.debug.print("Error: --image is required for {s}\n", .{config.command.words()});
        return error.MissingImageFile;
    };
    return readFileAlloc(allocator, path, max_image) catch |err| {
        std.debug.print("Error reading '{s}': {t}\n", .{ path, err });
        return err;
    };
}

fn needPassword(config: *const Config, comptime of: []const u8) ![]const u8 {
    if (config.password) |password| if (password.len > 0) return password;
    std.debug.print("Error: the password of the " ++ of ++ " is required (--ask-password, --password-file or -p)\n", .{});
    return error.MissingPassword;
}

/// "name.key" or the like in the caller's memory.
fn withEnding(allocator: Allocator, name: []const u8, ending: []const u8) ![]u8 {
    return mem.concat(allocator, u8, &.{ name, ending });
}

fn doTicketKeygen(allocator: Allocator, config: *const Config) !void {
    const password = try needPassword(config, "new key");
    const name = config.output_path orelse "organizer";
    const key_path = try withEnding(allocator, name, ".key");
    defer allocator.free(key_path);
    const public_path = try withEnding(allocator, name, ".pub");
    defer allocator.free(public_path);

    var seed = try ticket.generateSeed();
    defer crypto.secureZero(u8, &seed);
    const file = try ticket.KeyFile.seal(allocator, seed, password);
    // What was written opens again, or nothing is kept.
    var again = try ticket.KeyFile.open(allocator, &file, password);
    defer crypto.secureZero(u8, &again);
    if (!mem.eql(u8, &again, &seed)) return error.ReadBackFailed;

    var files: FileSet = .{ .allocator = allocator };
    defer files.deinit();
    try files.add(key_path, try allocator.dupe(u8, &file));
    try files.add(public_path, try std.fmt.allocPrint(allocator, "{x}\n", .{&try ticket.publicKey(seed)}));
    try files.write();
    std.debug.print(
        \\{s}  signs tickets. Keep it, and its password, to yourself.
        \\{s}  checks tickets. Give it to everyone at the door, in person or some other
        \\  way they can trust: whoever swaps it can pass off their own tickets.
        \\
    , .{ key_path, public_path });
}

fn readPublicKey(allocator: Allocator, path: []const u8) !ticket.PublicKey {
    const data = readFileAlloc(allocator, path, 4096) catch |err| {
        std.debug.print("Error reading '{s}': {t}\n", .{ path, err });
        return err;
    };
    defer allocator.free(data);
    const digits = mem.trim(u8, data, " \t\r\n");
    var key: ticket.PublicKey = undefined;
    if (digits.len == key.len * 2) if (std.fmt.hexToBytes(&key, digits)) |_| return key else |_| {};
    std.debug.print("Error: '{s}' is not an organizer's public key (a .pub file of 'ticket keygen')\n", .{path});
    return error.NotAKeyFile;
}

fn doTicketCreate(allocator: Allocator, config: *const Config) !void {
    const event_id = config.event_id orelse {
        std.debug.print("Error: --event is required for ticket create\n", .{});
        return error.MissingEventId;
    };
    const key_path = config.key_file orelse {
        std.debug.print("Error: --key is required for ticket create; 'zsss ticket keygen' makes one\n", .{});
        return error.MissingKeyFile;
    };
    const key_password = try needPassword(config, "organizer's key");
    const count = config.ticket_count;
    if (count == 0 or count > ticket.MAX_TICKETS_PER_IMAGE)
        return usage("'--count' goes from 1 to {d}: an image has {d} layers", .{ ticket.MAX_TICKETS_PER_IMAGE, ticket.MAX_TICKETS_PER_IMAGE });
    if (config.password_length < 12) return usage("'--pwd-length' must be 12 or more", .{});
    const now = wallClockSeconds();
    if (now <= 0) {
        std.debug.print("Error: this computer's clock cannot be read\n", .{});
        return error.NoClock;
    }
    if (config.expires_at) |time| if (time <= now) return usage("'--expires' {d} is in the past (it is now {d})", .{ time, now });

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const output = config.output_path orelse "tickets_output";
    const image_path = try withEnding(arena, output, ".png");
    const list_path = try withEnding(arena, output, "_passwords.txt");
    // Signing and hiding many tickets takes a while: find out first.
    try requireFree(allocator, image_path);
    try requireFree(allocator, list_path);

    const png_data = try readImage(allocator, config);
    defer allocator.free(png_data);
    // Every layer gets a new ticket, over whatever is there.
    if (stego.writtenByZsss(png_data)) {
        std.debug.print("Error: zsss has already hidden something in this image, and this would destroy it. Use the original image, or another one.\n", .{});
        return error.LayerOccupied;
    }

    const key_data = readFileAlloc(allocator, key_path, 4096) catch |err| {
        std.debug.print("Error reading '{s}': {t}\n", .{ key_path, err });
        return err;
    };
    defer allocator.free(key_data);
    var seed = ticket.KeyFile.open(allocator, key_data, key_password) catch |err| {
        switch (err) {
            error.WrongPassword => std.debug.print("Error: '{s}' does not open with this password\n", .{key_path}),
            error.NotAKeyFile => std.debug.print("Error: '{s}' is not an organizer's key (a .key file of 'ticket keygen')\n", .{key_path}),
            else => std.debug.print("Error opening '{s}': {t}\n", .{ key_path, err }),
        }
        return err;
    };
    defer crypto.secureZero(u8, &seed);

    std.debug.print("Creating {d} tickets for event {s}. This takes a moment for each.\n", .{ count, event_id });
    const passwords = try allocator.alloc(u8, @as(usize, count) * config.password_length);
    defer wipeFree(allocator, passwords);
    try ticket.generatePassword(passwords);
    var list: std.Io.Writer.Allocating = .init(allocator);
    defer {
        crypto.secureZero(u8, list.writer.buffer);
        list.deinit();
    }
    const issues = try arena.alloc(ticket.Issue, count);
    for (issues, 0..) |*one, i| {
        const seat: ?[]const u8 = if (config.seat_prefix) |prefix| try std.fmt.allocPrint(arena, "{s}{d}", .{ prefix, i + 1 }) else null;
        const password = passwords[i * config.password_length ..][0..config.password_length];
        one.* = .{
            .ticket = .{
                .event_id = event_id,
                .ticket_id = try arena.dupe(u8, &try ticket.generateTicketId()),
                .issued_at = now,
                .seat = seat,
                .tier = config.ticket_tier,
                .expires_at = config.expires_at,
            },
            .password = password,
            .layer = @intCast(i),
        };
        try list.writer.print("Ticket {d:3} | ID: {s} | Password: {s} | Seat: {s}\n", .{ i + 1, one.ticket.ticket_id, password, seat orelse "N/A" });
    }

    const image = ticket.issue(allocator, png_data, seed, issues) catch |err| {
        switch (err) {
            error.ImageTooSmall => std.debug.print("Error: the image is too small for these tickets. 1024 x 1024 pixels are enough for most.\n", .{}),
            error.InvalidTicketField => std.debug.print("Error: event, tier and seat prefix must be text without control characters\n", .{}),
            else => std.debug.print("Error hiding the tickets: {t}\n", .{err}),
        }
        return err;
    };
    defer allocator.free(image);

    var files: FileSet = .{ .allocator = allocator };
    defer files.deinit();
    try files.add(image_path, try allocator.dupe(u8, image));
    try files.add(list_path, try allocator.dupe(u8, list.written()));
    try files.write();
    std.debug.print(
        \\Created {d} tickets.
        \\  Image: {s}
        \\  Passwords: {s}
        \\The image can be public. Send each person their password privately.
        \\
    , .{ count, image_path, list_path });
}

fn printTicket(found: *const ticket.Found) void {
    const t = &found.parsed.ticket;
    std.debug.print("  Event: {s}\n  Ticket ID: {s}\n", .{ t.event_id, t.ticket_id });
    if (t.seat) |seat| std.debug.print("  Seat: {s}\n", .{seat});
    if (t.tier) |tier| std.debug.print("  Tier: {s}\n", .{tier});
    std.debug.print("  Issued: {d}\n", .{t.issued_at});
    if (t.expires_at) |time| std.debug.print("  Expires: {d}\n", .{time});
    std.debug.print("  Layer: {d}\n", .{found.layer});
}

fn findTicket(allocator: Allocator, config: *const Config, check: ?ticket.Check) !ticket.Found {
    const password = try needPassword(config, "ticket");
    const png_data = try readImage(allocator, config);
    defer allocator.free(png_data);
    const found = ticket.find(allocator, png_data, password, check) catch |err| {
        std.debug.print("Error reading the image: {t}\n", .{err});
        return err;
    };
    return found orelse {
        std.debug.print("INVALID: this password opens no ticket in this image\n", .{});
        return error.NoTicketFound;
    };
}

fn doTicketVerify(allocator: Allocator, config: *const Config) !void {
    const organizer = config.organizer_file orelse {
        std.debug.print("Error: --organizer is required for ticket verify: the .pub file, which must come from the organizer\n", .{});
        return error.MissingKeyFile;
    };
    const now = wallClockSeconds();
    if (now <= 0) {
        std.debug.print("Error: this computer's clock cannot be read\n", .{});
        return error.NoClock;
    }
    var found = try findTicket(allocator, config, .{ .organizer = try readPublicKey(allocator, organizer), .now = now, .event_id = config.event_id });
    defer found.deinit(allocator);
    switch (found.verdict.?) {
        .valid => {
            std.debug.print("VALID TICKET\n", .{});
            if (config.event_id == null) std.debug.print("  Any event of this organizer was accepted; --event names yours.\n", .{});
        },
        .expired => std.debug.print("EXPIRED TICKET\n", .{}),
        .other_event => std.debug.print("INVALID: a ticket for another event\n", .{}),
        .not_signed => {
            // What it says is anyone's invention.
            std.debug.print("INVALID: this ticket was not signed by this organizer\n", .{});
            return error.InvalidTicket;
        },
    }
    printTicket(&found);
    if (found.verdict.? != .valid) return error.InvalidTicket;
}

fn doTicketInfo(allocator: Allocator, config: *const Config) !void {
    var found = try findTicket(allocator, config, null);
    defer found.deinit(allocator);
    std.debug.print("NOT CHECKED: anyone can write a ticket that says this. 'zsss ticket verify' checks it.\n", .{});
    printTicket(&found);
}

fn doTicketCapacity(allocator: Allocator, config: *const Config) !void {
    const png_data = try readImage(allocator, config);
    defer allocator.free(png_data);
    const size = stego.getPngDimensions(png_data) catch |err| {
        std.debug.print("Error: Invalid PNG image\n", .{});
        return err;
    };
    const room = stego.layerRoom(png_data) catch |err| {
        std.debug.print("Error: the image is too large (at most 16 megapixels)\n", .{});
        return err;
    };
    // Every field but the event, seat and tier, with an expiry.
    const least = 250;
    std.debug.print("{d} x {d} pixels: {d} tickets of up to {d} bytes each\n", .{ size.width, size.height, ticket.MAX_TICKETS_PER_IMAGE, room });
    if (room < least) std.debug.print("Too small: a ticket takes about {d} bytes and its event, seat and tier. Use at least 512 x 512.\n", .{least});
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var config = parseArgs(allocator, init) catch |err| {
        if (err != error.Usage) std.debug.print("Error parsing arguments: {t}\n", .{err});
        std.process.exit(1);
    };
    defer config.deinit();
    getSecrets(&config) catch std.process.exit(1);

    switch (config.command) {
        .split => doSplit(allocator, &config) catch {
            std.process.exit(1);
        },
        .combine => doCombine(allocator, &config) catch {
            std.process.exit(1);
        },
        .verify => doVerify(allocator, &config) catch {
            std.process.exit(1);
        },
        .stego_embed => doStegoEmbed(allocator, &config) catch {
            std.process.exit(1);
        },
        .stego_extract => doStegoExtract(allocator, &config) catch {
            std.process.exit(1);
        },
        .ticket_keygen => doTicketKeygen(allocator, &config) catch {
            std.process.exit(1);
        },
        .ticket_create => doTicketCreate(allocator, &config) catch {
            std.process.exit(1);
        },
        .ticket_verify => doTicketVerify(allocator, &config) catch {
            std.process.exit(1);
        },
        .ticket_info => doTicketInfo(allocator, &config) catch {
            std.process.exit(1);
        },
        .ticket_capacity => doTicketCapacity(allocator, &config) catch {
            std.process.exit(1);
        },
        .help => printHelp(),
        .version => printVersion(),
    }
}

// =============================================================================
// Tests
// =============================================================================

test "GF256 needs no initialisation and agrees with the branchless SLIP-39 field" {
    // Deliberately no GF256.init(): the arithmetic must not depend on global state that a
    // caller (or zsss_init, from any thread) has to set up first. FIPS-197 4.2 examples:
    try std.testing.expectEqual(@as(u8, 0xc1), GF256.multiply(0x57, 0x83));
    try std.testing.expectEqual(@as(u8, 0xfe), GF256.multiply(0x57, 0x13));
    for (0..256) |a| {
        const av: u8 = @intCast(a);
        for (0..256) |b| {
            const bv: u8 = @intCast(b);
            try std.testing.expectEqual(slip39.gfMul(av, bv), GF256.multiply(av, bv));
            if (bv != 0) try std.testing.expectEqual(av, GF256.multiply(GF256.divide(av, bv), bv));
        }
        if (av != 0) try std.testing.expectEqual(@as(u8, 1), GF256.multiply(av, GF256.inverse(av)));
    }
    try std.testing.expectEqual(GF256.multiply(GF256.multiply(0x57, 0x57), 0x57), GF256.power(0x57, 3));
    try std.testing.expectEqual(@as(u8, 1), GF256.power(0, 0));
    try std.testing.expectEqual(@as(u8, 0), GF256.power(0, 5));
}

fn splitCombineAndFree(allocator: Allocator, secret: []const u8) !void {
    const shares = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (shares) |*share| share.deinit(allocator);
        allocator.free(shares);
    }
    const recovered = try SSS.combine(allocator, shares[1..4]);
    defer {
        crypto.secureZero(u8, recovered);
        allocator.free(recovered);
    }
    try std.testing.expectEqualSlices(u8, secret, recovered);
}

test "SSS.split and SSS.combine free exactly what they allocated when any allocation fails" {
    // split allocates every share's data in a loop; an errdefer that walked all `n` entries
    // freed the never-initialised ones after a failure part-way through.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, splitCombineAndFree, .{"allocation-failure test secret"});
}

test "GF256 basic operations" {
    GF256.init();

    // Addition is XOR
    try std.testing.expectEqual(@as(u8, 0), GF256.add(5, 5));
    try std.testing.expectEqual(@as(u8, 6), GF256.add(5, 3));

    // Multiplication
    try std.testing.expectEqual(@as(u8, 0), GF256.multiply(0, 100));
    try std.testing.expectEqual(@as(u8, 0), GF256.multiply(100, 0));
    try std.testing.expectEqual(@as(u8, 1), GF256.multiply(1, 1));

    // Division
    try std.testing.expectEqual(@as(u8, 1), GF256.divide(5, 5));

    // Inverse
    for (1..256) |i| {
        const x: u8 = @intCast(i);
        const inv = GF256.inverse(x);
        try std.testing.expectEqual(@as(u8, 1), GF256.multiply(x, inv));
    }
}

/// The bytes that tie a share to its split: the set identifier.
fn shareIdentifier(share: *const Share) []const u8 {
    return &share.set_id;
}

test "shares carry no function of the secret: no SHA-256 of it, and each split has its own set identifier" {
    const allocator = std.testing.allocator;
    const secret = "correct horse battery staple";
    var digest: [32]u8 = undefined;
    crypto.hash.sha2.Sha256.hash(secret, &digest, .{});

    const a = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (a) |*share| share.deinit(allocator);
        allocator.free(a);
    }
    const b = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (b) |*share| share.deinit(allocator);
        allocator.free(b);
    }

    // Two splits of one secret are told apart by their identifiers, not linked by them.
    try std.testing.expect(!mem.eql(u8, shareIdentifier(&a[0]), shareIdentifier(&b[0])));
    for (a) |*share| {
        try std.testing.expectEqualSlices(u8, shareIdentifier(&a[0]), shareIdentifier(share));
        // No window of the serialised share is the start or end of SHA-256(secret).
        const bytes = try share.serialize(allocator);
        defer allocator.free(bytes);
        try std.testing.expect(mem.indexOf(u8, bytes, digest[0..4]) == null);
        try std.testing.expect(mem.indexOf(u8, bytes, digest[28..32]) == null);
    }
}

test "combine refuses shares mixed from two splits of the same secret" {
    const allocator = std.testing.allocator;
    const secret = "the same secret, split twice";
    const a = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (a) |*share| share.deinit(allocator);
        allocator.free(a);
    }
    const b = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (b) |*share| share.deinit(allocator);
        allocator.free(b);
    }
    // Distinct indices from two splits: structurally a set, but not one polynomial.
    const mixed = [_]Share{ a[0], b[1], b[2] };
    try std.testing.expectError(error.SetIdMismatch, SSS.combine(allocator, &mixed));
}

/// Shares written by zig-forge ae46b99a (format version 1): `zsss split -t 2 -n 3` of the 64
/// bytes 0x00..0x3f. That build recovers the secret from any two of them.
const v1_fixtures = [_][]const u8{
    @embedFile("testdata/v1-native-share-1.sss"),
    @embedFile("testdata/v1-native-share-2.sss"),
    @embedFile("testdata/v1-native-share-3.sss"),
};

test "a version-1 share is refused as a legacy format, distinct from any other bad share" {
    const allocator = std.testing.allocator;
    for (v1_fixtures) |bytes| {
        try std.testing.expectEqual(@as(u8, 1), bytes[0]);
        try std.testing.expectError(error.LegacyShareFormat, Share.deserialize(allocator, bytes));
        // Damage past the version byte does not turn it into a CRC or length error.
        var damaged: [80]u8 = bytes[0..80].*;
        damaged[40] ^= 0xff;
        try std.testing.expectError(error.LegacyShareFormat, Share.deserialize(allocator, &damaged));
        try std.testing.expectError(error.LegacyShareFormat, Share.deserialize(allocator, bytes[0..1]));
    }
    // Versions that never existed are a different refusal.
    var other: [80]u8 = v1_fixtures[0][0..80].*;
    for ([_]u8{ 0, 3, 255 }) |version| {
        other[0] = version;
        try std.testing.expectError(error.UnsupportedVersion, Share.deserialize(allocator, &other));
    }
}

test "fewer than threshold shares are consistent with every secret of their length" {
    // Two real shares of a 3-of-5 split plus a third built for a chosen secret recover that
    // secret, digest and all: the two real shares rule no secret out.
    const allocator = std.testing.allocator;
    const real = "the real secret!";
    const shares = try SSS.split(allocator, real, 3, 5);
    defer {
        for (shares) |*share| share.deinit(allocator);
        allocator.free(shares);
    }
    for ([_]*const [16]u8{ "the real secret!", "a different one!", "AAAAAAAAAAAAAAAA" }) |target| {
        var payload: [PAYLOAD_OVERHEAD + 16]u8 = undefined;
        const key: [DIGEST_KEY_LEN]u8 = @splat(0x42);
        payload[0..DIGEST_LEN].* = payloadDigest(&key, target);
        payload[DIGEST_LEN..PAYLOAD_OVERHEAD].* = key;
        payload[PAYLOAD_OVERHEAD..].* = target.*;

        // The polynomials through (0, payload) and the two real shares, evaluated at x = 3.
        const at_zero = Share{ .threshold = 3, .total_shares = 5, .index = 0, .set_id = shares[0].set_id, .data = &payload, .checksum = 0 };
        const basis = [_]Share{ at_zero, shares[0], shares[1] };
        var weights: [3]u8 = undefined;
        SSS.lagrangeWeights(&basis, shares[2].index, &weights);
        var forged_data: [payload.len]u8 = undefined;
        for (&forged_data, 0..) |*byte, b| byte.* = SSS.evaluateAt(&basis, &weights, b);
        var forged = shares[2];
        forged.data = &forged_data;

        const recovered = try SSS.combine(allocator, &.{ shares[0], shares[1], forged });
        defer {
            crypto.secureZero(u8, recovered);
            allocator.free(recovered);
        }
        try std.testing.expectEqualSlices(u8, target, recovered);
    }
}

test "the shared digest catches a corrupted share whose CRC is valid" {
    const allocator = std.testing.allocator;
    const secret = "digest-protected secret";
    const shares = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (shares) |*share| share.deinit(allocator);
        allocator.free(shares);
    }
    // One bit flipped in the digest, in R, and in the first and last secret bytes, each
    // re-serialised so the CRC is recomputed, as a deliberate edit or a bad copy would.
    for ([_]usize{ 0, DIGEST_LEN, PAYLOAD_OVERHEAD, PAYLOAD_OVERHEAD + secret.len - 1 }) |pos| {
        shares[1].data[pos] ^= 0x80;
        defer shares[1].data[pos] ^= 0x80;
        const bytes = try shares[1].serialize(allocator);
        defer allocator.free(bytes);
        var reread = try Share.deserialize(allocator, bytes);
        defer reread.deinit(allocator);
        try std.testing.expectError(error.SecretVerificationFailed, SSS.combine(allocator, &.{ shares[0], reread, shares[2] }));
    }
}

fn expectRoundTrip(allocator: Allocator, secret: []const u8, k: u8, n: u8) !void {
    const shares = try SSS.split(allocator, secret, k, n);
    defer {
        for (shares) |*share| share.deinit(allocator);
        allocator.free(shares);
    }
    // Every serialised share parses back unchanged.
    for (shares) |*share| {
        const bytes = try share.serialize(allocator);
        defer allocator.free(bytes);
        var reread = try Share.deserialize(allocator, bytes);
        defer reread.deinit(allocator);
        try std.testing.expectEqualSlices(u8, share.data, reread.data);
        try std.testing.expectEqualSlices(u8, &share.set_id, &reread.set_id);
    }
    // The first k, the last k, every share, and k shares taken from both ends recover it.
    var mixed: [255]Share = undefined;
    for (0..k) |i| mixed[i] = shares[if (i % 2 == 0) i / 2 else n - 1 - i / 2];
    for ([_][]const Share{ shares[0..k], shares[n - k ..], shares, mixed[0..k] }) |subset| {
        const recovered = try SSS.combine(allocator, subset);
        defer {
            crypto.secureZero(u8, recovered);
            allocator.free(recovered);
        }
        try std.testing.expectEqualSlices(u8, secret, recovered);
    }
    try std.testing.expectError(error.InsufficientShares, SSS.combine(allocator, shares[0 .. k - 1]));
}

test "split and combine round-trip for every threshold 2..n and edge secret sizes" {
    const allocator = std.testing.allocator;
    var secret: [4096]u8 = undefined;
    for (&secret, 0..) |*byte, i| byte.* = @truncate(i *% 151 +% 7);
    for ([_]u8{ 2, 3, 4, 5, 7 }) |n| {
        var k: u8 = 2;
        while (k <= n) : (k += 1) {
            for ([_]usize{ 1, 2, 15, 16, 17, 31, 32, 33, 64, 255, 256, 4096 }) |len| {
                try expectRoundTrip(allocator, secret[0..len], k, n);
            }
        }
    }
    try expectRoundTrip(allocator, secret[0..32], 2, 255);
    try expectRoundTrip(allocator, secret[0..32], 255, 255);

    // A threshold of 1 would put the secret in every share in the clear.
    try std.testing.expectError(error.ThresholdTooLow, SSS.split(allocator, "s", 1, 3));
    try std.testing.expectError(error.ThresholdExceedsShares, SSS.split(allocator, "s", 4, 3));
    try std.testing.expectError(error.EmptySecret, SSS.split(allocator, "", 2, 3));
}

test "version-2 shares round-trip through stego embedding" {
    const allocator = std.testing.allocator;
    const secret = "a 32-byte seed stand-in, exactly";
    const shares = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (shares) |*share| share.deinit(allocator);
        allocator.free(shares);
    }
    var carrier: [64 * 64 * 3]u8 = undefined;
    for (&carrier, 0..) |*px, i| px.* = @truncate(i *% 37 +% (i >> 7));

    var extracted: [3]Share = undefined;
    var made: usize = 0;
    defer for (extracted[0..made]) |*share| share.deinit(allocator);
    for (shares[1..4], 0..) |*share, i| {
        const bytes = try share.serialize(allocator);
        defer allocator.free(bytes);
        var pixels = carrier;
        try stego.embedInPixelsWithLayer(allocator, &pixels, bytes, if (i == 0) null else "photo password", null);
        const out = try stego.extractFromPixelsWithLayer(allocator, &pixels, if (i == 0) null else "photo password", null);
        defer allocator.free(out);
        try std.testing.expectEqualSlices(u8, bytes, out);
        extracted[i] = try Share.deserialize(allocator, out);
        made += 1;
    }
    const recovered = try SSS.combine(allocator, &extracted);
    defer allocator.free(recovered);
    try std.testing.expectEqualSlices(u8, secret, recovered);
}

test "SSS.combine checks every share past the threshold against the recovered polynomial" {
    const allocator = std.testing.allocator;
    const secret = "sixteen-byte-sec";
    const shares = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (shares) |*share| share.deinit(allocator);
        allocator.free(shares);
    }

    // All five consistent shares recover.
    const all = try SSS.combine(allocator, shares);
    defer {
        crypto.secureZero(u8, all);
        allocator.free(all);
    }
    try std.testing.expectEqualSlices(u8, secret, all);

    // One flipped bit in the fourth share: the first three still interpolate the secret, but
    // the fourth no longer lies on their polynomial and must not be ignored.
    shares[3].data[5] ^= 0x01;
    try std.testing.expectError(error.InconsistentShares, SSS.combine(allocator, shares));
    try std.testing.expectError(error.InconsistentShares, SSS.combine(allocator, shares[0..4]));
    // With the corrupt share among the first three the secret itself is wrong; refused either way.
    try std.testing.expect(std.meta.isError(SSS.combine(allocator, shares[1..5])));

    // Three intact shares still recover.
    const three = try SSS.combine(allocator, shares[0..3]);
    defer {
        crypto.secureZero(u8, three);
        allocator.free(three);
    }
    try std.testing.expectEqualSlices(u8, secret, three);
}

test "SSS split and combine" {
    const allocator = std.testing.allocator;
    GF256.init();

    const secret = "Hello, Shamir Secret Sharing!";

    // Split into 5 shares with threshold 3
    const shares = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (shares) |*share| {
            share.deinit(allocator);
        }
        allocator.free(shares);
    }

    // Combine using shares 1, 3, 5 (indices 0, 2, 4)
    var subset = [_]Share{ shares[0], shares[2], shares[4] };
    const recovered = try SSS.combine(allocator, &subset);
    defer allocator.free(recovered);

    try std.testing.expectEqualStrings(secret, recovered);
}

test "SSS different share combinations" {
    const allocator = std.testing.allocator;
    GF256.init();

    const secret = "Test secret data 12345";

    const shares = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (shares) |*share| {
            share.deinit(allocator);
        }
        allocator.free(shares);
    }

    // Try different combinations
    const combinations = [_][3]usize{
        .{ 0, 1, 2 },
        .{ 0, 1, 3 },
        .{ 0, 2, 4 },
        .{ 1, 2, 3 },
        .{ 2, 3, 4 },
    };

    for (combinations) |combo| {
        var subset = [_]Share{ shares[combo[0]], shares[combo[1]], shares[combo[2]] };
        const recovered = try SSS.combine(allocator, &subset);
        defer allocator.free(recovered);
        try std.testing.expectEqualStrings(secret, recovered);
    }
}

test "Share serialization roundtrip" {
    const allocator = std.testing.allocator;
    GF256.init();

    const secret = "Serialization test";

    var shares = try SSS.split(allocator, secret, 2, 3);
    defer {
        for (shares) |*share| {
            share.deinit(allocator);
        }
        allocator.free(shares);
    }

    // Serialize and deserialize first share
    const serialized = try shares[0].serialize(allocator);
    defer allocator.free(serialized);

    var deserialized = try Share.deserialize(allocator, serialized);
    defer deserialized.deinit(allocator);

    try std.testing.expectEqual(shares[0].version, deserialized.version);
    try std.testing.expectEqual(shares[0].threshold, deserialized.threshold);
    try std.testing.expectEqual(shares[0].total_shares, deserialized.total_shares);
    try std.testing.expectEqual(shares[0].index, deserialized.index);
    try std.testing.expectEqualSlices(u8, &shares[0].set_id, &deserialized.set_id);
    try std.testing.expectEqualSlices(u8, shares[0].data, deserialized.data);
}

// Combining shares that come from two INDEPENDENT splits of the SAME secret
// (same n,k and threshold, distinct indices) must return a clean error WITHOUT
// crashing or leaking: once a double free on the verification path (audit
// finding X-3). Each split carries its own random set identifier, so the mix is
// refused before interpolation.
test "SSS combine mismatched shares from two splits returns error, no crash" {
    const allocator = std.testing.allocator;
    GF256.init();

    const secret = "SAME-SECRET-VALUE-32-BYTES-LONG!";

    // Two independent splits of the same secret. Same params; the set
    // identifiers and the random polynomials differ.
    const split_a = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (split_a) |*s| s.deinit(allocator);
        allocator.free(split_a);
    }
    const split_b = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (split_b) |*s| s.deinit(allocator);
        allocator.free(split_b);
    }

    // Mix shares with DISTINCT indices (1 from A, 2 and 3 from B).
    var subset = [_]Share{ split_a[0], split_b[1], split_b[2] };
    try std.testing.expectError(error.SetIdMismatch, SSS.combine(allocator, &subset));
}

// Structural rejection: a share carrying an out-of-range x-coordinate (index 0)
// must be refused before any GF(256) interpolation runs, so it can never reach
// the division-by-zero @panic in GF256.divide.
test "SSS combine rejects index-zero share without crashing" {
    const allocator = std.testing.allocator;
    GF256.init();

    const secret = "0123456789ABCDEF";
    const shares = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (shares) |*s| s.deinit(allocator);
        allocator.free(shares);
    }

    // Copy the metadata of three shares but force one index to 0. We point the
    // data at the originals (no extra allocations) and never free through the
    // copies, so the original `shares` deinit remains the sole owner.
    const s_a = shares[0];
    var s_b = shares[1];
    const s_c = shares[2];
    s_b.index = 0;
    var subset = [_]Share{ s_a, s_b, s_c };

    try std.testing.expectError(error.DuplicateShareIndex, SSS.combine(allocator, &subset));
}

// Positive control: a correct k-of-n subset still recombines to the exact
// secret. Proves the double-free fix and the added structural guards did not
// regress the recovery path.
test "SSS combine round-trip still recovers exact secret" {
    const allocator = std.testing.allocator;
    GF256.init();

    const secret = "Round-trip integrity check 0xDEADBEEF";
    const shares = try SSS.split(allocator, secret, 3, 5);
    defer {
        for (shares) |*s| s.deinit(allocator);
        allocator.free(shares);
    }

    var subset = [_]Share{ shares[1], shares[3], shares[4] };
    const recovered = try SSS.combine(allocator, &subset);
    defer allocator.free(recovered);
    try std.testing.expectEqualStrings(secret, recovered);
}

// Regression: the share file name is formatted into a 256-byte buffer, and an
// `-o` directory too long for it used to reach `catch unreachable` (a panic in
// Debug, undefined behaviour in the ReleaseFast archives apps link). It must be
// refused with an error before any share is written.
test "SLIP-39 split into an output path too long for a share file name is an error" {
    // The CLI's file I/O is POSIX; the library suites also run on wasm32-wasi (a 32-bit
    // target) and this test is the only one in the file that reaches it.
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const config = Config{ .threshold = 2, .num_shares = 3, .iteration_exponent = 0 };
    const long_dir = "/zsss-no-such-dir/" ++ @as([300]u8, @splat('d'));
    try std.testing.expectError(
        error.NameTooLong,
        doSplitSlip39(allocator, &config, "0123456789abcdef", long_dir),
    );
}

/// `.zig-cache/tmp/<sub>/<name>`, the path of `name` inside a `std.testing.tmpDir`.
fn tmpPath(allocator: Allocator, tmp: *const std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name });
}

// The CLI's file helpers on every OS it builds for (POSIX open/read/write; the
// Win32 file API in win_file.zig): what is written reads back byte for byte, an
// existing file stays as it is, a directory is made once and making it again is
// not an error, and a missing input is FileNotFound.
test "CLI file I/O round-trips, never replaces a file, and makes directories" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmpPath(allocator, &tmp, "shares");
    defer allocator.free(dir);
    try makeDirectory(allocator, dir);
    try makeDirectory(allocator, dir);

    const file = try tmpPath(allocator, &tmp, "shares/share-1.txt");
    defer allocator.free(file);
    try std.testing.expect(!try nameTaken(allocator, file));
    _ = try createFile(allocator, file, "the first payload\x00\xff");
    try std.testing.expect(try nameTaken(allocator, file));
    try std.testing.expectError(error.FileExists, createFile(allocator, file, "short"));
    const back = try readFileAlloc(allocator, file, 1024);
    defer allocator.free(back);
    try std.testing.expectEqualStrings("the first payload\x00\xff", back);

    try std.testing.expectError(error.FileTooBig, readFileAlloc(allocator, file, 4));
    const missing = try tmpPath(allocator, &tmp, "no-such-file");
    defer allocator.free(missing);
    try std.testing.expectError(error.FileNotFound, readFileAlloc(allocator, missing, 1024));
}

extern "kernel32" fn CreateSymbolicLinkW(link: [*:0]const u16, target: [*:0]const u16, flags: u32) callconv(.winapi) u8;

/// Make `link` a symlink to `target`, or return false where this process may not.
fn makeTestSymlink(allocator: Allocator, target: []const u8, link: []const u8) !bool {
    if (builtin.os.tag == .windows) {
        const t = try std.unicode.utf8ToUtf16LeAllocZ(allocator, target);
        defer allocator.free(t);
        const l = try std.unicode.utf8ToUtf16LeAllocZ(allocator, link);
        defer allocator.free(l);
        // SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE: works in Developer Mode or elevated.
        return CreateSymbolicLinkW(l.ptr, t.ptr, 0x2) != 0;
    }
    const t = try allocator.dupeSentinel(u8, target, 0);
    defer allocator.free(t);
    const l = try allocator.dupeSentinel(u8, link, 0);
    defer allocator.free(l);
    return std.c.symlink(t.ptr, l.ptr) == 0;
}

// A symlink planted at an input or output path is never followed: reading through
// it is refused, and writing to it is refused with the link's target untouched (a
// share file name an attacker pre-creates must not redirect a secret elsewhere).
test "CLI file I/O refuses a planted symlink at the input and the output path" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const victim = try tmpPath(allocator, &tmp, "victim.txt");
    defer allocator.free(victim);
    _ = try createFile(allocator, victim, "original");
    const link = try tmpPath(allocator, &tmp, "share-1.txt");
    defer allocator.free(link);
    // A relative target resolves against the link's directory.
    if (!try makeTestSymlink(allocator, "victim.txt", link)) return error.SkipZigTest;

    try std.testing.expectError(if (builtin.os.tag == .windows) error.FileNotFound else error.IsSymbolicLink, readFileAlloc(allocator, link, 1024));
    try std.testing.expectError(error.FileExists, createFile(allocator, link, "secret share"));
    const after = try readFileAlloc(allocator, victim, 1024);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("original", after);
}

// Crypto test campaign 2026-10-11, track E E-3: `pos + data_len + 4` wrapped on a 32-bit
// target for a data length near 2^32, so the bound passed and the copy ran off the share.
test "Share.deserialize refuses a data length near 2^32 instead of wrapping the bound" {
    const allocator = std.testing.allocator;
    for ([_]u32{ 0xFFFFFFFF, 0xFFFFFFFD, 0xFFFFFFF0, 0x7FFFFFFF }) |len| {
        var bytes: [SHARE_HEADER_LEN + 8]u8 = @splat(0);
        bytes[0] = SHARE_FORMAT_VERSION;
        bytes[1] = 2; // threshold
        bytes[2] = 3; // total shares
        bytes[3] = 1; // index
        std.mem.writeInt(u32, bytes[4 + SET_ID_LEN ..][0..4], len, .little);
        try std.testing.expectError(error.ShareTooShort, Share.deserialize(allocator, &bytes));
    }
}

/// Runs command lines in a folder of its own. "@name" stands for a path in it.
const TestCli = struct {
    tmp: std.testing.TmpDir,

    fn init() TestCli {
        return .{ .tmp = std.testing.tmpDir(.{}) };
    }

    fn deinit(self: *TestCli) void {
        self.tmp.cleanup();
    }

    fn run(self: *TestCli, comptime line: []const []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var args: [line.len][]const u8 = undefined;
        for (line, &args) |word, *arg| arg.* = if (word[0] == '@') try tmpPath(arena.allocator(), &self.tmp, word[1..]) else word;

        const allocator = std.testing.allocator;
        var config = try parse(allocator, &args);
        defer config.deinit();
        try getSecrets(&config);
        switch (config.command) {
            .split => try doSplit(allocator, &config),
            .combine => try doCombine(allocator, &config),
            .verify => try doVerify(allocator, &config),
            .stego_embed => try doStegoEmbed(allocator, &config),
            .stego_extract => try doStegoExtract(allocator, &config),
            .ticket_keygen => try doTicketKeygen(allocator, &config),
            .ticket_create => try doTicketCreate(allocator, &config),
            .ticket_verify => try doTicketVerify(allocator, &config),
            .ticket_info => try doTicketInfo(allocator, &config),
            else => unreachable,
        }
    }

    fn put(self: *TestCli, name: []const u8, data: []const u8) !void {
        const path = try tmpPath(std.testing.allocator, &self.tmp, name);
        defer std.testing.allocator.free(path);
        _ = try createFile(std.testing.allocator, path, data);
    }

    fn expect(self: *TestCli, name: []const u8, data: []const u8) !void {
        const path = try tmpPath(std.testing.allocator, &self.tmp, name);
        defer std.testing.allocator.free(path);
        const found = try readFileAlloc(std.testing.allocator, path, 1 << 24);
        defer std.testing.allocator.free(found);
        try std.testing.expectEqualStrings(data, found);
    }

    fn exists(self: *TestCli, name: []const u8) !bool {
        const path = try tmpPath(std.testing.allocator, &self.tmp, name);
        defer std.testing.allocator.free(path);
        return nameTaken(std.testing.allocator, path);
    }

    fn putPicture(self: *TestCli, name: []const u8, size: u32) !void {
        const allocator = std.testing.allocator;
        const pixels = try allocator.alloc(u8, size * size * 3);
        defer allocator.free(pixels);
        for (pixels, 0..) |*p, i| p.* = @truncate(i *% 7);
        var image: stego.PngImage = .{ .width = size, .height = size, .bit_depth = 8, .color_type = 2, .pixels = pixels, .allocator = allocator };
        const png = try stego.encodePng(allocator, &image);
        defer allocator.free(png);
        // A text chunk after the header, as a picture from another program has.
        const text = "\x00\x00\x00\x03tEXta\x00b";
        const crc = std.hash.Crc32.hash(text[4..]);
        const whole = try mem.concat(allocator, u8, &.{ png[0..33], text, &mem.toBytes(mem.nativeToBig(u32, crc)), png[33..] });
        defer allocator.free(whole);
        try self.put(name, whole);
    }
};

test "a split never replaces share files, and keeps all or none of its own" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    var cli: TestCli = .init();
    defer cli.deinit();
    try cli.put("a", "first secret 16+");
    try cli.put("b", "second secret 16");
    try cli.run(&.{ "split", "-t", "2", "-n", "3", "-i", "@a", "-o", "@shares" });
    try std.testing.expectError(error.FileExists, cli.run(&.{ "split", "-t", "2", "-n", "5", "-i", "@b", "-o", "@shares" }));
    try std.testing.expect(!try cli.exists("shares/share-4.sss"));
    try cli.run(&.{ "combine", "@shares/share-1.sss", "@shares/share-3.sss", "-o", "@back" });
    try cli.expect("back", "first secret 16+");
    // The result of combine is not replaced either.
    try std.testing.expectError(error.FileExists, cli.run(&.{ "combine", "@shares/share-1.sss", "@shares/share-3.sss", "-o", "@back" }));

    try cli.run(&.{ "split", "--slip39", "-t", "2", "-n", "3", "-i", "@a", "-o", "@words" });
    try std.testing.expectError(error.FileExists, cli.run(&.{ "split", "--slip39", "-t", "2", "-n", "3", "-i", "@b", "-o", "@words" }));
    try cli.run(&.{ "combine", "@words/share-1.slip39", "@words/share-2.slip39", "-o", "@back2" });
    try cli.expect("back2", "first secret 16+");
}

test "a file set that cannot be finished leaves nothing behind" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var cli: TestCli = .init();
    defer cli.deinit();
    var set: FileSet = .{ .allocator = allocator };
    defer set.deinit();
    for ([_][]const u8{ "one", "no-such-folder/two" }) |name| {
        const path = try tmpPath(allocator, &cli.tmp, name);
        defer allocator.free(path);
        try set.add(path, try allocator.dupe(u8, "data"));
    }
    try std.testing.expectError(error.CreateFileFailed, set.write());
    try std.testing.expect(!try cli.exists("one"));
}

test "a file that cannot be read to its end is an error, not a short file" {
    // A folder opens for reading on POSIX, and reading it fails.
    if (builtin.os.tag == .wasi or builtin.os.tag == .windows) return error.SkipZigTest;
    try std.testing.expectError(error.ReadFailed, readFileAlloc(std.testing.allocator, ".", 1024));
}

test "options a command does not understand or use are refused" {
    const allocator = std.testing.allocator;
    const refused = [_][]const []const u8{
        &.{ "split", "--slip39", "-i", "x", "-p", "secret" },
        &.{ "split", "-i", "x", "--passphrase", "secret" },
        &.{ "split", "-i", "x", "--ask-passphrase" },
        &.{ "split", "--slip39", "--hex", "-i", "x" },
        &.{ "split", "--groups", "2of3", "-t", "2", "-i", "x" },
        &.{ "split", "--treshold", "2", "-i", "x" },
        &.{ "split", "-t", "two", "-i", "x" },
        &.{ "split", "-t", "256", "-i", "x" },
        &.{ "split", "-t", "2", "-t", "3", "-i", "x" },
        &.{ "split", "-i", "x", "-t" },
        &.{ "split", "-i", "x", "extra" },
        &.{ "combine", "x", "y", "-p", "secret" },
        &.{ "verify", "x", "--passphrase", "secret" },
        &.{ "stego", "embed", "--image", "x", "-i", "y", "--pasword", "secret" },
        &.{ "stego", "embed", "--image", "x", "-i", "y", "-p", "a", "--ask-password" },
        &.{ "stego", "embed", "--ask-password", "--password-file", "x" },
        &.{ "stego", "extract", "--image", "x", "--layer", "300" },
        &.{ "stego", "extract", "--image", "x", "--add" },
        &.{ "ticket", "verify", "--image", "x", "--layer", "3" },
        &.{ "ticket", "sell" },
        &.{ "stego", "embed", "--image", "x", "-i", "-", "--password-file", "-" },
        &.{ "combine", "-", "-" },
        &.{"spilt"},
        &.{"--slpi39"},
    };
    for (refused) |line| {
        if (parse(allocator, line)) |config| {
            var c = config;
            c.deinit();
            std.debug.print("accepted: {s}\n", .{line[line.len - 1]});
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.Usage, err);
    }
    // An option may come before the command.
    var config = try parse(allocator, &.{ "--slip39", "split", "--passphrase", "p", "-t", "2", "-n", "3", "-i", "x", "-v" });
    defer config.deinit();
    try std.testing.expect(config.slip39_mode and config.threshold == 2);
    try std.testing.expectEqualStrings("p", config.passphrase.?);
}

test "shares and recovered secrets are for their owner only" {
    if (builtin.os.tag == .wasi or builtin.os.tag == .windows) return error.SkipZigTest;
    var cli: TestCli = .init();
    defer cli.deinit();
    try cli.put("a", "sixteen bytes ok");
    try cli.run(&.{ "split", "-t", "2", "-n", "2", "-i", "@a", "-o", "@shares" });
    try cli.run(&.{ "combine", "@shares/share-1.sss", "@shares/share-2.sss", "-o", "@back" });
    const io = std.testing.io;
    for ([_]struct { []const u8, u32 }{ .{ "shares/share-1.sss", 0o600 }, .{ "back", 0o600 }, .{ "shares", 0o700 } }) |entry| {
        const stat = try cli.tmp.dir.statFile(io, entry[0], .{});
        try std.testing.expectEqual(entry[1], @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    }
}

test "hex shares are read back by combine and verify" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var cli: TestCli = .init();
    defer cli.deinit();
    try cli.put("a", "sixteen bytes ok");
    try cli.run(&.{ "split", "--hex", "-t", "2", "-n", "3", "-i", "@a", "-o", "@shares" });
    try cli.run(&.{ "verify", "@shares/share-2.sss" });
    try cli.run(&.{ "combine", "@shares/share-1.sss", "@shares/share-3.sss", "-o", "@back" });
    try cli.expect("back", "sixteen bytes ok");

    for ([_][2][]const u8{
        .{ "0102ff", "\x01\x02\xff" },
        .{ " 0102FF\r\n", "\x01\x02\xff" },
        .{ "\x02\x03 binary\n", "\x02\x03 binary\n" },
        .{ "abc", "abc" },
        .{ "", "" },
    }) |case| {
        const bytes = try shareBytes(allocator, case[0]);
        defer allocator.free(bytes);
        try std.testing.expectEqualStrings(case[1], bytes);
    }
}

test "a password can come from a file" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    var cli: TestCli = .init();
    defer cli.deinit();
    try cli.put("a", "sixteen bytes ok");
    try cli.put("pw", "correct horse\r\n");
    try cli.put("empty", "\n");
    try std.testing.expectError(error.Usage, cli.run(&.{ "split", "--slip39", "--passphrase-file", "@empty", "-i", "@a", "-o", "@words" }));
    try std.testing.expect(!try cli.exists("words"));
    try cli.run(&.{ "split", "--slip39", "--passphrase-file", "@pw", "-t", "2", "-n", "2", "-i", "@a", "-o", "@words" });
    try cli.run(&.{ "combine", "@words/share-1.slip39", "@words/share-2.slip39", "--passphrase", "correct horse", "-o", "@back" });
    try cli.expect("back", "sixteen bytes ok");
}

test "hiding data never destroys what an image holds" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    var cli: TestCli = .init();
    defer cli.deinit();
    try cli.putPicture("photo.png", 1100);
    try cli.put("a", "first");
    try cli.put("b", "second");

    // The whole image, twice: under the same password, another one, and none.
    try cli.run(&.{ "stego", "embed", "--image", "@photo.png", "-i", "@a", "-p", "pa", "-o", "@one.png" });
    try std.testing.expectError(error.LayerOccupied, cli.run(&.{ "stego", "embed", "--image", "@one.png", "-i", "@b", "-p", "pa", "-o", "@x" }));
    try std.testing.expectError(error.LayerOccupied, cli.run(&.{ "stego", "embed", "--image", "@one.png", "-i", "@b", "-p", "pb", "-o", "@x" }));
    try std.testing.expectError(error.LayerOccupied, cli.run(&.{ "stego", "embed", "--image", "@one.png", "-i", "@b", "-o", "@x" }));
    try std.testing.expectError(error.LayerOccupied, cli.run(&.{ "stego", "embed", "--image", "@one.png", "-i", "@b", "-p", "pb", "-l", "3", "-o", "@x" }));
    try std.testing.expectError(error.LayerOccupied, cli.run(&.{ "ticket", "create", "--image", "@one.png", "-e", "E", "-c", "1", "--key", "@k", "-p", "pw", "-o", "@x" }));
    try std.testing.expect(!try cli.exists("x"));

    // Layers, which go side by side for someone who says so.
    try cli.run(&.{ "stego", "embed", "--image", "@photo.png", "-i", "@a", "-p", "pa", "-l", "0", "-o", "@l0.png" });
    try std.testing.expectError(error.LayerOccupied, cli.run(&.{ "stego", "embed", "--image", "@l0.png", "-i", "@b", "-p", "pa", "-l", "0", "--add", "-o", "@x" }));
    try cli.run(&.{ "stego", "embed", "--image", "@l0.png", "-i", "@b", "-p", "pb", "-l", "1", "--add", "-o", "@l1.png" });
    try cli.run(&.{ "stego", "extract", "--image", "@l1.png", "-p", "pa", "-l", "0", "-o", "@a2" });
    try cli.run(&.{ "stego", "extract", "--image", "@l1.png", "-p", "pb", "-l", "1", "-o", "@b2" });
    try cli.expect("a2", "first");
    try cli.expect("b2", "second");
}

test "tickets: a key, tickets signed with it, and the checks at the door" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var cli: TestCli = .init();
    defer cli.deinit();
    try cli.putPicture("poster.png", 700);
    try cli.put("kp", "key password");
    try cli.run(&.{ "ticket", "keygen", "-o", "@org", "--password-file", "@kp" });
    try cli.run(&.{ "ticket", "keygen", "-o", "@other", "--password-file", "@kp" });
    try std.testing.expectError(error.FileExists, cli.run(&.{ "ticket", "keygen", "-o", "@org", "--password-file", "@kp" }));

    try std.testing.expectError(error.WrongPassword, cli.run(&.{ "ticket", "create", "--image", "@poster.png", "-e", "E", "--key", "@org.key", "-p", "wrong", "-o", "@t" }));
    try std.testing.expectError(error.NotAKeyFile, cli.run(&.{ "ticket", "create", "--image", "@poster.png", "-e", "E", "--key", "@org.pub", "-p", "x", "-o", "@t" }));
    inline for (.{ .{ "-c", "0" }, .{ "-c", "257" }, .{ "--pwd-length", "11" }, .{ "--expires", "1000" } }) |bad|
        try std.testing.expectError(error.Usage, cli.run(&.{ "ticket", "create", "--image", "@poster.png", "-e", "E", "--key", "@org.key", "--password-file", "@kp", "-o", "@t", bad[0], bad[1] }));
    try std.testing.expect(!try cli.exists("t.png"));
    try cli.run(&.{ "ticket", "create", "--image", "@poster.png", "-e", "E", "-c", "2", "--seat-prefix", "A-", "--key", "@org.key", "--password-file", "@kp", "-o", "@t" });

    // The second ticket's password, from the list.
    const list_path = try tmpPath(allocator, &cli.tmp, "t_passwords.txt");
    defer allocator.free(list_path);
    const list = try readFileAlloc(allocator, list_path, 4096);
    defer allocator.free(list);
    const mark = "Password: ";
    const password = list[mem.findScalarLast(u8, list[0 .. list.len - 1], '\n').?..];
    try cli.put("pw", password[mem.find(u8, password, mark).? + mark.len ..][0..16]);
    try std.testing.expect(mem.endsWith(u8, list, "Seat: A-2\n"));

    try cli.run(&.{ "ticket", "verify", "--image", "@t.png", "--organizer", "@org.pub", "-e", "E", "--password-file", "@pw" });
    try cli.run(&.{ "ticket", "info", "--image", "@t.png", "--password-file", "@pw" });
    try std.testing.expectError(error.InvalidTicket, cli.run(&.{ "ticket", "verify", "--image", "@t.png", "--organizer", "@org.pub", "-e", "F", "--password-file", "@pw" }));
    try std.testing.expectError(error.InvalidTicket, cli.run(&.{ "ticket", "verify", "--image", "@t.png", "--organizer", "@other.pub", "--password-file", "@pw" }));
    try std.testing.expectError(error.NoTicketFound, cli.run(&.{ "ticket", "verify", "--image", "@t.png", "--organizer", "@org.pub", "-p", "nobody's" }));
    try std.testing.expectError(error.MissingKeyFile, cli.run(&.{ "ticket", "verify", "--image", "@t.png", "--password-file", "@pw" }));
    try std.testing.expectError(error.NotAKeyFile, cli.run(&.{ "ticket", "verify", "--image", "@t.png", "--organizer", "@pw", "--password-file", "@pw" }));
}

test "nothing is hidden for empty data" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    var cli: TestCli = .init();
    defer cli.deinit();
    try cli.putPicture("photo.png", 100);
    try cli.put("empty", "");
    try std.testing.expectError(error.EmptyInput, cli.run(&.{ "stego", "embed", "--image", "@photo.png", "-i", "@empty", "-o", "@x" }));
    try std.testing.expect(!try cli.exists("x"));
}

test "undoing a write leaves a file that has taken the name" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var cli: TestCli = .init();
    defer cli.deinit();
    const path = try tmpPath(allocator, &cli.tmp, "share");
    defer allocator.free(path);
    const id = try createFile(allocator, path, "ours");
    try std.testing.expect(id != null);
    try cli.put("theirs", "theirs");
    const theirs = try tmpPath(allocator, &cli.tmp, "theirs");
    defer allocator.free(theirs);
    const from = try allocator.dupeSentinel(u8, theirs, 0);
    defer allocator.free(from);
    const to = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(to);
    try std.testing.expectEqual(0, std.c.rename(from.ptr, to.ptr));
    try std.testing.expect(!removeFile(allocator, path, id));
    try cli.expect("share", "theirs");
}

test "a set that is stopped half way leaves nothing behind" {
    if (builtin.os.tag == .wasi or builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var cli: TestCli = .init();
    defer cli.deinit();
    var set: FileSet = .{ .allocator = allocator };
    defer set.deinit();
    const path = try tmpPath(allocator, &cli.tmp, "one");
    defer allocator.free(path);
    try set.add(path, try allocator.dupe(u8, "data"));
    const watch: Watch = .start();
    defer watch.stop();
    var made: [1]?FileId = undefined;
    var written: usize = 0;
    _ = std.c.raise(.TERM);
    try std.testing.expectError(error.Interrupted, set.writeAll(&watch, &made, &written));
    try std.testing.expectEqual(0, written);
    try std.testing.expect(!try cli.exists("one"));
}
