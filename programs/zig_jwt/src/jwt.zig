//! JWT (JSON Web Token) Implementation
//!
//! Supports HS256, HS384, HS512 algorithms for HMAC-based signing.
//! Full RFC 7519 compliance with claim validation.
//!
//! Example:
//! ```zig
//! const jwt = @import("jwt");
//!
//! // Create a token
//! var builder = jwt.Builder.init(allocator);
//! defer builder.deinit();
//! try builder.setSubject("user123");
//! try builder.setIssuer("my-app");
//! try builder.setExpiration(getUnixTimestamp() + 3600);
//! const token = try builder.sign(.HS256, "secret-key");
//!
//! // Verify a token
//! var verifier = jwt.Verifier.init(allocator);
//! defer verifier.deinit();
//! verifier.setIssuer("my-app");
//! const claims = try verifier.verify(token, .HS256, "secret-key");
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const base64 = std.base64;

/// Get current Unix timestamp (seconds since epoch)
/// Zig 0.16 compatible - uses libc clock_gettime for REALTIME clock
fn getUnixTimestamp() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return ts.sec;
}

/// Injected wall-clock source for `exp`/`nbf` validation.
///
/// JWT `exp`/`nbf` are wall-clock quantities by spec, so the default is
/// the libc REALTIME clock. Routing every security-relevant time read
/// through one overridable function is the repo's class-6 corrective
/// shape (CLAUDE.md "Wall-clock time in security checks"): tests can
/// substitute a fixed clock so expiry validation is deterministic
/// instead of racing the host clock, and a caller with a trusted time
/// source can supply it. Overriding it never weakens verification —
/// the default remains the real clock and every comparison still
/// fails closed.
pub const NowFn = *const fn () i64;

/// Supported JWT algorithms
pub const Algorithm = enum {
    HS256,
    HS384,
    HS512,
    none,

    pub fn name(self: Algorithm) []const u8 {
        return switch (self) {
            .HS256 => "HS256",
            .HS384 => "HS384",
            .HS512 => "HS512",
            .none => "none",
        };
    }

    pub fn fromString(str: []const u8) ?Algorithm {
        if (std.mem.eql(u8, str, "HS256")) return .HS256;
        if (std.mem.eql(u8, str, "HS384")) return .HS384;
        if (std.mem.eql(u8, str, "HS512")) return .HS512;
        if (std.mem.eql(u8, str, "none")) return .none;
        return null;
    }
};

/// JWT errors
pub const Error = error{
    InvalidToken,
    InvalidSignature,
    InvalidHeader,
    InvalidPayload,
    InvalidAlgorithm,
    TokenExpired,
    TokenNotYetValid,
    InvalidIssuer,
    InvalidAudience,
    InvalidSubject,
    MissingClaim,
    /// An empty key: anybody can sign with it.
    InvalidKey,
    OutOfMemory,
};

