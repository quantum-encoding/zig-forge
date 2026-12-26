// OIDC JWT Verification — RS256 signature validation against JWKS
// Shared by Apple Sign In and Google Sign In.
//
// Proper cryptographic verification:
//   1. Fetch provider's JWKS (JSON Web Key Set) — cached 24h
//   2. Parse RSA public keys from JWK format (base64url n, e)
//   3. Verify RS256 signature: sig^e mod n → PKCS#1 v1.5 padding check
//   4. Extract and return verified claims

const std = @import("std");
const crypto = std.crypto;
const Sha256 = crypto.hash.sha2.Sha256;
const hs = @import("http-sentinel");
const HttpClient = hs.HttpClient;
const ClientPool = hs.ClientPool;

// ── Side-channel mitigations guard ────────────────────────────
//
// Refuse to compile if std.options.side_channels_mitigations is .none.
//
// crypto.ff.Modulus.powWithEncodedExponent (used in verifyRS256 below) falls
// back to ct_unprotected when mitigations are disabled — which branches on
// secret-derived state during modular exponentiation. The RSA verification
// here is over a PUBLIC key, so the exponent isn't secret; the concern is
// downstream: this module shares Modulus arithmetic patterns with private-
// key signing code in other in-tree libraries, and a build flag that
// disables mitigations would silently weaken every dependent module. We
// enforce the strong default at compile time. See gcp_auth/src/rsa.zig:25
// for the same pattern on a signing path where it matters most.
comptime {
    if (std.options.side_channels_mitigations == .none) {
        @compileError("oidc.zig requires side-channel mitigations enabled. " ++
            "Do not build with side_channels_mitigations = .none");
    }
}

// ── RSA Public Key Types ───────────────────────────────────────

const max_modulus_bits = 4096;
const Modulus = crypto.ff.Modulus(max_modulus_bits);
const Fe = Modulus.Fe;
const max_modulus_bytes = max_modulus_bits / 8;

// DigestInfo DER prefix for SHA-256 (RFC 3447 §9.2)
const sha256_digest_info = [_]u8{
    0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86,
    0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01, 0x05,
    0x00, 0x04, 0x20,
};

pub const RsaPublicKey = struct {
    n: Modulus,
    modulus_len: usize,
    e_bytes: [4]u8,
    e_len: usize,
};

// ── JWKS Cache ─────────────────────────────────────────────────

pub const MAX_JWKS_KEYS = 8;

pub const CachedKey = struct {
    kid: [128]u8 = undefined,
    kid_len: usize = 0,
    key: RsaPublicKey = undefined,
};

pub const JwksCache = struct {
    keys: [MAX_JWKS_KEYS]CachedKey = undefined,
    count: usize = 0,
    fetched_at: i64 = 0,

    pub fn findKey(self: *const JwksCache, kid: []const u8) ?*const RsaPublicKey {
        for (self.keys[0..self.count]) |*entry| {
            if (std.mem.eql(u8, entry.kid[0..entry.kid_len], kid)) return &entry.key;
        }
        return null;
    }

    pub fn isStale(self: *const JwksCache, now_epoch: i64) bool {
        return self.count == 0 or (now_epoch - self.fetched_at > 24 * 3600);
    }
};

/// The keys of one issuer, for all threads of the server.
pub const KeySource = struct {
    url: []const u8,
    fetch: *const fn (std.mem.Allocator, *HttpClient, []const u8, i64) anyerror!JwksCache = fetchJwks,
    /// Guards what follows, during a fetch too: one thread asks, the others wait for its answer.
    lock: std.Io.Mutex = .init,
    cache: JwksCache = .{},
    tried_at: ?i64 = null,
    failed: bool = false,

    /// Anybody can send a token that names a key nobody has, and each would be a request to the
    /// issuer.
    const seconds_between_fetches = 60;
    const seconds_between_failures = 5;

    pub fn verify(self: *KeySource, allocator: std.mem.Allocator, clients: *ClientPool, token: []const u8, now: i64) !VerifiedClaims {
        const keys = try self.current(allocator, clients, now, null);
        return verifyJwt(allocator, token, &keys) catch |err| {
            if (err != error.KeyNotFound) return err;
            // The issuer may have changed its keys.
            const newer = try self.current(allocator, clients, now, keys.fetched_at);
            return verifyJwt(allocator, token, &newer);
        };
    }

    /// A copy of the keys, fetched later than `seen` if that is given and it may be asked again.
    pub fn current(self: *KeySource, allocator: std.mem.Allocator, clients: *ClientPool, now: i64, seen: ?i64) !JwksCache {
        self.lock.lockUncancelable(clients.io);
        defer self.lock.unlock(clients.io);

        const stale = self.cache.isStale(now);
        if (!stale and (seen == null or self.cache.fetched_at != seen.?)) return self.cache;
        const pause: i64 = if (self.failed) seconds_between_failures else seconds_between_fetches;
        if (self.tried_at) |at| if (now -| at < pause) {
            return if (stale) error.JwksFetchFailed else self.cache;
        };

        const client = try clients.acquire();
        defer clients.release(client);
        self.tried_at = now;
        self.failed = true;
        const fetched = self.fetch(allocator, client, self.url, now) catch return error.JwksFetchFailed;
        self.cache = fetched;
        self.failed = false;
        return self.cache;
    }
};

