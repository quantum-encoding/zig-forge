//! The client data (WebAuthn Level 3 section 5.8.1) and the steps that registration and login
//! share: type, challenge, origin, crossOrigin and topOrigin.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Error = error{
    OutOfMemory,
    /// Not the JSON object it should be.
    BadClientData,
    WrongType,
    ChallengeMismatch,
    OriginMismatch,
    /// Made in a frame of another site, which the caller does not expect.
    CrossOrigin,
};

pub const Ceremony = enum { create, get };

pub const Expected = struct {
    /// What this library's caller sent, remembered for this one user's session, and forgets
    /// after one use. The library compares; it cannot know whether a challenge was used before.
    challenge: []const u8,
    /// Serialized origins such as "https://example.org", compared exactly.
    origins: []const []const u8,
    /// Whether the page may have been in a frame of another site.
    cross_origin: bool = false,
    /// Then, the pages that may have framed it.
    top_origins: []const []const u8 = &.{},
};

/// The shortest challenge worth sending (section 13.4.3).
pub const min_challenge = 16;
pub const max_size = 64 * 1024;

const Fields = struct {
    type: []const u8,
    challenge: []const u8,
    origin: []const u8,
    crossOrigin: ?bool = null,
    topOrigin: ?[]const u8 = null,
};

/// Returns the hash that signatures cover. `gpa` holds the parsed JSON during the call.
pub fn verify(gpa: std.mem.Allocator, json: []const u8, ceremony: Ceremony, expected: Expected) Error![32]u8 {
    if (json.len > max_size) return error.BadClientData;
    // "UTF-8 decode" strips a byte order mark.
    const text = if (std.mem.startsWith(u8, json, "\xef\xbb\xbf")) json[3..] else json;
    const parsed = std.json.parseFromSlice(Fields, gpa, text, .{ .ignore_unknown_fields = true }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadClientData,
    };
    defer parsed.deinit();
    const c = parsed.value;
    if (!std.mem.eql(u8, c.type, switch (ceremony) {
        .create => "webauthn.create",
        .get => "webauthn.get",
    })) return error.WrongType;
    if (!sameChallenge(c.challenge, expected.challenge)) return error.ChallengeMismatch;
    if (!contains(expected.origins, c.origin)) return error.OriginMismatch;
    if (c.crossOrigin orelse false and !expected.cross_origin) return error.CrossOrigin;
    if (c.topOrigin) |top| if (!expected.cross_origin or !contains(expected.top_origins, top)) return error.CrossOrigin;
    var hash: [32]u8 = undefined;
    Sha256.hash(json, &hash, .{});
    return hash;
}

/// Whether `got` is the base64url encoding of `sent`. Takes no longer for a better guess.
fn sameChallenge(got: []const u8, sent: []const u8) bool {
    if (sent.len < min_challenge) return false;
    const encoder = std.base64.url_safe_no_pad.Encoder;
    var h: Sha256 = .init(.{});
    var rest = sent;
    while (rest.len > 0) {
        // Whole groups of three, so that the pieces join up.
        const n = @min(rest.len, 48);
        var piece: [64]u8 = undefined;
        h.update(encoder.encode(&piece, rest[0..n]));
        rest = rest[n..];
    }
    return std.crypto.timing_safe.eql([32]u8, h.finalResult(), digest(got));
}

/// For values an attacker might find byte by byte from how long a comparison takes.
pub fn equalSecret(a: []const u8, b: []const u8) bool {
    return std.crypto.timing_safe.eql([32]u8, digest(a), digest(b));
}

fn digest(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(bytes, &out, .{});
    return out;
}

fn contains(list: []const []const u8, value: []const u8) bool {
    for (list) |v| if (std.mem.eql(u8, v, value)) return true;
    return false;
}