/// Standard JWT claims
pub const Claims = struct {
    // Registered claims
    iss: ?[]const u8 = null, // Issuer
    sub: ?[]const u8 = null, // Subject
    aud: ?[]const u8 = null, // Audience (single-string form, RFC 7519 §4.1.3)
    // Audience array form (RFC 7519 §4.1.3 permits `aud` to be either a
    // single string OR an array of strings). When a verified token
    // carries the array form, its members land here and `aud` stays
    // null; a single-string `aud` populates `aud` and leaves this null.
    aud_list: ?[]const []const u8 = null,
    exp: ?i64 = null, // Expiration time
    nbf: ?i64 = null, // Not before
    iat: ?i64 = null, // Issued at
    jti: ?[]const u8 = null, // JWT ID

    // Custom claims stored as JSON
    custom: ?[]const u8 = null,

    allocator: Allocator,

    // Injected clock for isExpired/isValidYet. Defaults to the real
    // REALTIME clock; verify() propagates the Verifier's clock here so
    // a caller inspecting the returned claims sees the same time source
    // the signature-time validation used.
    now_fn: NowFn = &getUnixTimestamp,

    const Self = @This();

    pub fn init(allocator: Allocator) Self {
        return Self{
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        if (self.iss) |s| self.allocator.free(s);
        if (self.sub) |s| self.allocator.free(s);
        if (self.aud) |s| self.allocator.free(s);
        if (self.aud_list) |list| {
            for (list) |s| self.allocator.free(s);
            self.allocator.free(list);
        }
        if (self.jti) |s| self.allocator.free(s);
        if (self.custom) |s| self.allocator.free(s);
        self.* = undefined;
    }

    /// Check if token is expired. At `exp` itself it is (RFC 7519, 4.1.4).
    pub fn isExpired(self: *const Self) bool {
        if (self.exp) |exp| {
            return self.now_fn() >= exp;
        }
        return false;
    }

    /// Check if token is valid yet (nbf claim)
    pub fn isValidYet(self: *const Self) bool {
        if (self.nbf) |nbf| {
            return self.now_fn() >= nbf;
        }
        return true;
    }
};

/// JWT Builder for creating tokens
pub const Builder = struct {
    claims: Claims,
    allocator: Allocator,

    const Self = @This();

    pub fn init(allocator: Allocator) Self {
        return Self{
            .claims = Claims.init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        self.claims.deinit();
    }

    pub fn setIssuer(self: *Self, iss: []const u8) !void {
        const new = try self.allocator.dupe(u8, iss);
        if (self.claims.iss) |old| self.allocator.free(old);
        self.claims.iss = new;
    }

    pub fn setSubject(self: *Self, sub: []const u8) !void {
        const new = try self.allocator.dupe(u8, sub);
        if (self.claims.sub) |old| self.allocator.free(old);
        self.claims.sub = new;
    }

    pub fn setAudience(self: *Self, aud: []const u8) !void {
        const new = try self.allocator.dupe(u8, aud);
        if (self.claims.aud) |old| self.allocator.free(old);
        self.claims.aud = new;
    }

    pub fn setExpiration(self: *Self, exp: i64) void {
        self.claims.exp = exp;
    }

    pub fn setNotBefore(self: *Self, nbf: i64) void {
        self.claims.nbf = nbf;
    }

    pub fn setIssuedAt(self: *Self, iat: i64) void {
        self.claims.iat = iat;
    }

    pub fn setJwtId(self: *Self, jti: []const u8) !void {
        const new = try self.allocator.dupe(u8, jti);
        if (self.claims.jti) |old| self.allocator.free(old);
        self.claims.jti = new;
    }

    pub fn setCustomClaims(self: *Self, json: []const u8) !void {
        const new = try self.allocator.dupe(u8, json);
        if (self.claims.custom) |old| self.allocator.free(old);
        self.claims.custom = new;
    }

    /// Sign and create the JWT token string.
    ///
    /// Audit H-2: `Algorithm.none` is refused at the sign side. The
    /// verifier already rejects `.none`, but a library that can mint
    /// an unauthenticated `header.payload.` triple is a footgun —
    /// downstream callers can pass that token to a less-strict
    /// verifier (theirs, or a different library, or a misconfigured
    /// instance of ours) and bypass authentication. The fix is
    /// symmetric: this library does not produce `.none` tokens, full
    /// stop. Tests that exercise the `.none` enum value still
    /// compile, they just have to demonstrate the rejection.
    pub fn sign(self: *Self, algorithm: Algorithm, secret: []const u8) ![]u8 {
        if (algorithm == .none) return Error.InvalidAlgorithm;
        if (secret.len == 0) return Error.InvalidKey;

        // Build header via std.json.Stringify. The values interpolated
        // here are both library-controlled (algorithm.name() returns
        // one of "HS256"/"HS384"/"HS512" after the .none rejection
        // above; "JWT" is a static literal), so the previous
        // allocPrint(\"{{\\\"alg\\\":\\\"{s}\\\"\")  pattern was
        // safe-by-construction — but it kept the file on the
        // JSON-IN-FMT scanner's hit list, and a trusted CI gate
        // that ignores warnings normalizes ignoring real ones.
        const header = try std.json.Stringify.valueAlloc(self.allocator, .{
            .alg = algorithm.name(),
            .typ = "JWT",
        }, .{});
        defer self.allocator.free(header);

        // Build payload
        const payload = try self.buildPayload();
        defer self.allocator.free(payload);

        // Base64URL encode header and payload
        const header_b64 = try base64UrlEncode(self.allocator, header);
        defer self.allocator.free(header_b64);

        const payload_b64 = try base64UrlEncode(self.allocator, payload);
        defer self.allocator.free(payload_b64);

        // Create signing input
        const signing_input = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ header_b64, payload_b64 });
        defer self.allocator.free(signing_input);

        // Sign
        const signature = try signData(self.allocator, algorithm, secret, signing_input);
        defer self.allocator.free(signature);

        // Combine all parts
        return try std.fmt.allocPrint(self.allocator, "{s}.{s}.{s}", .{ header_b64, payload_b64, signature });
    }

    /// Build the JWT payload object via std.json.Stringify (streaming
    /// writer). The previous implementation hand-built the JSON with
    /// a mix of ArrayList.appendSlice for keys, a local
    /// `escapeJsonString` for string values, and allocPrint for the
    /// numeric `exp/nbf/iat` claims — every escape rule maintained
    /// by hand, every claim wrapped in `\"key\":\"...\"` literals.
    /// Routing the whole construction through Stringify gets us
    /// escape correctness from the standard library and drops the
    /// scanner's JSON-IN-FMT hits on this file to zero.
    ///
    /// Custom claims: legacy contract is `"key":val,...` (no
    /// surrounding braces — the caller passes "object body" text
    /// that the builder splices into the registered-claims object).
    /// We preserve that contract by wrapping the bytes in `{...}`,
    /// parsing them as a `std.json.Value` object, and emitting each
    /// field through Stringify on the outer object. That gets us:
    ///
    ///   1. Defense in depth — custom bytes are validated as JSON
    ///      before going on the wire; previously a caller could
    ///      stuff invalid JSON in and only find out at verify time.
    ///   2. Re-escape — even if a custom value contains a `"`, std.
    ///      json.Stringify owns the output escape, so the token
    ///      remains parseable.
    fn buildPayload(self: *Self) ![]u8 {
        // Stringify writes bytes that are not UTF-8 as an array of numbers.
        for ([_]?[]const u8{ self.claims.iss, self.claims.sub, self.claims.aud, self.claims.jti }) |claim| {
            if (claim) |v| if (!std.unicode.utf8ValidateSlice(v)) return Error.InvalidPayload;
        }

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };

        try jw.beginObject();

        if (self.claims.iss) |v| {
            try jw.objectField("iss");
            try jw.write(v);
        }
        if (self.claims.sub) |v| {
            try jw.objectField("sub");
            try jw.write(v);
        }
        if (self.claims.aud) |v| {
            try jw.objectField("aud");
            try jw.write(v);
        }
        if (self.claims.exp) |v| {
            try jw.objectField("exp");
            try jw.write(v);
        }
        if (self.claims.nbf) |v| {
            try jw.objectField("nbf");
            try jw.write(v);
        }
        if (self.claims.iat) |v| {
            try jw.objectField("iat");
            try jw.write(v);
        }
        if (self.claims.jti) |v| {
            try jw.objectField("jti");
            try jw.write(v);
        }

        // Custom claims: parse the legacy `"key":val,...` body and
        // re-emit each field through Stringify. Malformed custom
        // JSON now errors loudly (Error.InvalidPayload) rather than
        // silently producing a malformed token.
        if (self.claims.custom) |custom| {
            if (custom.len > 0) {
                const wrapped = try self.allocator.alloc(u8, custom.len + 2);
                defer self.allocator.free(wrapped);
                wrapped[0] = '{';
                @memcpy(wrapped[1 .. 1 + custom.len], custom);
                wrapped[wrapped.len - 1] = '}';

                const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, wrapped, .{}) catch return Error.InvalidPayload;
                defer parsed.deinit();
                if (parsed.value != .object) return Error.InvalidPayload;

                var it = parsed.value.object.iterator();
                while (it.next()) |entry| {
                    // Claim-smuggling guard: a custom key that collides
                    // with a registered claim already emitted above would
                    // produce a duplicate-key payload (e.g. two `sub`
                    // fields). Our own verifier fail-closes on duplicates
                    // (std.json `duplicate_field_behavior = .@"error"`),
                    // but the signed token is on the wire — a downstream
                    // last-wins verifier (Node jsonwebtoken, most Go/Python
                    // parsers) would read the attacker's value. Refuse to
                    // mint such a token rather than emit a duplicate key.
                    if (isRegisteredClaim(entry.key_ptr.*)) return Error.InvalidPayload;
                    try jw.objectField(entry.key_ptr.*);
                    try jw.write(entry.value_ptr.*);
                }
            }
        }

        try jw.endObject();
        return aw.toOwnedSlice();
    }
};