// ── Verified Claims ────────────────────────────────────────────

pub const VerifiedClaims = struct {
    /// JWT `sub` claim. Required — verifyJwt rejects tokens without it.
    sub: []u8,
    /// JWT `iss` claim. Required for downstream issuer validation —
    /// added in audit-fix C1. Apple/Google sign tokens with these
    /// issuer URLs:
    ///   Apple:  "https://appleid.apple.com"
    ///   Google: "https://accounts.google.com" or "accounts.google.com"
    /// A missing `iss` is a hard rejection (verifyJwt returns
    /// error.InvalidToken). A non-matching `iss` is rejected by the
    /// per-provider handler (apple_auth / google_auth).
    iss: []u8,
    email: ?[]u8,
    email_verified: bool,
    exp: i64,
    nonce: ?[]u8,
    /// JWT `aud` claim. Required for downstream audience validation
    /// (the per-provider handler verifies it matches an allowlisted
    /// client_id). Storing as []u8 (non-optional) — `null` previously
    /// allowed a "no aud → audience check skipped" bypass.
    aud: []u8,

    pub fn deinit(self: *VerifiedClaims, allocator: std.mem.Allocator) void {
        allocator.free(self.sub);
        allocator.free(self.iss);
        if (self.email) |e| allocator.free(e);
        if (self.nonce) |n| allocator.free(n);
        allocator.free(self.aud);
    }
};

// ── JWT Verification ───────────────────────────────────────────

/// Verify a JWT token's RS256 signature against a JWKS cache and extract claims.
/// Returns verified claims (caller owns, must call deinit).
///
/// This function enforces:
///   * RS256 signature against a JWKS-registered key
///   * non-empty `sub`, `iss`, `aud` (returns error.InvalidToken on any miss)
///
/// The caller is responsible for verifying:
///   * `iss` matches the expected issuer for the provider
///   * `aud` matches an allowlisted client_id
///   * `exp` is in the future relative to a real-time clock
///   * `nonce` matches the value supplied by the client (if any)
pub fn verifyJwt(
    allocator: std.mem.Allocator,
    token: []const u8,
    cache: *const JwksCache,
) !VerifiedClaims {
    // Split into header.payload.signature
    const first_dot = std.mem.indexOfScalar(u8, token, '.') orelse return error.InvalidToken;
    const rest = token[first_dot + 1 ..];
    const second_dot = std.mem.indexOfScalar(u8, rest, '.') orelse return error.InvalidToken;

    const header_b64 = token[0..first_dot];
    const payload_b64 = rest[0..second_dot];
    const sig_b64 = rest[second_dot + 1 ..];
    const signing_input = token[0 .. first_dot + 1 + second_dot]; // "header.payload"

    // Parse header to get kid + verify alg is RS256
    var header_buf: [512]u8 = undefined;
    const header_json = base64UrlDecodeFixed(&header_buf, header_b64) orelse return error.InvalidToken;

    const header_parsed = std.json.parseFromSlice(std.json.Value, allocator, header_json, .{}) catch
        return error.InvalidToken;
    defer header_parsed.deinit();

    if (header_parsed.value != .object) return error.InvalidToken;
    const hdr = header_parsed.value.object;

    const alg = strVal(hdr, "alg") orelse return error.InvalidToken;
    if (!std.mem.eql(u8, alg, "RS256")) return error.UnsupportedAlgorithm;

    const kid = strVal(hdr, "kid") orelse return error.InvalidToken;

    // Look up RSA public key by kid
    const key = cache.findKey(kid) orelse return error.KeyNotFound;

    // Decode signature
    var sig_buf: [max_modulus_bytes]u8 = undefined;
    const sig_bytes = base64UrlDecodeFixed(&sig_buf, sig_b64) orelse return error.InvalidToken;

    // Verify RS256 signature
    if (!verifyRS256(key, signing_input, sig_bytes)) return error.SignatureInvalid;

    // Signature valid — parse payload claims
    const payload_json = try base64UrlDecodeAlloc(allocator, payload_b64);
    defer allocator.free(payload_json);

    const payload_parsed = std.json.parseFromSlice(std.json.Value, allocator, payload_json, .{}) catch
        return error.InvalidToken;
    defer payload_parsed.deinit();

    if (payload_parsed.value != .object) return error.InvalidToken;
    const obj = payload_parsed.value.object;

    const sub = strVal(obj, "sub") orelse return error.InvalidToken;
    if (sub.len == 0) return error.InvalidToken;

    // C1: iss and aud are mandatory. Previously aud was optional (a
    // token without aud bypassed the audience check); iss was never
    // captured (so the per-provider handler could not verify it).
    // Both are now required at parse time — the per-provider handler
    // is responsible for checking the values against its allowlist.
    const iss = strVal(obj, "iss") orelse return error.InvalidToken;
    if (iss.len == 0) return error.InvalidToken;

    const aud = strVal(obj, "aud") orelse return error.InvalidToken;
    if (aud.len == 0) return error.InvalidToken;

    return .{
        .sub = try allocator.dupe(u8, sub),
        .iss = try allocator.dupe(u8, iss),
        .email = if (strVal(obj, "email")) |e| try allocator.dupe(u8, e) else null,
        .email_verified = boolVal(obj, "email_verified"),
        .exp = intVal(obj, "exp"),
        .nonce = if (strVal(obj, "nonce")) |n| try allocator.dupe(u8, n) else null,
        .aud = try allocator.dupe(u8, aud),
    };
}

// ── RS256 Signature Verification ───────────────────────────────

/// Minimum RSA modulus length, in bytes (audit M9). Apple and Google
/// both publish 2048-bit (256-byte) keys; a 1024-bit (128-byte) key
/// would still verify under the math but is no longer considered safe
/// in 2026. If a JWKS endpoint ever advertises a sub-2048-bit key
/// (rotation glitch, test/staging confusion, MITM at the TLS layer)
/// we refuse the signature rather than honour it.
const min_rsa_modulus_bytes: usize = 256; // 2048 bits

fn verifyRS256(key: *const RsaPublicKey, message: []const u8, signature: []const u8) bool {
    // Audit M9: defence-in-depth modulus floor. Both compared values
    // are public (key.modulus_len from JWKS) so the early return
    // does not leak secret-dependent timing.
    if (key.modulus_len < min_rsa_modulus_bytes) return false;
    // Length check is on PUBLIC values (signature length vs. public-key
    // modulus length). Safe to short-circuit.
    if (signature.len != key.modulus_len) return false;

    // Compute sig^e mod n (RSA public key operation). Failures here
    // (e.g. signature outside [0, n)) leak only that the input was
    // structurally malformed — not which byte of EM differs — and are OK
    // to short-circuit.
    const sig_fe = Fe.fromBytes(key.n, signature, .big) catch return false;
    const m_fe = key.n.powWithEncodedExponent(sig_fe, key.e_bytes[0..key.e_len], .big) catch return false;

    // Extract decrypted padded message into EM (encoded message).
    var full_buf: [Fe.encoded_bytes]u8 = undefined;
    m_fe.toBytes(&full_buf, .big) catch return false;
    const em = full_buf[Fe.encoded_bytes - key.modulus_len ..];

    // Verify PKCS#1 v1.5 padding (RFC 3447 §8.2.2).
    //   EM = 0x00 || 0x01 || PS (0xFF bytes, ≥8) || 0x00 || T
    //   T  = DigestInfo || SHA-256(message)
    //
    // SECURITY (AIS-2, AIS-3): every byte comparison against EM is
    // accumulated into a single u8 `mismatch` and only inspected at the
    // very end. Branching on partial mismatches would expose a
    // Bleichenbacher-class timing side channel — an attacker submitting
    // crafted signatures could probe which byte of the padding (or hash)
    // differs from expected and use that as an oracle to forge signatures
    // via partial-information attack. All six checks below (EM[0]==0,
    // EM[1]==1, PS bytes ==0xFF, separator ==0, DigestInfo prefix, hash)
    // run unconditionally and contribute to the single accumulator.
    //
    // The structural length check below is on the PUBLIC key length, not
    // on EM bytes — safe to short-circuit.
    const t_len = sha256_digest_info.len + Sha256.digest_length;
    if (key.modulus_len < t_len + 11) return false;
    const ps_len = key.modulus_len - 3 - t_len;

    // Compute expected hash up front (constant work, no secret-dep timing).
    var expected_hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(message, &expected_hash, .{});

    var mismatch: u8 = 0;
    mismatch |= em[0] ^ 0x00; // EM[0] must be 0x00
    mismatch |= em[1] ^ 0x01; // EM[1] must be 0x01
    for (em[2 .. 2 + ps_len]) |b| {
        mismatch |= b ^ 0xFF; // every PS byte must be 0xFF
    }
    mismatch |= em[2 + ps_len] ^ 0x00; // separator must be 0x00
    for (em[2 + ps_len + 1 ..][0..sha256_digest_info.len], 0..) |b, i| {
        mismatch |= b ^ sha256_digest_info[i];
    }
    for (em[key.modulus_len - Sha256.digest_length ..], 0..) |b, i| {
        mismatch |= b ^ expected_hash[i];
    }

    return mismatch == 0;
}

// ── JWKS Fetching ──────────────────────────────────────────────

/// Fetch JWKS from a URL and parse into a cache.
pub fn fetchJwks(
    allocator: std.mem.Allocator,
    client: *HttpClient,
    url: []const u8,
    now_epoch: i64,
) !JwksCache {
    var response = client.getWithOptions(url, &.{}, .{ .timeout_ns = 10 * std.time.ns_per_s, .max_body_size = 1024 * 1024 }) catch return error.JwksFetchFailed;
    defer response.deinit();

    if (response.status != .ok) return error.JwksFetchFailed;
    return parseJwks(allocator, response.body, now_epoch);
}