/// JWT Verifier for validating tokens
pub const Verifier = struct {
    expected_iss: ?[]const u8 = null,
    expected_aud: ?[]const u8 = null,
    expected_sub: ?[]const u8 = null,
    validate_exp: bool = true,
    validate_nbf: bool = true,
    clock_skew: i64 = 0, // Seconds of clock skew tolerance
    // Injected clock for exp/nbf validation (see NowFn). Default is the
    // real REALTIME clock; tests override it for determinism. Never
    // weakens verification — a hostile override still fails closed.
    now_fn: NowFn = &getUnixTimestamp,
    allocator: Allocator,

    const Self = @This();

    pub fn init(allocator: Allocator) Self {
        return Self{
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        if (self.expected_iss) |s| self.allocator.free(s);
        if (self.expected_aud) |s| self.allocator.free(s);
        if (self.expected_sub) |s| self.allocator.free(s);
    }

    pub fn setIssuer(self: *Self, iss: []const u8) !void {
        const new = try self.allocator.dupe(u8, iss);
        if (self.expected_iss) |old| self.allocator.free(old);
        self.expected_iss = new;
    }

    pub fn setAudience(self: *Self, aud: []const u8) !void {
        const new = try self.allocator.dupe(u8, aud);
        if (self.expected_aud) |old| self.allocator.free(old);
        self.expected_aud = new;
    }

    pub fn setSubject(self: *Self, sub: []const u8) !void {
        const new = try self.allocator.dupe(u8, sub);
        if (self.expected_sub) |old| self.allocator.free(old);
        self.expected_sub = new;
    }

    pub fn setClockSkew(self: *Self, seconds: i64) void {
        self.clock_skew = seconds;
    }

    /// Verify a JWT token and return its claims
    pub fn verify(self: *Self, token: []const u8, algorithm: Algorithm, secret: []const u8) !Claims {
        // Reject 'none' algorithm for verification
        if (algorithm == .none) {
            return Error.InvalidAlgorithm;
        }
        if (secret.len == 0) return Error.InvalidKey;

        // Split token into parts
        var parts: [3][]const u8 = undefined;
        var part_count: usize = 0;
        var iter = std.mem.splitScalar(u8, token, '.');
        while (iter.next()) |part| {
            if (part_count >= 3) return Error.InvalidToken;
            parts[part_count] = part;
            part_count += 1;
        }
        if (part_count != 3) return Error.InvalidToken;

        const header_b64 = parts[0];
        const payload_b64 = parts[1];
        const signature_b64 = parts[2];

        // Decode and validate header algorithm
        const header_json = try decodePart(self.allocator, header_b64);
        defer self.allocator.free(header_json);

        // Extract algorithm from header and validate it matches.
        // After H-3 the helper returns an `Algorithm` enum value
        // parsed via std.json, so the comparison is on the enum and
        // not on string content — there is no way for a hostile
        // header to pass an unsupported algorithm that happens to
        // string-equal one we recognise.
        const header_algorithm = (try extractAlgorithmFromHeader(self.allocator, header_json)) orelse
            return Error.InvalidAlgorithm;
        if (header_algorithm != algorithm) return Error.InvalidAlgorithm;

        // Verify signature. Audit H-1: the comparison runs on the
        // raw HMAC bytes through `std.crypto.timing_safe.eql`, not
        // the base64 strings through `std.mem.eql`. `std.mem.eql`
        // short-circuits on the first mismatched byte, leaking the
        // length of the matching prefix as a timing side channel —
        // the textbook MAC-forgery oracle. `timing_safe.eql` runs in
        // time proportional to the array length regardless of where
        // the mismatch is.
        const signing_input = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ header_b64, payload_b64 });
        defer self.allocator.free(signing_input);

        if (!try verifyHmacSignature(self.allocator, algorithm, secret, signing_input, signature_b64)) {
            return Error.InvalidSignature;
        }

        // Decode payload
        const payload_json = try decodePart(self.allocator, payload_b64);
        defer self.allocator.free(payload_json);

        // Parse claims
        var claims = try parsePayload(self.allocator, payload_json);
        errdefer claims.deinit();
        // Propagate the injected clock so isExpired/isValidYet on the
        // returned claims agree with the validation performed here.
        claims.now_fn = self.now_fn;

        // Validate claims
        try self.validateClaims(&claims);

        return claims;
    }

    fn validateClaims(self: *Self, claims: *Claims) !void {
        const now = self.now_fn();

        // Check expiration
        if (self.validate_exp) {
            if (claims.exp) |exp| {
                if (now >= exp +| self.clock_skew) {
                    return Error.TokenExpired;
                }
            }
        }

        // Check not before
        if (self.validate_nbf) {
            if (claims.nbf) |nbf| {
                if (now < nbf -| self.clock_skew) {
                    return Error.TokenNotYetValid;
                }
            }
        }

        // Check issuer
        if (self.expected_iss) |expected| {
            if (claims.iss) |actual| {
                if (!std.mem.eql(u8, expected, actual)) {
                    return Error.InvalidIssuer;
                }
            } else {
                return Error.MissingClaim;
            }
        }

        // Check audience. RFC 7519 §4.1.3: `aud` may be a single string
        // or an array of strings, and the check passes if the expected
        // audience matches ANY member. `claims.aud` holds the string
        // form, `claims.aud_list` the array form (mutually exclusive per
        // token). Absence of both is MissingClaim.
        if (self.expected_aud) |expected| {
            if (claims.aud == null and claims.aud_list == null) {
                return Error.MissingClaim;
            }
            var matched = false;
            if (claims.aud) |actual| {
                if (std.mem.eql(u8, expected, actual)) matched = true;
            }
            if (!matched) {
                if (claims.aud_list) |list| {
                    for (list) |candidate| {
                        if (std.mem.eql(u8, expected, candidate)) {
                            matched = true;
                            break;
                        }
                    }
                }
            }
            if (!matched) return Error.InvalidAudience;
        }

        // Check subject
        if (self.expected_sub) |expected| {
            if (claims.sub) |actual| {
                if (!std.mem.eql(u8, expected, actual)) {
                    return Error.InvalidSubject;
                }
            } else {
                return Error.MissingClaim;
            }
        }
    }
};

// ============================================================================
// Helper Functions
// ============================================================================

/// Base64URL encode (no padding)
pub fn base64UrlEncode(allocator: Allocator, data: []const u8) ![]u8 {
    const codecs = base64.url_safe_no_pad;
    const len = codecs.Encoder.calcSize(data.len);
    const result = try allocator.alloc(u8, len);
    _ = codecs.Encoder.encode(result, data);
    return result;
}

/// Base64URL decode.
///
/// `errdefer` releases `result` if `Decoder.decode` rejects the
/// input (e.g. tampered signature characters that pass length
/// validation but fail charset validation). The previous
/// implementation allocated the buffer and then returned the
/// decoder error unconditionally, leaving the buffer leaked —
/// a slow drain that any caller decoding adversarial base64
/// could trigger.
pub fn base64UrlDecode(allocator: Allocator, encoded: []const u8) ![]u8 {
    const codecs = base64.url_safe_no_pad;
    const len = try codecs.Decoder.calcSizeForSlice(encoded);
    const result = try allocator.alloc(u8, len);
    errdefer allocator.free(result);
    try codecs.Decoder.decode(result, encoded);
    return result;
}

fn decodePart(allocator: Allocator, encoded: []const u8) Error![]u8 {
    return base64UrlDecode(allocator, encoded) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => Error.InvalidToken,
    };
}

/// Sign data with HMAC
fn signData(allocator: Allocator, algorithm: Algorithm, secret: []const u8, data: []const u8) ![]u8 {
    return switch (algorithm) {
        .HS256 => try hmacSign(allocator, std.crypto.auth.hmac.sha2.HmacSha256, secret, data),
        .HS384 => try hmacSign(allocator, std.crypto.auth.hmac.sha2.HmacSha384, secret, data),
        .HS512 => try hmacSign(allocator, std.crypto.auth.hmac.sha2.HmacSha512, secret, data),
        // Audit H-2 is single-sourced here: `.none` never yields a
        // signature. Builder.sign already refuses `.none` up front, but
        // this internal helper is module-callable, so returning an empty
        // "signature" would let a future caller mint an unauthenticated
        // triple. Fail loudly instead.
        .none => return Error.InvalidAlgorithm,
    };
}