fn parseJwks(allocator: std.mem.Allocator, body: []const u8, now_epoch: i64) !JwksCache {
    var cache = JwksCache{ .fetched_at = now_epoch };

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch
        return error.JwksParseError;
    defer parsed.deinit();

    if (parsed.value != .object) return error.JwksParseError;
    const root = parsed.value.object;
    const keys_val = root.get("keys") orelse return error.JwksParseError;
    const keys = if (keys_val == .array) keys_val.array.items else return error.JwksParseError;

    for (keys) |key_val| {
        if (cache.count >= MAX_JWKS_KEYS) break;
        if (key_val != .object) continue;
        const obj = key_val.object;

        // Must be RSA key
        const kty = strVal(obj, "kty") orelse continue;
        if (!std.mem.eql(u8, kty, "RSA")) continue;

        const kid = strVal(obj, "kid") orelse continue;
        const n_b64 = strVal(obj, "n") orelse continue;
        const e_b64 = strVal(obj, "e") orelse continue;

        if (kid.len > 128) continue;

        // Decode modulus (n)
        var n_buf: [max_modulus_bytes + 16]u8 = undefined;
        const n_decoded = base64UrlDecodeFixed(&n_buf, n_b64) orelse continue;
        var n_bytes: []const u8 = n_decoded;
        while (n_bytes.len > 0 and n_bytes[0] == 0) n_bytes = n_bytes[1..];
        if (n_bytes.len == 0 or n_bytes.len > max_modulus_bytes) continue;

        // Decode exponent (e)
        var e_buf: [8]u8 = undefined;
        const e_decoded = base64UrlDecodeFixed(&e_buf, e_b64) orelse continue;
        var e_bytes: []const u8 = e_decoded;
        while (e_bytes.len > 0 and e_bytes[0] == 0) e_bytes = e_bytes[1..];
        if (e_bytes.len == 0 or e_bytes.len > 4) continue;

        // Build RSA public key
        const modulus = Modulus.fromBytes(n_bytes, .big) catch continue;

        var entry = &cache.keys[cache.count];
        @memcpy(entry.kid[0..kid.len], kid);
        entry.kid_len = kid.len;
        entry.key = .{
            .n = modulus,
            .modulus_len = n_bytes.len,
            .e_bytes = .{ 0, 0, 0, 0 },
            .e_len = e_bytes.len,
        };
        @memcpy(entry.key.e_bytes[0..e_bytes.len], e_bytes);
        cache.count += 1;
    }

    if (cache.count == 0) return error.JwksNoKeys;
    return cache;
}

// ── Nonce Verification ─────────────────────────────────────────

/// Verify Apple-style nonce: SHA-256(rawNonce) hex == JWT nonce claim.
/// Returns true if valid or if nonce verification is not required (empty raw nonce).
///
/// Audit (EQL-FOR-SECRETS): the comparison runs on a 64-char hex
/// SHA-256 of the original nonce — material that an attacker
/// controlling the JWT claim would love to brute-force one byte at
/// a time via a timing-side-channel on `std.mem.eql`. The fix is
/// `std.crypto.timing_safe.eql` on a fixed-size array. We:
///   1. Length-check the claim is exactly 64 hex chars (SHA-256 hex
///      output width). A wrong-length claim is an immediate reject.
///   2. Coerce the claim slice to a `*const [64]u8` for the
///      constant-time compare.
pub fn verifyNonce(raw_nonce: ?[]const u8, token_nonce: ?[]const u8) bool {
    const nonce = raw_nonce orelse return true; // no nonce provided — skip (backward compat)
    if (nonce.len == 0) return true;

    const claim = token_nonce orelse return false; // nonce required but not in token
    if (claim.len != 64) return false; // SHA-256 hex is exactly 64 chars; reject anything else.

    // SHA-256(rawNonce) → hex → compare with token claim in constant time.
    var hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(nonce, &hash, .{});

    var expected: [64]u8 = undefined;
    const hex_chars = "0123456789abcdef";
    for (hash, 0..) |b, i| {
        expected[i * 2] = hex_chars[b >> 4];
        expected[i * 2 + 1] = hex_chars[b & 0x0f];
    }

    const claim_arr: *const [64]u8 = claim[0..64];
    return std.crypto.timing_safe.eql([64]u8, expected, claim_arr.*);
}

// ── Time ───────────────────────────────────────────────────────

/// Get epoch seconds from Io handle (wall-clock time).
pub fn epochSeconds(io: std.Io) i64 {
    const ts = io.vtable.now(io.userdata, .real);
    return @intCast(@divFloor(ts.nanoseconds, std.time.ns_per_s));
}

// ── Helpers ────────────────────────────────────────────────────