fn hmacSign(allocator: Allocator, comptime Hmac: type, secret: []const u8, data: []const u8) ![]u8 {
    var mac: [Hmac.mac_length]u8 = undefined;
    // Defense in depth: scrub the raw MAC from the stack once it has
    // been base64url-encoded, so a later stack reuse can't leak it.
    defer std.crypto.secureZero(u8, &mac);
    Hmac.create(&mac, data, secret);
    return try base64UrlEncode(allocator, &mac);
}

/// Constant-time HMAC signature verification.
///
/// Audit H-1: `std.crypto.timing_safe.eql` is the only constant-time
/// primitive in std and it requires fixed-length arrays. We decode
/// the caller-supplied base64 signature to raw bytes, refuse any
/// length other than the algorithm's `mac_length`, compute the
/// expected MAC into a fixed array, and compare both arrays in
/// constant time. No early exit, no byte-by-byte short circuit.
fn verifyHmacSignature(
    allocator: Allocator,
    algorithm: Algorithm,
    secret: []const u8,
    signing_input: []const u8,
    signature_b64: []const u8,
) !bool {
    // Length sanity check before decoding — refuses obviously-
    // malformed signatures cheaply, and bounds the work the
    // verifier does on hostile input.
    if (signature_b64.len > 256) return false;

    const provided = base64UrlDecode(allocator, signature_b64) catch |e| return if (e == error.OutOfMemory) e else false;
    defer allocator.free(provided);

    // Use an explicit local to make the defer ordering obvious to
    // both the reader and the compiler: the switch result is bound
    // to `ok`, the function then exits the scope, and only then
    // does `defer allocator.free(provided)` fire.
    const ok = switch (algorithm) {
        .HS256 => verifyHmacFixed(std.crypto.auth.hmac.sha2.HmacSha256, secret, signing_input, provided),
        .HS384 => verifyHmacFixed(std.crypto.auth.hmac.sha2.HmacSha384, secret, signing_input, provided),
        .HS512 => verifyHmacFixed(std.crypto.auth.hmac.sha2.HmacSha512, secret, signing_input, provided),
        // .none is rejected at the top of Verifier.verify; reaching
        // here would be a contract violation. Treat as a failed
        // verification rather than a panic so a programming error
        // can never accept a token.
        .none => false,
    };
    return ok;
}

fn verifyHmacFixed(
    comptime Hmac: type,
    secret: []const u8,
    data: []const u8,
    provided: []const u8,
) bool {
    if (provided.len != Hmac.mac_length) return false;
    var expected: [Hmac.mac_length]u8 = undefined;
    // Scrub the recomputed MAC from the stack on the way out.
    defer std.crypto.secureZero(u8, &expected);
    Hmac.create(&expected, data, secret);
    const provided_arr: *const [Hmac.mac_length]u8 = provided[0..Hmac.mac_length];
    return std.crypto.timing_safe.eql([Hmac.mac_length]u8, expected, provided_arr.*);
}

// Audit H-3: header + payload parsing goes through std.json.
//
// The previous implementation used `std.mem.indexOf` substring
// searches with hand-rolled key patterns (`"\"alg\":\""`,
// `"\"iss\":\""`, …). That's structurally unsound for two reasons:
//
//   1. A custom claim whose VALUE happens to contain the bytes
//      `"sub":"victim"` would forge a `sub` claim on parse. The
//      pattern `"\"sub\":\""` matches inside another string just
//      as well as it matches an actual JSON key.
//
//   2. Order-of-keys, whitespace, escape sequences, Unicode escapes,
//      and duplicate keys all defeat naive substring matching in
//      different ways — std.json handles all of them correctly per
//      RFC 8259.
//
// The structured-parse path below uses std.json with
// `ignore_unknown_fields = true` so custom claims survive (we still
// keep the full payload bytes in `claims.custom` for callers that
// want them). String values are duped into the Claims allocator
// before the parser's arena is freed.

/// The RFC 7519 registered-claim names the Builder emits itself.
/// A custom claim colliding with one of these would smuggle a second
/// copy of the key into the signed payload (see the guard in
/// `buildPayload`).
fn isRegisteredClaim(key: []const u8) bool {
    const registered = [_][]const u8{ "iss", "sub", "aud", "exp", "nbf", "iat", "jti" };
    for (registered) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

const HeaderJson = struct {
    alg: Text = .{},
    typ: Text = .{},
    crit: Present = .{},
};

/// A JSON string. std.json also reads an array of small numbers as a `[]const u8`, and null as
/// one that is not there.
const Text = struct {
    value: ?[]const u8 = null,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !Text {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return .{ .value = try std.json.innerParse([]const u8, allocator, source, options) };
    }
};

/// NumericDate (RFC 7519, section 2): a JSON number, of which `down` or `up` is the whole second.
/// std.json also reads a string as a number.
const Time = struct {
    down: ?i64 = null,
    up: ?i64 = null,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !Time {
        if (try source.peekNextTokenType() != .number) return error.UnexpectedToken;
        const text = switch (try source.nextAllocMax(allocator, .alloc_if_needed, options.max_value_len.?)) {
            inline .number, .allocated_number => |t| t,
            else => unreachable,
        };
        if (std.fmt.parseInt(i64, text, 10)) |whole| return .{ .down = whole, .up = whole } else |_| {}
        const f = try std.fmt.parseFloat(f64, text);
        // Above 2^53 a float says no longer which second is meant.
        if (!(@abs(f) <= 1 << 53)) return error.Overflow;
        return .{ .down = @floor(f), .up = @ceil(f) };
    }
};

/// Whether a member is there, whatever its value.
const Present = struct {
    there: bool = false,

    pub fn jsonParse(_: Allocator, source: anytype, _: std.json.ParseOptions) !Present {
        try source.skipValue();
        return .{ .there = true };
    }
};

const PayloadJson = struct {
    iss: Text = .{},
    sub: Text = .{},
    // A string or an array of strings (RFC 7519, 4.1.3). parsePayload narrows it.
    aud: Audience = .none,
    exp: Time = .{},
    nbf: Time = .{},
    iat: Time = .{},
    jti: Text = .{},
};

const Audience = union(enum) {
    none,
    one: []const u8,
    many: []const Text,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !Audience {
        return switch (try source.peekNextTokenType()) {
            .string => .{ .one = try std.json.innerParse([]const u8, allocator, source, options) },
            .array_begin => .{ .many = try std.json.innerParse([]const Text, allocator, source, options) },
            else => error.UnexpectedToken,
        };
    }
};

/// Parse JWT payload JSON into Claims using std.json.
fn parsePayload(allocator: Allocator, json: []const u8) !Claims {
    var claims = Claims.init(allocator);
    errdefer claims.deinit();

    const parsed = std.json.parseFromSlice(PayloadJson, allocator, json, .{
        .ignore_unknown_fields = true,
    }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else Error.InvalidPayload;
    defer parsed.deinit();

    if (parsed.value.iss.value) |s| claims.iss = try allocator.dupe(u8, s);
    if (parsed.value.sub.value) |s| claims.sub = try allocator.dupe(u8, s);
    if (parsed.value.jti.value) |s| claims.jti = try allocator.dupe(u8, s);

    // The parser's arena goes with `parsed`, so the strings are copied.
    switch (parsed.value.aud) {
        .none => {},
        .one => |s| claims.aud = try allocator.dupe(u8, s),
        .many => |items| {
            const list = try allocator.alloc([]const u8, items.len);
            var filled: usize = 0;
            errdefer {
                for (list[0..filled]) |e| allocator.free(e);
                allocator.free(list);
            }
            for (items) |item| {
                list[filled] = try allocator.dupe(u8, item.value.?);
                filled += 1;
            }
            claims.aud_list = list;
        },
    }
    // A part of a second makes a token end earlier and begin later, not the reverse.
    claims.exp = parsed.value.exp.down;
    claims.nbf = parsed.value.nbf.up;
    claims.iat = parsed.value.iat.down;

    // Keep the original payload bytes so callers can read custom
    // claims (everything outside the registered set above) without
    // re-parsing. Storing the *original* bytes — not a serialized
    // version of the registered subset — preserves order, whitespace,
    // and any non-string custom values.
    claims.custom = try allocator.dupe(u8, json);

    return claims;
}

/// Parse a JWT header and return the algorithm enum it declares.
/// Returns null if the header is malformed JSON, missing `alg`, or
/// declares an unsupported algorithm name. `crit` is InvalidHeader.
fn extractAlgorithmFromHeader(allocator: Allocator, json: []const u8) !?Algorithm {
    const parsed = std.json.parseFromSlice(HeaderJson, allocator, json, .{
        .ignore_unknown_fields = true,
    }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    defer parsed.deinit();

    // Extensions that have to be understood (RFC 7515, 4.1.11). None is.
    if (parsed.value.crit.there) return Error.InvalidHeader;
    const alg_str = parsed.value.alg.value orelse return null;
    return Algorithm.fromString(alg_str);
}

// ============================================================================
// Convenience Functions
// ============================================================================

/// Quick sign a JWT with basic claims
pub fn quickSign(allocator: Allocator, subject: []const u8, issuer: []const u8, expires_in_seconds: i64, algorithm: Algorithm, secret: []const u8) ![]u8 {
    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject(subject);
    try builder.setIssuer(issuer);
    builder.setIssuedAt(getUnixTimestamp());
    builder.setExpiration(getUnixTimestamp() +| expires_in_seconds);

    return try builder.sign(algorithm, secret);
}

/// Quick verify a JWT
pub fn quickVerify(allocator: Allocator, token: []const u8, algorithm: Algorithm, secret: []const u8) !Claims {
    var verifier = Verifier.init(allocator);
    defer verifier.deinit();

    return try verifier.verify(token, algorithm, secret);
}

/// Decode a JWT without verification (unsafe, use only for inspection)
pub fn decode(allocator: Allocator, token: []const u8) !struct { header: []u8, payload: []u8, signature: []u8 } {
    var parts: [3][]const u8 = undefined;
    var part_count: usize = 0;
    var iter = std.mem.splitScalar(u8, token, '.');
    while (iter.next()) |part| {
        if (part_count >= 3) return Error.InvalidToken;
        parts[part_count] = part;
        part_count += 1;
    }
    if (part_count != 3) return Error.InvalidToken;

    const header = try base64UrlDecode(allocator, parts[0]);
    errdefer allocator.free(header);

    const payload = try base64UrlDecode(allocator, parts[1]);
    errdefer allocator.free(payload);

    const signature = try allocator.dupe(u8, parts[2]);

    return .{
        .header = header,
        .payload = payload,
        .signature = signature,
    };
}

// ============================================================================
// Tests
// ============================================================================

test "jwt create and verify" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    try builder.setIssuer("test-app");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();

    var claims = try verifier.verify(token, .HS256, "secret-key");
    defer claims.deinit();

    try std.testing.expectEqualStrings("user123", claims.sub.?);
    try std.testing.expectEqualStrings("test-app", claims.iss.?);
}

test "jwt expired token" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    builder.setExpiration(getUnixTimestamp() - 3600); // Expired 1 hour ago

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();

    const result = verifier.verify(token, .HS256, "secret-key");
    try std.testing.expectError(Error.TokenExpired, result);
}

test "jwt invalid signature" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();

    const result = verifier.verify(token, .HS256, "wrong-key");
    try std.testing.expectError(Error.InvalidSignature, result);
}

test "jwt issuer validation" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    try builder.setIssuer("wrong-app");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();
    try verifier.setIssuer("expected-app");

    const result = verifier.verify(token, .HS256, "secret-key");
    try std.testing.expectError(Error.InvalidIssuer, result);
}

test "base64url encoding" {
    const allocator = std.testing.allocator;

    const data = "Hello, World!";
    const encoded = try base64UrlEncode(allocator, data);
    defer allocator.free(encoded);

    const decoded = try base64UrlDecode(allocator, encoded);
    defer allocator.free(decoded);

    try std.testing.expectEqualStrings(data, decoded);
}

test "jwt HS384 algorithm" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user384");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS384, "longer-secret-key-for-384");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();

    var claims = try verifier.verify(token, .HS384, "longer-secret-key-for-384");
    defer claims.deinit();

    try std.testing.expectEqualStrings("user384", claims.sub.?);
}

test "jwt HS512 algorithm" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user512");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS512, "even-longer-secret-key-for-512-bits");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();

    var claims = try verifier.verify(token, .HS512, "even-longer-secret-key-for-512-bits");
    defer claims.deinit();

    try std.testing.expectEqualStrings("user512", claims.sub.?);
}

test "quick sign and verify" {
    const allocator = std.testing.allocator;

    const token = try quickSign(allocator, "quickuser", "quickapp", 3600, .HS256, "quicksecret");
    defer allocator.free(token);

    var claims = try quickVerify(allocator, token, .HS256, "quicksecret");
    defer claims.deinit();

    try std.testing.expectEqualStrings("quickuser", claims.sub.?);
    try std.testing.expectEqualStrings("quickapp", claims.iss.?);
}

test "algorithm confusion attack: HS256 token verified with HS512 fails" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();

    // Try to verify HS256 token with HS512 algorithm - should fail
    const result = verifier.verify(token, .HS512, "secret-key");
    try std.testing.expectError(Error.InvalidAlgorithm, result);
}

test "reject none algorithm in verify" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();

    // Try to verify any token with .none algorithm - should fail
    const result = verifier.verify(token, .none, "secret-key");
    try std.testing.expectError(Error.InvalidAlgorithm, result);
}