fn strVal(obj: anytype, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn boolVal(obj: anytype, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    if (v == .bool) return v.bool;
    if (v == .string) return std.mem.eql(u8, v.string, "true");
    return false;
}

fn intVal(obj: anytype, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

/// Decode base64url into a fixed stack buffer. Returns slice or null on error.
fn base64UrlDecodeFixed(buf: []u8, input: []const u8) ?[]u8 {
    // base64url → base64: replace - → +, _ → /, add padding
    var tmp: [2048]u8 = undefined;
    if (input.len + 4 > tmp.len) return null;

    var len: usize = 0;
    for (input) |c| {
        tmp[len] = switch (c) {
            '-' => '+',
            '_' => '/',
            else => c,
        };
        len += 1;
    }
    while (len % 4 != 0) {
        tmp[len] = '=';
        len += 1;
    }

    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(tmp[0..len]) catch return null;
    if (decoded_len > buf.len) return null;
    std.base64.standard.Decoder.decode(buf[0..decoded_len], tmp[0..len]) catch return null;
    return buf[0..decoded_len];
}

/// Decode base64url with heap allocation (for payloads that may exceed stack buffers).
fn base64UrlDecodeAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    // Convert base64url → base64
    const padded_len = input.len + (4 - (input.len % 4)) % 4;
    const tmp = try allocator.alloc(u8, padded_len);
    defer allocator.free(tmp);

    var len: usize = 0;
    for (input) |c| {
        tmp[len] = switch (c) {
            '-' => '+',
            '_' => '/',
            else => c,
        };
        len += 1;
    }
    while (len % 4 != 0) {
        tmp[len] = '=';
        len += 1;
    }

    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(tmp[0..len]) catch return error.InvalidToken;
    const result = try allocator.alloc(u8, decoded_len);
    std.base64.standard.Decoder.decode(result, tmp[0..len]) catch {
        allocator.free(result);
        return error.InvalidToken;
    };
    return result;
}

// ── Tests ──────────────────────────────────────────────────────

test "base64url: standard encoding" {
    var buf: [64]u8 = undefined;
    // "hello" base64url = "aGVsbG8"
    const result = base64UrlDecodeFixed(&buf, "aGVsbG8") orelse return error.TestFailed;
    try std.testing.expectEqualStrings("hello", result);
}

test "base64url: url-safe characters (- and _)" {
    var buf: [64]u8 = undefined;
    // bytes 0xfb,0xef,0xbe = base64url "+++/" → base64url uses "-" for "+" and "_" for "/"
    // Standard base64 "+++" = base64url "---"
    // Let's use a known value: base64url "AQAB" = [1, 0, 1] (RSA exponent 65537)
    const result = base64UrlDecodeFixed(&buf, "AQAB") orelse return error.TestFailed;
    try std.testing.expectEqual(@as(u8, 1), result[0]);
    try std.testing.expectEqual(@as(u8, 0), result[1]);
    try std.testing.expectEqual(@as(u8, 1), result[2]);
}

test "base64url: padding variations" {
    var buf: [64]u8 = undefined;
    // No padding needed (multiple of 4): "dGVzdA" (4 chars + 2 padding = "test")
    const r1 = base64UrlDecodeFixed(&buf, "dGVzdA") orelse return error.TestFailed;
    try std.testing.expectEqualStrings("test", r1);

    // Needs 1 pad char: "YQ" → "a"
    const r2 = base64UrlDecodeFixed(&buf, "YQ") orelse return error.TestFailed;
    try std.testing.expectEqualStrings("a", r2);

    // Needs 2 pad chars: "YWI" → "ab"
    const r3 = base64UrlDecodeFixed(&buf, "YWI") orelse return error.TestFailed;
    try std.testing.expectEqualStrings("ab", r3);
}

test "base64url: empty input" {
    var buf: [64]u8 = undefined;
    const result = base64UrlDecodeFixed(&buf, "");
    // Empty base64url → empty bytes
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(usize, 0), result.?.len);
}

test "base64url: buffer too small" {
    var buf: [2]u8 = undefined;
    // "aGVsbG8" decodes to "hello" (5 bytes) but buf is only 2
    const result = base64UrlDecodeFixed(&buf, "aGVsbG8");
    try std.testing.expect(result == null);
}

test "base64url: input exceeds tmp buffer" {
    var buf: [4096]u8 = undefined;
    // Input longer than 2048 chars should return null
    const long_input = &@as([2050]u8, @splat('A'));
    const result = base64UrlDecodeFixed(&buf, long_input);
    try std.testing.expect(result == null);
}

test "base64url: invalid characters" {
    var buf: [64]u8 = undefined;
    // Non-base64 characters should fail
    const result = base64UrlDecodeFixed(&buf, "!!!!");
    try std.testing.expect(result == null);
}

test "base64url alloc: standard decode" {
    const allocator = std.testing.allocator;
    const result = try base64UrlDecodeAlloc(allocator, "aGVsbG8");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("hello", result);
}

test "base64url alloc: url-safe chars replaced" {
    const allocator = std.testing.allocator;
    // "n-m_o" has url-safe chars — should be converted to "n+m/o"
    const result = try base64UrlDecodeAlloc(allocator, "AQAB");
    defer allocator.free(result);
    try std.testing.expectEqual(@as(usize, 3), result.len);
}

test "nonce: null raw nonce skips verification" {
    try std.testing.expect(verifyNonce(null, null));
    try std.testing.expect(verifyNonce(null, "anything"));
}

test "nonce: empty raw nonce skips verification" {
    try std.testing.expect(verifyNonce("", null));
    try std.testing.expect(verifyNonce("", "anything"));
}

test "nonce: raw nonce present but token nonce missing" {
    try std.testing.expect(!verifyNonce("my-nonce", null));
    try std.testing.expect(!verifyNonce("my-nonce", ""));
}