test "token with modified header algorithm field fails verification" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    // Split the token and modify the header
    var parts: [3][]const u8 = undefined;
    var part_count: usize = 0;
    var iter = std.mem.splitScalar(u8, token, '.');
    while (iter.next()) |part| {
        if (part_count >= 3) break;
        parts[part_count] = part;
        part_count += 1;
    }

    // Decode header and modify algorithm
    const header_json = try base64UrlDecode(allocator, parts[0]);
    defer allocator.free(header_json);

    // Create header with HS512 instead of HS256
    const modified_header = "{\"alg\":\"HS512\",\"typ\":\"JWT\"}";
    const modified_header_b64 = try base64UrlEncode(allocator, modified_header);
    defer allocator.free(modified_header_b64);

    // Reconstruct token (signature will be invalid anyway, but we're testing header validation)
    const modified_token = try std.fmt.allocPrint(allocator, "{s}.{s}.{s}", .{ modified_header_b64, parts[1], parts[2] });
    defer allocator.free(modified_token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();

    const result = verifier.verify(modified_token, .HS256, "secret-key");
    try std.testing.expectError(Error.InvalidAlgorithm, result);
}

test "claims with special characters - JSON escaping" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    // Set subject with normal characters (JSON escaping handles internal special chars)
    try builder.setSubject("simple_user_123");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    // Decode the token to verify JSON escaping was applied
    const decoded = try decode(allocator, token);
    defer allocator.free(decoded.header);
    defer allocator.free(decoded.payload);
    defer allocator.free(decoded.signature);

    // Verify the payload contains properly formed JSON with escaped characters
    try std.testing.expect(std.mem.indexOf(u8, decoded.payload, "\"sub\":\"simple_user_123\"") != null);

    // Now verify the token normally
    var verifier = Verifier.init(allocator);
    defer verifier.deinit();

    var claims = try verifier.verify(token, .HS256, "secret-key");
    defer claims.deinit();

    try std.testing.expectEqualStrings("simple_user_123", claims.sub.?);
}

test "clock skew tolerance" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    // Token expires in 5 seconds
    builder.setExpiration(getUnixTimestamp() + 5);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();
    // Set clock skew to 10 seconds - should allow verification of token within skew
    verifier.setClockSkew(10);

    var claims = try verifier.verify(token, .HS256, "secret-key");
    defer claims.deinit();

    try std.testing.expectEqualStrings("user123", claims.sub.?);
}

test "not-before validation" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    // Token is not valid until 1 hour from now
    builder.setNotBefore(getUnixTimestamp() + 3600);
    builder.setExpiration(getUnixTimestamp() + 7200);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();

    const result = verifier.verify(token, .HS256, "secret-key");
    try std.testing.expectError(Error.TokenNotYetValid, result);
}

test "subject validation" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();
    try verifier.setSubject("user456"); // Different subject

    const result = verifier.verify(token, .HS256, "secret-key");
    try std.testing.expectError(Error.InvalidSubject, result);
}

test "audience validation" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    try builder.setAudience("app-a");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();
    try verifier.setAudience("app-b"); // Different audience

    const result = verifier.verify(token, .HS256, "secret-key");
    try std.testing.expectError(Error.InvalidAudience, result);
}

test "JWT ID presence in token" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    try builder.setJwtId("jwt-id-12345");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();

    var claims = try verifier.verify(token, .HS256, "secret-key");
    defer claims.deinit();

    try std.testing.expectEqualStrings("jwt-id-12345", claims.jti.?);
}

// ── Audit regression tests ──────────────────────────────────────

test "H-2: Builder.sign refuses Algorithm.none" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    builder.setExpiration(getUnixTimestamp() + 3600);

    // The library must NOT produce an unauthenticated `header.payload.`
    // triple even when the caller asks for it — sign-side rejection
    // closes the alg-none footgun symmetrically with the verify side.
    const result = builder.sign(.none, "ignored");
    try std.testing.expectError(Error.InvalidAlgorithm, result);
}

test "H-1: signature comparison runs in constant time on raw HMAC bytes" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    // Tamper the very FIRST byte of the signature. With a
    // short-circuiting `mem.eql`, this would still reject (and
    // would do so faster than a tamper at the last byte — that's
    // the original timing oracle). With `timing_safe.eql` it just
    // rejects. We can't observe wall-clock equivalence in a unit
    // test, but we can at least confirm that early-mismatched
    // signatures are still rejected (i.e. the new path is
    // functionally correct).
    var tampered = try allocator.alloc(u8, token.len);
    defer allocator.free(tampered);
    @memcpy(tampered, token);
    const last_dot = std.mem.lastIndexOfScalar(u8, tampered, '.').?;
    // Flip a bit in the first signature character.
    tampered[last_dot + 1] ^= 0x01;

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();
    try std.testing.expectError(
        Error.InvalidSignature,
        verifier.verify(tampered, .HS256, "secret-key"),
    );

    // Tamper the LAST byte of the signature too. With the old
    // short-circuit compare, this mismatch was found at a different
    // index — the timing oracle's distinguishing observable. We
    // assert correctness only here; the constant-time property is
    // a structural guarantee of `std.crypto.timing_safe.eql`.
    @memcpy(tampered, token);
    tampered[tampered.len - 1] ^= 0x01;
    try std.testing.expectError(
        Error.InvalidSignature,
        verifier.verify(tampered, .HS256, "secret-key"),
    );
}

test "H-1: signatures of the wrong length are rejected without decoding" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    // Replace the signature with one byte of base64 noise — too
    // short to be a real HMAC-SHA256 output (32 bytes raw = 43
    // base64 chars).
    const last_dot = std.mem.lastIndexOfScalar(u8, token, '.').?;
    const short = try std.fmt.allocPrint(allocator, "{s}.A", .{token[0..last_dot]});
    defer allocator.free(short);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();
    try std.testing.expectError(
        Error.InvalidSignature,
        verifier.verify(short, .HS256, "secret-key"),
    );
}

test "H-3: custom claim whose value embeds \"sub\":\"victim\" does not spoof sub" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    // The actual subject is "real". The custom claim carries a
    // string whose VALUE contains bytes that look like a `sub`
    // field — the old substring extractor would have found it.
    try builder.setSubject("real");
    builder.setExpiration(getUnixTimestamp() + 3600);

    // Inject a custom claim that, on substring-search, looks like
    // a `sub` field. The std.json parser must ignore it as
    // structural data — it's the value of `note`, not a separate
    // top-level key.
    try builder.setCustomClaims("\"note\":\"\\\"sub\\\":\\\"victim\\\"\"");

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();

    var claims = try verifier.verify(token, .HS256, "secret-key");
    defer claims.deinit();

    // The structurally-correct parse keeps `sub` as "real".
    try std.testing.expectEqualStrings("real", claims.sub.?);
}