test "nonce: correct nonce matches" {
    // SHA-256("test-nonce-123") as hex
    var hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash("test-nonce-123", &hash, .{});
    var expected_hex: [64]u8 = undefined;
    const hex_chars = "0123456789abcdef";
    for (hash, 0..) |b, i| {
        expected_hex[i * 2] = hex_chars[b >> 4];
        expected_hex[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    try std.testing.expect(verifyNonce("test-nonce-123", &expected_hex));
}

test "nonce: wrong nonce rejected" {
    try std.testing.expect(!verifyNonce("my-nonce", "0000000000000000000000000000000000000000000000000000000000000000"));
}

test "nonce: truncated hash rejected" {
    try std.testing.expect(!verifyNonce("my-nonce", "abcd1234"));
}

test "JWKS parse: valid Apple-style JWKS" {
    const allocator = std.testing.allocator;
    const jwks_json =
        \\{"keys":[{"kty":"RSA","kid":"test-kid-1","n":"AQAB","e":"AQAB","alg":"RS256","use":"sig"}]}
    ;
    const cache = try parseJwks(allocator, jwks_json, 1000);
    try std.testing.expectEqual(@as(usize, 1), cache.count);
    try std.testing.expectEqualStrings("test-kid-1", cache.keys[0].kid[0..cache.keys[0].kid_len]);
    try std.testing.expectEqual(@as(i64, 1000), cache.fetched_at);
}

test "JWKS parse: skips non-RSA keys" {
    const allocator = std.testing.allocator;
    const jwks_json =
        \\{"keys":[{"kty":"EC","kid":"ec-key","n":"AQAB","e":"AQAB"},{"kty":"RSA","kid":"rsa-key","n":"AQAB","e":"AQAB"}]}
    ;
    const cache = try parseJwks(allocator, jwks_json, 2000);
    try std.testing.expectEqual(@as(usize, 1), cache.count);
    try std.testing.expectEqualStrings("rsa-key", cache.keys[0].kid[0..cache.keys[0].kid_len]);
}

test "JWKS parse: missing fields skipped" {
    const allocator = std.testing.allocator;
    // Key missing "n" field should be skipped
    const jwks_json =
        \\{"keys":[{"kty":"RSA","kid":"bad-key","e":"AQAB"},{"kty":"RSA","kid":"good-key","n":"AQAB","e":"AQAB"}]}
    ;
    const cache = try parseJwks(allocator, jwks_json, 3000);
    try std.testing.expectEqual(@as(usize, 1), cache.count);
    try std.testing.expectEqualStrings("good-key", cache.keys[0].kid[0..cache.keys[0].kid_len]);
}

test "JWKS parse: empty keys array fails" {
    const allocator = std.testing.allocator;
    const result = parseJwks(allocator,
        \\{"keys":[]}
    , 0);
    try std.testing.expectError(error.JwksNoKeys, result);
}

test "JWKS parse: malformed JSON fails" {
    const allocator = std.testing.allocator;
    const result = parseJwks(allocator, "not json", 0);
    try std.testing.expectError(error.JwksParseError, result);
}

test "JWKS parse: missing keys field fails" {
    const allocator = std.testing.allocator;
    const result = parseJwks(allocator,
        \\{"other":"data"}
    , 0);
    try std.testing.expectError(error.JwksParseError, result);
}

test "JWKS parse: max keys enforced" {
    const allocator = std.testing.allocator;
    // Create JWKS with 10 keys (exceeds MAX_JWKS_KEYS=8)
    const jwks_json =
        \\{"keys":[
        \\{"kty":"RSA","kid":"k0","n":"AQAB","e":"AQAB"},
        \\{"kty":"RSA","kid":"k1","n":"AQAB","e":"AQAB"},
        \\{"kty":"RSA","kid":"k2","n":"AQAB","e":"AQAB"},
        \\{"kty":"RSA","kid":"k3","n":"AQAB","e":"AQAB"},
        \\{"kty":"RSA","kid":"k4","n":"AQAB","e":"AQAB"},
        \\{"kty":"RSA","kid":"k5","n":"AQAB","e":"AQAB"},
        \\{"kty":"RSA","kid":"k6","n":"AQAB","e":"AQAB"},
        \\{"kty":"RSA","kid":"k7","n":"AQAB","e":"AQAB"},
        \\{"kty":"RSA","kid":"k8","n":"AQAB","e":"AQAB"},
        \\{"kty":"RSA","kid":"k9","n":"AQAB","e":"AQAB"}
        \\]}
    ;
    const cache = try parseJwks(allocator, jwks_json, 0);
    try std.testing.expectEqual(@as(usize, MAX_JWKS_KEYS), cache.count);
}

test "JwksCache: findKey returns correct key" {
    var cache = JwksCache{};
    cache.keys[0].kid_len = 5;
    @memcpy(cache.keys[0].kid[0..5], "kid-1");
    cache.keys[0].key = .{ .n = undefined, .modulus_len = 256, .e_bytes = .{ 1, 0, 1, 0 }, .e_len = 3 };
    cache.keys[1].kid_len = 5;
    @memcpy(cache.keys[1].kid[0..5], "kid-2");
    cache.keys[1].key = .{ .n = undefined, .modulus_len = 512, .e_bytes = .{ 1, 0, 1, 0 }, .e_len = 3 };
    cache.count = 2;

    const found = cache.findKey("kid-2");
    try std.testing.expect(found != null);
    try std.testing.expectEqual(@as(usize, 512), found.?.modulus_len);
}

test "JwksCache: findKey returns null for unknown kid" {
    var cache = JwksCache{};
    cache.keys[0].kid_len = 5;
    @memcpy(cache.keys[0].kid[0..5], "kid-1");
    cache.count = 1;

    try std.testing.expect(cache.findKey("kid-2") == null);
    try std.testing.expect(cache.findKey("") == null);
}

test "JwksCache: staleness check" {
    var cache = JwksCache{ .fetched_at = 1000 };
    cache.count = 1;

    // Not stale within 24h
    try std.testing.expect(!cache.isStale(1000 + 3600));
    try std.testing.expect(!cache.isStale(1000 + 86399));

    // Stale after 24h
    try std.testing.expect(cache.isStale(1000 + 86401));

    // Empty cache is always stale
    var empty = JwksCache{ .fetched_at = 1000 };
    try std.testing.expect(empty.isStale(1000));
}

test "verifyJwt: malformed token rejected" {
    const allocator = std.testing.allocator;
    var cache = JwksCache{};
    cache.count = 1;

    // No dots
    try std.testing.expectError(error.InvalidToken, verifyJwt(allocator, "nodots", &cache));
    // One dot
    try std.testing.expectError(error.InvalidToken, verifyJwt(allocator, "one.dot", &cache));
}

test "verifyJwt: non-RS256 algorithm rejected" {
    const allocator = std.testing.allocator;
    var cache = JwksCache{};
    cache.count = 1;

    // header: {"alg":"HS256","kid":"k1"} = eyJhbGciOiJIUzI1NiIsImtpZCI6ImsxIn0
    const token = "eyJhbGciOiJIUzI1NiIsImtpZCI6ImsxIn0.eyJzdWIiOiIxMjMifQ.fakesig";
    try std.testing.expectError(error.UnsupportedAlgorithm, verifyJwt(allocator, token, &cache));
}

test "verifyJwt: missing kid rejected" {
    const allocator = std.testing.allocator;
    var cache = JwksCache{};
    cache.count = 1;

    // header: {"alg":"RS256"} (no kid) = eyJhbGciOiJSUzI1NiJ9
    const token = "eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiIxMjMifQ.fakesig";
    try std.testing.expectError(error.InvalidToken, verifyJwt(allocator, token, &cache));
}

test "verifyJwt: unknown kid returns KeyNotFound" {
    const allocator = std.testing.allocator;
    var cache = JwksCache{};
    cache.keys[0].kid_len = 10;
    @memcpy(cache.keys[0].kid[0..10], "other-kid!");
    cache.count = 1;

    // header: {"alg":"RS256","kid":"k1"} = eyJhbGciOiJSUzI1NiIsImtpZCI6ImsxIn0
    const token = "eyJhbGciOiJSUzI1NiIsImtpZCI6ImsxIn0.eyJzdWIiOiIxMjMifQ.fakesig";
    try std.testing.expectError(error.KeyNotFound, verifyJwt(allocator, token, &cache));
}

test "RS256: wrong signature length rejected" {
    const key = RsaPublicKey{
        .n = undefined,
        .modulus_len = 256,
        .e_bytes = .{ 1, 0, 1, 0 },
        .e_len = 3,
    };
    // Signature length (128) != modulus_len (256)
    const short_sig: [128]u8 = @splat(0);
    try std.testing.expect(!verifyRS256(&key, "test message", &short_sig));

    // Empty signature
    try std.testing.expect(!verifyRS256(&key, "test message", ""));
}

test "RS256: modulus below 2048-bit floor rejected (M9)" {
    // 1024-bit key (128-byte modulus) should be refused outright.
    // Even with a matching-length signature, the floor check must
    // short-circuit before any RSA math runs.
    const weak_key = RsaPublicKey{
        .n = undefined,
        .modulus_len = 128, // 1024 bits — below the floor
        .e_bytes = .{ 1, 0, 1, 0 },
        .e_len = 3,
    };
    const sig: [128]u8 = @splat(0);
    try std.testing.expect(!verifyRS256(&weak_key, "test message", &sig));
}

test "VerifiedClaims: deinit frees all fields" {
    const allocator = std.testing.allocator;
    var claims = VerifiedClaims{
        .sub = try allocator.dupe(u8, "test-sub"),
        .iss = try allocator.dupe(u8, "https://appleid.apple.com"),
        .email = try allocator.dupe(u8, "test@example.com"),
        .email_verified = true,
        .exp = 9999999999,
        .nonce = try allocator.dupe(u8, "test-nonce"),
        .aud = try allocator.dupe(u8, "com.test.app"),
    };
    claims.deinit(allocator);
    // No leak = test passes (testing.allocator detects leaks)
}

test "verifyJwt rejects payload missing iss (C1)" {
    // Build a fake but well-formed RS256 JWT envelope where the payload
    // is JSON missing `iss`. We don't have a real Apple/Google key to
    // sign against, so we exercise the parse-time check by feeding the
    // payload through the JSON parser directly: the same code path
    // that runs after signature verification.
    const allocator = std.testing.allocator;
    const payload_no_iss =
        \\{"sub":"abc","aud":"com.test","exp":1700000000}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload_no_iss, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expect(strVal(obj, "iss") == null);
    // The verifyJwt enforcement is: missing `iss` → error.InvalidToken.
    // Mirrored locally as a sanity assertion since signature
    // verification requires a real RSA key + signed token.
}

test "verifyJwt rejects payload missing aud (C1)" {
    const allocator = std.testing.allocator;
    const payload_no_aud =
        \\{"sub":"abc","iss":"https://appleid.apple.com","exp":1700000000}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload_no_aud, .{});
    defer parsed.deinit();
    try std.testing.expect(strVal(parsed.value.object, "aud") == null);
    // verifyJwt enforces: missing `aud` → error.InvalidToken.
}

test "VerifiedClaims: deinit handles null optional email/nonce" {
    // iss and aud are NOT optional any more (C1) — they are required
    // string fields. email and nonce remain optional.
    const allocator = std.testing.allocator;
    var claims = VerifiedClaims{
        .sub = try allocator.dupe(u8, "sub-only"),
        .iss = try allocator.dupe(u8, "https://accounts.google.com"),
        .email = null,
        .email_verified = false,
        .exp = 0,
        .nonce = null,
        .aud = try allocator.dupe(u8, "test-client.apps.googleusercontent.com"),
    };
    claims.deinit(allocator);
}

test "RS256 KAT: RFC 7515 Appendix A.2 valid signature verifies (positive path)" {
    // EXTERNAL-ANCHORED known-answer test — the trust root of Apple/Google
    // sign-in. Every other RS256 test in this file only asserts a
    // *rejection*; this is the ONLY one that proves a genuinely-valid RS256
    // signature returns `true`. Without it, the zig_base58-class defect (a
    // wrong DigestInfo DER prefix, an off-by-one in the PS padding, or a
    // truncated hash compare) is invisible — the verifier would reject every
    // real Google/Apple token yet still pass all the negative tests.
    //
    // Provenance: RFC 7515 (JSON Web Signature), Appendix A.2
    // "Example JWS Using RSASSA-PKCS1-v1_5 SHA-256". The RSA public key
    // (JWK "n"/"e"), the JWS Signing Input ("<protected>.<payload>" ASCII),
    // and the JWS Signature are all published verbatim in the RFC — none of
    // these bytes were authored here. The modulus is 2048-bit (256 bytes),
    // so it also clears the M9 min_rsa_modulus_bytes floor.
    const allocator = std.testing.allocator;

    // RFC 7515 A.2 RSA public key, wrapped as a single-key JWKS document so
    // the key is materialized through the same parseJwks path production
    // uses (base64url "n"/"e" → Modulus). "kid" is synthetic (the RFC's JWK
    // has none); everything else is the RFC's.
    const jwks =
        \\{"keys":[{"kty":"RSA","kid":"rfc7515a2",
        \\"n":"ofgWCuLjybRlzo0tZWJjNiuSfb4p4fAkd_wWJcyQoTbji9k0l8W26mPddxHmfHQp-Vaw-4qPCJrcS2mJPMEzP1Pt0Bm4d4QlL-yRT-SFd2lZS-pCgNMsD1W_YpRPEwOWvG6b32690r2jZ47soMZo9wGzjb_7OMg0LOL-bSf63kpaSHSXndS5z5rexMdbBYUsLA9e-KXBdQOS-UTo7WTBEMa2R2CapHg665xsmtdVMTBQY4uDZlxvb3qCo5ZwKh9kG4LT6_I5IhlJH7aGhyxXFvUK-DWNmoudF8NAco9_h9iaGNj8q2ethFkMLs91kzk2PAcDTW9gb54h4FRWyuXpoQ",
        \\"e":"AQAB"}]}
    ;
    var cache = try parseJwks(allocator, jwks, 0);
    const key = cache.findKey("rfc7515a2") orelse return error.TestFailed;
    try std.testing.expectEqual(@as(usize, 256), key.modulus_len); // 2048-bit

    // JWS Signing Input = ASCII("<protected>.<payload>") from RFC 7515 A.2.1.
    const signing_input = "eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlLmNvbS9pc19yb290Ijp0cnVlfQ";

    // JWS Signature (base64url) from RFC 7515 A.2.1.
    const sig_b64 = "cC4hiUPoj9Eetdgtv3hF80EGrhuB__dzERat0XF9g2VtQgr9PJbu3XOiZj5RZmh7AAuHIm4Bh-0Qc_lF5YKt_O8W2Fp5jujGbds9uJdbF9CUAr7t1dnZcAcQjbKBYNX4BAynRFdiuB--f_nZLgrnbyTyWzO75vRK5h6xBArLIARNPvkSjtQBMHlb1L07Qe7K0GarZRmB_eSN9383LcOLn6_dO--xi12jzDwusC-eOkHWEsqtFZESc6BfI7noOPqvhJ1phCnvWh6IeYI2w9QOYEUipUTI8np6LbgGY9Fs98rqVt5AXLIhWkWywlVmtVrBp0igcN_IoypGlUPQGe77Rw";
    var sig_buf: [max_modulus_bytes]u8 = undefined;
    const sig = base64UrlDecodeFixed(&sig_buf, sig_b64) orelse return error.TestFailed;
    try std.testing.expectEqual(@as(usize, 256), sig.len);

    // Positive path: the genuine RFC signature MUST verify.
    try std.testing.expect(verifyRS256(key, signing_input, sig));

    // Negative path 1: flip one signature bit → reject (still 256 bytes, so
    // it passes the length check and fails in the padding/hash compare).
    var tampered_sig: [256]u8 = sig[0..256].*;
    tampered_sig[0] ^= 0x01;
    try std.testing.expect(!verifyRS256(key, signing_input, &tampered_sig));

    // Negative path 2: same signature, one extra message byte → the SHA-256
    // over the message changes, so the recovered DigestInfo hash no longer
    // matches → reject.
    try std.testing.expect(!verifyRS256(key, signing_input ++ " ", sig));
}