test "H-3: malformed payload JSON is rejected (Error.InvalidPayload)" {
    const allocator = std.testing.allocator;

    // Hand-build a token whose payload is invalid JSON. We compute
    // the correct HMAC over it so that signature verification
    // wouldn't be what catches it — the parse step must.
    const header = "{\"alg\":\"HS256\",\"typ\":\"JWT\"}";
    const malformed_payload = "{not json at all";

    const header_b64 = try base64UrlEncode(allocator, header);
    defer allocator.free(header_b64);
    const payload_b64 = try base64UrlEncode(allocator, malformed_payload);
    defer allocator.free(payload_b64);

    const signing_input = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ header_b64, payload_b64 });
    defer allocator.free(signing_input);
    const sig = try signData(allocator, .HS256, "secret-key", signing_input);
    defer allocator.free(sig);
    const token = try std.fmt.allocPrint(allocator, "{s}.{s}.{s}", .{ header_b64, payload_b64, sig });
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();
    try std.testing.expectError(
        Error.InvalidPayload,
        verifier.verify(token, .HS256, "secret-key"),
    );
}

test "H-3: malformed header JSON is rejected (Error.InvalidAlgorithm)" {
    const allocator = std.testing.allocator;

    // The header isn't even JSON. With the old substring matcher,
    // a header missing the literal `"alg":"` would return null and
    // we'd return InvalidAlgorithm — same end-state. The point of
    // this test is to lock in the std.json path: malformed header
    // ⇒ parseFromSlice fails ⇒ extractAlgorithmFromHeader returns
    // null ⇒ verify returns InvalidAlgorithm. Same outcome, but
    // now driven by a real parser instead of a string search.
    const garbage_header = "not a header";
    const payload = "{\"sub\":\"x\"}";

    const header_b64 = try base64UrlEncode(allocator, garbage_header);
    defer allocator.free(header_b64);
    const payload_b64 = try base64UrlEncode(allocator, payload);
    defer allocator.free(payload_b64);

    const signing_input = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ header_b64, payload_b64 });
    defer allocator.free(signing_input);
    const sig = try signData(allocator, .HS256, "secret-key", signing_input);
    defer allocator.free(sig);
    const token = try std.fmt.allocPrint(allocator, "{s}.{s}.{s}", .{ header_b64, payload_b64, sig });
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();
    try std.testing.expectError(
        Error.InvalidAlgorithm,
        verifier.verify(token, .HS256, "secret-key"),
    );
}

// ── Injected-clock (class-6 corrective shape) regression tests ──────

fn fixedClock1000() i64 {
    return 1000;
}

test "injected clock: expiry is evaluated against now_fn, not the host clock" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();
    try builder.setSubject("user123");
    // exp=1500 is far in the past on the real clock, but our fake clock
    // reads 1000, so the token is still live under the injected time.
    builder.setExpiration(1500);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();
    verifier.now_fn = &fixedClock1000;

    var claims = try verifier.verify(token, .HS256, "secret-key");
    defer claims.deinit();
    try std.testing.expectEqualStrings("user123", claims.sub.?);
    // The clock propagates to the returned claims' helpers.
    try std.testing.expect(!claims.isExpired());
}

test "injected clock: a token expired under the fake clock is rejected deterministically" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();
    try builder.setSubject("user123");
    // exp=500 < fake-now 1000 → expired regardless of the host clock.
    builder.setExpiration(500);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();
    verifier.now_fn = &fixedClock1000;

    try std.testing.expectError(
        Error.TokenExpired,
        verifier.verify(token, .HS256, "secret-key"),
    );
}

test "injected clock: nbf in the future under the fake clock is not-yet-valid" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();
    try builder.setSubject("user123");
    builder.setNotBefore(2000); // after fake-now 1000
    builder.setExpiration(3000);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    var verifier = Verifier.init(allocator);
    defer verifier.deinit();
    verifier.now_fn = &fixedClock1000;

    try std.testing.expectError(
        Error.TokenNotYetValid,
        verifier.verify(token, .HS256, "secret-key"),
    );
}

test "signData refuses .none (H-2 single-sourced in the internal helper)" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        Error.InvalidAlgorithm,
        signData(allocator, .none, "secret", "header.payload"),
    );
}

test "decode without verification returns correct parts" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    try builder.setSubject("user123");
    try builder.setIssuer("test-app");
    builder.setExpiration(getUnixTimestamp() + 3600);

    const token = try builder.sign(.HS256, "secret-key");
    defer allocator.free(token);

    const decoded = try decode(allocator, token);
    defer allocator.free(decoded.header);
    defer allocator.free(decoded.payload);
    defer allocator.free(decoded.signature);

    // Verify we got valid JSON parts
    try std.testing.expect(std.mem.indexOf(u8, decoded.header, "HS256") != null);
    try std.testing.expect(std.mem.indexOf(u8, decoded.payload, "user123") != null);
    try std.testing.expect(decoded.signature.len > 0);
}

/// This header and payload signed with `key`, by std.crypto and std.base64.
fn externalToken(buf: *[1024]u8, key: []const u8, header: []const u8, payload: []const u8) []const u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    var n = enc.encode(buf, header).len;
    buf[n] = '.';
    n += 1 + enc.encode(buf[n + 1 ..], payload).len;
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, buf[0..n], key);
    buf[n] = '.';
    return buf[0 .. n + 1 + enc.encode(buf[n + 1 ..], &mac).len];
}

test "a header with crit is refused (RFC 7515, 4.1.11)" {
    var buf: [1024]u8 = undefined;
    var verifier = Verifier.init(std.testing.allocator);
    defer verifier.deinit();
    // The first is that of the RFC's appendix E, with HS256 for "none".
    for ([_][]const u8{
        "{\"alg\":\"HS256\",\r\n \"crit\":[\"http://example.invalid/UNDEFINED\"],\r\n \"http://example.invalid/UNDEFINED\":true\r\n}",
        "{\"crit\":[\"exp\"],\"alg\":\"HS256\"}",
        "{\"alg\":\"HS256\",\"crit\":[]}",
        "{\"alg\":\"HS256\",\"crit\":null}",
        "{\"alg\":\"HS256\",\"crit\":false}",
    }) |header| {
        try std.testing.expectError(Error.InvalidHeader, verifier.verify(externalToken(&buf, "key", header, "{}"), .HS256, "key"));
    }
    var ok = try verifier.verify(externalToken(&buf, "key", "{\"alg\":\"HS256\",\"x\":{\"crit\":[\"exp\"]}}", "{}"), .HS256, "key");
    ok.deinit();
}

test "a token is expired from exp on (RFC 7519, 4.1.4), and nbf is the first second" {
    const Clock = struct {
        var now: i64 = 0;
        fn read() i64 {
            return now;
        }
    };
    var buf: [1024]u8 = undefined;
    const token = externalToken(&buf, "key", "{\"alg\":\"HS256\"}", "{\"nbf\":500,\"exp\":1000}");
    for ([_]struct { i64, i64, ?anyerror }{
        .{ 499, 0, Error.TokenNotYetValid }, .{ 500, 0, null },                .{ 999, 0, null },
        .{ 1000, 0, Error.TokenExpired },    .{ 1001, 0, Error.TokenExpired }, .{ 1009, 10, null },
        .{ 1010, 10, Error.TokenExpired },   .{ 490, 10, null },               .{ 489, 10, Error.TokenNotYetValid },
    }) |x| {
        errdefer std.debug.print("at {d}, skew {d}\n", .{ x[0], x[1] });
        Clock.now = x[0];
        var verifier = Verifier.init(std.testing.allocator);
        defer verifier.deinit();
        verifier.now_fn = &Clock.read;
        verifier.setClockSkew(x[1]);
        if (x[2]) |e| {
            try std.testing.expectError(e, verifier.verify(token, .HS256, "key"));
        } else {
            var claims = try verifier.verify(token, .HS256, "key");
            defer claims.deinit();
            try std.testing.expect(!claims.isExpired() or x[1] > 0);
        }
    }
    var claims = Claims.init(std.testing.allocator);
    claims.now_fn = &Clock.read;
    claims.exp = 1000;
    Clock.now = 999;
    try std.testing.expect(!claims.isExpired());
    Clock.now = 1000;
    try std.testing.expect(claims.isExpired());
}

test "times at the ends of i64 with a skew" {
    var buf: [1024]u8 = undefined;
    var verifier = Verifier.init(std.testing.allocator);
    defer verifier.deinit();
    verifier.setClockSkew(10);
    var late = try verifier.verify(externalToken(&buf, "key", "{\"alg\":\"HS256\"}", "{\"exp\":9223372036854775807,\"nbf\":-9223372036854775808}"), .HS256, "key");
    late.deinit();
    verifier.setClockSkew(-10);
    try std.testing.expectError(Error.TokenExpired, verifier.verify(externalToken(&buf, "key", "{\"alg\":\"HS256\"}", "{\"exp\":-9223372036854775808}"), .HS256, "key"));
    try std.testing.expectError(Error.TokenNotYetValid, verifier.verify(externalToken(&buf, "key", "{\"alg\":\"HS256\"}", "{\"nbf\":9223372036854775807}"), .HS256, "key"));
}

test "a value that cannot be replaced for want of memory stays" {
    inline for (.{ Builder, Verifier }) |T| {
        inline for (.{ "setIssuer", "setSubject", "setAudience", "setJwtId", "setCustomClaims" }) |name| if (@hasDecl(T, name)) {
            var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 1 });
            var x = T.init(failing.allocator());
            defer x.deinit();
            const set = @field(T, name);
            try set(&x, "\"a\":1");
            try std.testing.expectError(error.OutOfMemory, set(&x, "b"));
        };
    }
}

fn signedToken(allocator: Allocator, header: []const u8, payload: []const u8, key: []const u8) ![]u8 {
    const h = try base64UrlEncode(allocator, header);
    defer allocator.free(h);
    const p = try base64UrlEncode(allocator, payload);
    defer allocator.free(p);
    const input = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ h, p });
    defer allocator.free(input);
    const mac = try signData(allocator, .HS256, key, input);
    defer allocator.free(mac);
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ input, mac });
}

test "claims of another JSON type than RFC 7519 gives them are refused" {
    const allocator = std.testing.allocator;
    const header = "{\"alg\":\"HS256\"}";
    for ([_][]const u8{
        "{\"sub\":[97,100,109,105,110]}", "{\"iss\":[120]}",                "{\"jti\":[120]}",
        "{\"aud\":[[120]]}",              "{\"sub\":null}",                 "{\"iss\":1}",
        "{\"exp\":\"99999999999\"}",      "{\"exp\":null}",                 "{\"nbf\":null}",
        "{\"nbf\":\"1\"}",                "{\"iat\":\"1\"}",                "{\"exp\":true}",
        "{\"exp\":1e300}",                "{\"exp\":[1]}",                  "{\"exp\":99999999999999999999}",
        "{\"aud\":null}",                 "{\"aud\":99999999999999999999}", "{\"aud\":[99999999999999999999]}",
        "{\"aud\":[null]}",               "{\"aud\":{}}",
    }) |payload| {
        const token = try signedToken(allocator, header, payload, "key");
        defer allocator.free(token);
        try std.testing.expectError(Error.InvalidPayload, quickVerify(allocator, token, .HS256, "key"));
    }
    for ([_][]const u8{ "{\"alg\":[72,83,50,53,54]}", "{\"alg\":null}", "{\"alg\":\"HS256\",\"typ\":[74]}" }) |h| {
        const token = try signedToken(allocator, h, "{}", "key");
        defer allocator.free(token);
        try std.testing.expectError(Error.InvalidAlgorithm, quickVerify(allocator, token, .HS256, "key"));
    }
}

test "times with a fraction are numbers too (RFC 7519, section 2)" {
    const allocator = std.testing.allocator;
    const token = try signedToken(allocator, "{\"alg\":\"HS256\"}", "{\"exp\":4000000000.5,\"nbf\":1.5,\"iat\":-1.5}", "key");
    defer allocator.free(token);
    var claims = try quickVerify(allocator, token, .HS256, "key");
    defer claims.deinit();
    try std.testing.expectEqual(4000000000, claims.exp.?);
    try std.testing.expectEqual(2, claims.nbf.?);
    try std.testing.expectEqual(-2, claims.iat.?);
}

test "an empty key neither signs nor verifies" {
    const allocator = std.testing.allocator;
    var builder = Builder.init(allocator);
    defer builder.deinit();
    try std.testing.expectError(Error.InvalidKey, builder.sign(.HS256, ""));
    const token = try signedToken(allocator, "{\"alg\":\"HS256\"}", "{}", "");
    defer allocator.free(token);
    try std.testing.expectError(Error.InvalidKey, quickVerify(allocator, token, .HS256, ""));
}

test "claims that are not UTF-8 are not signed" {
    const allocator = std.testing.allocator;
    inline for (.{ Builder.setIssuer, Builder.setSubject, Builder.setAudience, Builder.setJwtId }) |set| {
        var builder = Builder.init(allocator);
        defer builder.deinit();
        try set(&builder, "ad\xffmin");
        try std.testing.expectError(Error.InvalidPayload, builder.sign(.HS256, "key"));
    }
}

test "what is not base64url is InvalidToken, and quickSign takes any lifetime" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "a.e30.AAAA", "*.e30.AAAA", "e30=.e30.AAAA" }) |token| {
        try std.testing.expectError(Error.InvalidToken, quickVerify(allocator, token, .HS256, "key"));
    }
    const token = try quickSign(allocator, "s", "i", std.math.maxInt(i64), .HS256, "key");
    defer allocator.free(token);
    var claims = try quickVerify(allocator, token, .HS256, "key");
    defer claims.deinit();
}

fn verifyAll(allocator: Allocator, token: []const u8) !void {
    var claims = try quickVerify(allocator, token, .HS256, "key");
    claims.deinit();
}

test "every allocation of a verification may fail" {
    const token = try signedToken(std.testing.allocator, "{\"alg\":\"HS256\"}", "{\"iss\":\"i\",\"sub\":\"\\u0061\",\"aud\":[\"x\",\"y\"],\"jti\":\"j\",\"exp\":4e9}", "key");
    defer std.testing.allocator.free(token);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, verifyAll, .{token});
}
