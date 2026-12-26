//! Tests against the module as a consumer sees it. The vectors in testdata/ are extracted from
//! the specifications by tools/extract_vectors.py.

const std = @import("std");
const pk = @import("zig_passkey");
const cbor = pk.cbor;
const cose = pk.cose;
const t = std.testing;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;

test {
    _ = @import("ctap_tests.zig");
}

const appendix_a = @embedFile("rfc8949-appendix-a.txt");
const appendix_f = @embedFile("rfc8949-appendix-f.txt");
const section_16 = @embedFile("webauthn-level3-section-16.txt");

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

test "RFC 8949 appendix A: values, diagnostic notation, deterministic form" {
    var lines = std.mem.tokenizeScalar(u8, appendix_a, '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        errdefer std.debug.print("in {s}\n", .{line});
        var cols = std.mem.splitScalar(u8, line, '\t');
        var buf: [64]u8 = undefined;
        const bytes = try std.fmt.hexToBytes(&buf, cols.next().?);
        const deterministic = std.mem.eql(u8, cols.next().?, "deterministic");
        const item = try cbor.parse(bytes, .{});
        var text: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&text);
        try pk.diagnostic.write(&w, item);
        try t.expectEqualStrings(cols.next().?, w.buffered());
        const strict = cbor.parse(bytes, .{ .deterministic = true });
        if (!deterministic) {
            try t.expectError(error.NotDeterministic, strict);
            continue;
        }
        _ = try strict;
        // Writing the value again gives the same bytes.
        var again: [64]u8 = undefined;
        var e: cbor.Encoder = .init(&again);
        try rewrite(&e, item);
        try t.expectEqualSlices(u8, bytes, try e.finish());
    }
    try t.expectEqual(81, n);
}

fn rewrite(e: *cbor.Encoder, item: cbor.Item) !void {
    switch (item.kind()) {
        .unsigned => try e.unsigned(item.unsigned().?),
        .negative => if (item.integer()) |v| try e.integer(v) else try e.raw(item.raw),
        .bytes => try e.bytes(item.bytes().?),
        .text => try e.text(item.text().?),
        .array => {
            var a = item.array().?;
            try e.array(a.count());
            while (a.next()) |v| try rewrite(e, v);
        },
        .map => {
            var m = item.map().?;
            try e.map(m.count());
            while (m.next()) |p| {
                try rewrite(e, p.key);
                try rewrite(e, p.value);
            }
        },
        .tag => {
            try e.tag(item.tag().?.number);
            try rewrite(e, item.tag().?.content);
        },
        .simple => if (item.boolean()) |b| try e.boolean(b) else if (item.isNull()) try e.nil() else try e.raw(item.raw),
        .float => try e.float(item.float().?),
    }
}

test "RFC 8949 appendix F.1: items that are not well-formed" {
    var lines = std.mem.tokenizeScalar(u8, appendix_f, '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        errdefer std.debug.print("in {s}\n", .{line});
        var buf: [64]u8 = undefined;
        const bytes = try std.fmt.hexToBytes(&buf, line);
        if (cbor.parse(bytes, .{})) |_| return error.TestUnexpectedResult else |e| switch (e) {
            error.Truncated, error.Malformed, error.TrailingData => {},
            // These two also have a key twice, which is found first.
            error.DuplicateKey => if (!std.mem.eql(u8, line, "bf01020102")) try t.expectEqualStrings("bf000000ff", line),
            else => return e,
        }
    }
    try t.expectEqual(94, n);
}

fn expectCbor(expected: cbor.Error, comptime text: []const u8, options: cbor.Options) !void {
    try t.expectError(expected, cbor.parse(&hex(text), options));
}

test "repeated keys, however they are written" {
    try expectCbor(error.DuplicateKey, "a201000100", .{});
    try expectCbor(error.DuplicateKey, "a2616101616102", .{});
    // 1 and 1 again in two bytes; sorted, and not.
    try expectCbor(error.DuplicateKey, "a20100180100", .{});
    try expectCbor(error.DuplicateKey, "a21801000100", .{});
    // 1, 2, 1
    try expectCbor(error.DuplicateKey, "a3010002000100", .{});
    // "ab" whole, then in pieces, in definite and indefinite maps.
    try expectCbor(error.DuplicateKey, "a262616200" ++ "7f61616162ff00", .{});
    try expectCbor(error.DuplicateKey, "bf62616200" ++ "7f61616162ff00ff", .{});
    try expectCbor(error.DuplicateKey, "bf7f61616162ff00" ++ "7f606261" ++ "62ff00ff", .{});
    // Inside another map's value.
    try expectCbor(error.DuplicateKey, "a100a3010002000100", .{});
    // "ab" and "a" are two keys; so are 1 and h'01'.
    _ = try cbor.parse(&hex("a262616200" ++ "7f6161ff00"), .{});
    _ = try cbor.parse(&hex("a20100410100"), .{});
}

test "deterministic form: key order, tags, depth" {
    const strict: cbor.Options = .{ .deterministic = true };
    // RFC 8949 section 4.2.1's example: 10, 100, -1, "z", "aa", [100], [-1], false.
    _ = try cbor.parse(&hex("a80a00186400200061" ++ "7a006261610081186400812000f400"), strict);
    try expectCbor(error.NotDeterministic, "a2200018640" ++ "0", strict);
    try expectCbor(error.NotDeterministic, "a26261610061" ++ "7a00", strict);
    try expectCbor(error.TagNotAllowed, "c000", .ctap2);
    // In CTAP2's form the width of a float is part of its value.
    try expectCbor(error.NotDeterministic, "fb3ff8000000000000", strict);
    _ = try cbor.parse(&hex("fb3ff8000000000000"), .ctap2);
    try expectCbor(error.InvalidUtf8, "61ff", .{});
    try expectCbor(error.InvalidUtf8, "7f61c361bcff", .{});
    const deep: [100]u8 = @splat(0x81);
    try expectCbor(error.TrailingData, "0000", .{});
    try expectCbor(error.TooDeep, "81818100", .{ .max_depth = 2 });
    _ = try cbor.parse(&hex("818100"), .{ .max_depth = 2 });
    try t.expectError(error.TooDeep, cbor.parse(&deep, .{}));
    try t.expectError(error.TooDeep, cbor.parse(&deep, .{ .max_depth = 255 }));
    var e_buf: [8]u8 = undefined;
    var e: cbor.Encoder = .init(&e_buf);
    try e.map(2);
    try e.integer(-1);
    try e.integer(0);
    try e.integer(1);
    try e.integer(0);
    try t.expectError(error.NotDeterministic, e.finish());
    try t.expectError(error.NoSpaceLeft, e.text("abcd"));
}

test "an unsorted map with many keys costs a bounded amount" {
    var buf: [3 + 3 * 60000]u8 = undefined;
    var e: cbor.Encoder = .init(&buf);
    const n = 40000;
    try e.map(n);
    var i: u32 = n;
    while (i > 0) : (i -= 1) {
        try e.unsigned(i);
        try e.nil();
    }
    try t.expectError(error.TooComplex, cbor.parse(e.buffer[0..e.end], .{}));
}

test "WebAuthn Level 3 section 6.5.1: the COSE_Key example" {
    // Its coordinates are those of RFC 9052 appendix C.7.1's first key.
    const bytes = hex("a501020326200121582065eda5a12577c2bae829437fe338701a10aaa375e1bb5b5de108de439c08551d" ++
        "2258201e52ed75701163f7f9e40ddf9f341b3dc9ba860af7e0ca7ca7e9eecd0084d19c");
    const key = try cose.Key.parse(try cbor.parse(&bytes, .ctap2));
    try t.expectEqual(cose.Algorithm.es256, key.algorithm);
    // The private key appendix C.7.2 gives for it.
    const secret = hex("aff907c99f9ad3aae6c4cdf21122bce2bd68b5283e6907154ad911840fa208cf");
    const pair = try Ecdsa.KeyPair.fromSecretKey(try .fromBytes(secret));
    try t.expect(key.public.eql(.{ .p256 = pair.public_key }));
    var buf: [100]u8 = undefined;
    var e: cbor.Encoder = .init(&buf);
    try key.encode(&e);
    try t.expectEqualSlices(u8, &bytes, try e.finish());

    // Damaged ones.
    var bad = bytes;
    bad[20] ^= 1; // off the curve
    try t.expectError(error.BadKey, cose.Key.parse(try cbor.parse(&bad, .{})));
    bad = bytes;
    bad[6] = 2; // P-384 with ES256
    try t.expectError(error.BadKey, cose.Key.parse(try cbor.parse(&bad, .{})));
    bad = bytes;
    bad[2] = 1; // OKP
    try t.expectError(error.BadKey, cose.Key.parse(try cbor.parse(&bad, .{})));
}

test "signatures made by OpenSSL, every algorithm" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("signatures.txt"), '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        errdefer std.debug.print("in {s}\n", .{line[0..40]});
        var cols = std.mem.splitScalar(u8, line, ' ');
        const alg = try std.fmt.parseInt(i32, cols.next().?, 10);
        var key_buf: [3000]u8 = undefined;
        const key_bytes = try std.fmt.hexToBytes(&key_buf, cols.next().?);
        var sig_buf: [5000]u8 = undefined;
        const signature = try std.fmt.hexToBytes(&sig_buf, cols.next().?);
        const key = try cose.Key.parse(try cbor.parse(key_bytes, .ctap2));
        try t.expectEqual(alg, @intFromEnum(key.algorithm));
        try key.verify(signature, &.{ "zig_", "passkey" });
        try t.expectError(error.BadSignature, key.verify(signature, &.{"zig_passkez"}));
        try t.expectError(error.BadSignature, key.verify(signature[0 .. signature.len - 1], &.{"zig_passkey"}));
        try t.expectError(error.BadSignature, key.verify("", &.{"zig_passkey"}));
        signature[signature.len / 2] ^= 1;
        try t.expectError(error.BadSignature, key.verify(signature, &.{"zig_passkey"}));
        var again: [3000]u8 = undefined;
        var e: cbor.Encoder = .init(&again);
        try key.encode(&e);
        try t.expectEqualSlices(u8, key_bytes, try e.finish());
        try t.expectError(error.UnsupportedAlgorithm, key.public.verify(if (alg == -8 or alg == -19) .es256 else .eddsa, signature, &.{"zig_passkey"}));
    }
    try t.expectEqual(28, n);
}

test "certificate chains, against OpenSSL's verdict" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("chains.txt"), '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var cols = std.mem.splitScalar(u8, line, '\t');
        const title = cols.next().?;
        errdefer std.debug.print("in {s}\n", .{title});
        const openssl = std.mem.eql(u8, cols.next().?, "good");
        const roots = try derList(a, cols.next().?);
        var chain: std.ArrayList(pk.x509.Certificate) = .empty;
        for (try derList(a, cols.next().?)) |der| try chain.append(a, try .parse(der));
        const june_2027 = 1811808000;
        const ours = if (pk.x509.verifyPath(chain.items, roots, .{ .now = june_2027 })) |_| true else |_| false;
        // Where the two differ, and are meant to.
        const Different = enum { @"second root with the same name", @"wrong order", @"RSA 1024 root", @"P-521 root", @"signed with SHA-1" };
        try t.expectEqual(if (std.meta.stringToEnum(Different, title) != null) !openssl else openssl, ours);
        if (std.mem.eql(u8, title, "signed with SHA-1")) try pk.x509.verifyPath(chain.items, roots, .{ .now = june_2027, .sha1 = true });
    }
    try t.expectEqual(24, n);
}

fn derList(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |h| try list.append(a, try std.fmt.hexToBytes(try a.alloc(u8, h.len / 2), h));
    return list.items;
}

test "JSON responses" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good =
        \\{"id":"AQI","rawId":"AQI","type":"public-key","clientExtensionResults":{},
        \\ "response":{"clientDataJSON":"e30","authenticatorData":"AA","signature":"AQID","userHandle":null}}
    ;
    const r = try pk.json.parseAuthentication(a, good);
    try t.expectEqualSlices(u8, &.{ 1, 2 }, r.credential_id);
    try t.expectEqualStrings("{}", r.client_data_json);
    try t.expectEqual(null, r.user_handle);
    for ([_]Edit{
        .{ "\"rawId\":\"AQI\"", "\"rawId\":\"AQM\"" },
        .{ "public-key", "password" },
        .{ "AQID", "AQI=" },
        .{ "AQID", "AQ/D" },
        .{ "\"signature\"", "\"sig\"" },
        .{ "}}", "}" },
    }) |e| {
        const bad = try std.mem.replaceOwned(u8, a, good, e[0], e[1]);
        try t.expectError(error.BadResponse, pk.json.parseAuthentication(a, bad));
    }
    try t.expectError(error.BadResponse, pk.json.parseRegistration(a, good));
}

// ---------------------------------------------------------------------------------------------
// WebAuthn Level 3 section 16

const Vector = struct {
    name: []const u8,
    text: []const u8,

    fn get(v: Vector, a: std.mem.Allocator, key: []const u8) ![]u8 {
        return find(a, v.text, key) orelse error.MissingVector;
    }
};

fn find(a: std.mem.Allocator, text: []const u8, key: []const u8) ?[]u8 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const at = std.mem.find(u8, line, " = ") orelse continue;
        if (!std.mem.eql(u8, line[0..at], key)) continue;
        const out = a.alloc(u8, (line.len - at - 3) / 2) catch return null;
        return std.fmt.hexToBytes(out, line[at + 3 ..]) catch null;
    }
    return null;
}

fn vector(name: []const u8) !Vector {
    var it = vectors();
    while (it.next()) |v| if (std.mem.eql(u8, v.name, name)) return v;
    return error.MissingVector;
}

const VectorIterator = struct {
    parts: std.mem.SplitIterator(u8, .sequence),

    fn next(it: *VectorIterator) ?Vector {
        const part = it.parts.next() orelse return null;
        const end = std.mem.findScalar(u8, part, ']') orelse return null;
        return .{ .name = part[0..end], .text = part[end + 1 ..] };
    }
};

fn vectors() VectorIterator {
    var it: VectorIterator = .{ .parts = std.mem.splitSequence(u8, section_16, "\n[") };
    _ = it.parts.next();
    return it;
}

/// Everything one vector needs, on an arena.
const Case = struct {
    arena: std.heap.ArenaAllocator,
    registration: pk.registration.Response,
    registration_options: pk.registration.Options,
    login: pk.authentication.Response,
    login_options: pk.authentication.Options,

    const algorithms = [_]cose.Algorithm{ .es256, .es384, .es512, .rs256, .eddsa, @enumFromInt(-53) };
    /// 2026-01-01; the certificates of the vectors run from 2024 to 3024.
    const now = 1767225600;

    fn init(c: *Case, name: []const u8) !void {
        c.arena = .init(t.allocator);
        errdefer c.arena.deinit();
        const a = c.arena.allocator();
        const v = try vector(name);
        const anchors = try a.dupe([]const u8, &.{find(a, section_16, "attestation_ca_cert").?});
        const id = try v.get(a, "registration.credential_id");
        const client: pk.client_data.Expected = .{
            .challenge = try v.get(a, "registration.challenge"),
            .origins = &.{"https://example.org"},
            .cross_origin = std.mem.endsWith(u8, name, "Origin"),
            .top_origins = if (std.mem.endsWith(u8, name, "topOrigin")) &.{"https://example.com"} else &.{},
        };
        c.registration = .{
            .client_data_json = try v.get(a, "registration.clientDataJSON"),
            .attestation_object = try v.get(a, "registration.attestationObject"),
            .credential_id = id,
        };
        const certified = std.mem.find(u8, name, "none") == null and std.mem.find(u8, name, "self") == null;
        c.registration_options = .{
            .client = client,
            .rp_id = "example.org",
            .user_verification = false,
            .algorithms = &algorithms,
            .trust = if (certified) .{ .anchors = anchors } else .any,
            .now = now,
        };
        c.login = .{
            .credential_id = id,
            .client_data_json = try v.get(a, "authentication.clientDataJSON"),
            .authenticator_data = try v.get(a, "authentication.authenticatorData"),
            .signature = try v.get(a, "authentication.signature"),
        };
        c.login_options = .{
            .client = client,
            .rp_id = "example.org",
            .user_verification = false,
            .user = .{ .known = "user" },
            .credential = undefined,
        };
        c.login_options.client.challenge = try v.get(a, "authentication.challenge");
    }

    fn deinit(c: *Case) void {
        c.arena.deinit();
    }

    fn register(c: *Case) pk.registration.Error!pk.registration.Registration {
        const r = try pk.registration.verify(t.allocator, c.registration, c.registration_options);
        c.login_options.credential = r.credential();
        return r;
    }

    fn authenticate(c: *Case) pk.authentication.Error!pk.authentication.Login {
        return pk.authentication.verify(t.allocator, c.login, c.login_options);
    }

    fn expectRegister(c: *Case, expected: pk.registration.Error) !void {
        try t.expectError(expected, c.register());
    }

    fn expectLogin(c: *Case, expected: pk.authentication.Error) !void {
        try t.expectError(expected, c.authenticate());
    }

    /// Everything but the arena, which has grown since.
    fn restore(c: *Case, from: *const Case) void {
        const arena = c.arena;
        c.* = from.*;
        c.arena = arena;
    }
};

test "WebAuthn section 16: registration and login" {
    const F = pk.attestation.Format;
    const T = pk.attestation.Type;
    const Expected = struct { []const u8, F, T };
    for ([_]Expected{
        .{ "none.ES256", .none, .none },
        .{ "packed-self.ES256", .packed_, .self },
        .{ "none.ES256.crossOrigin", .none, .none },
        .{ "none.ES256.topOrigin", .none, .none },
        .{ "none.ES256.long-credential-id", .none, .none },
        .{ "packed.ES256", .packed_, .certified },
        .{ "packed.ES384", .packed_, .certified },
        .{ "packed.EdDSA", .packed_, .certified },
        .{ "tpm.ES256", .tpm, .certified },
        .{ "android-key.ES256", .android_key, .certified },
        .{ "apple.ES256", .apple, .anonymization_ca },
        .{ "fido-u2f.ES256", .fido_u2f, .certified },
    }) |e| {
        errdefer std.debug.print("in {s}\n", .{e[0]});
        var c: Case = undefined;
        try c.init(e[0]);
        defer c.deinit();
        const r = try c.register();
        try t.expectEqual(e[1], r.format);
        try t.expectEqual(e[2], r.attestation_type);
        try t.expectEqual(e[2] == .certified or e[2] == .anonymization_ca, r.trusted);
        const v = try vector(e[0]);
        try t.expectEqualSlices(u8, try v.get(c.arena.allocator(), "registration.aaguid"), &r.aaguid);
        const login = try c.authenticate();
        try t.expectEqual(pk.authentication.Counter.unused, login.counter);
    }
}

test "WebAuthn section 16: what std.crypto cannot verify is refused" {
    for ([_]struct { []const u8, pk.registration.Error }{
        .{ "packed.ES512", error.UnsupportedAlgorithm },
        .{ "packed.Ed448", error.UnsupportedAlgorithm },
        // A modulus of 4484 bits.
        .{ "packed.RS256", error.UnsupportedKey },
    }) |e| {
        var c: Case = undefined;
        try c.init(e[0]);
        defer c.deinit();
        try c.expectRegister(e[1]);
    }
}

test "client data: each field" {
    var c: Case = undefined;
    try c.init("none.ES256.topOrigin");
    defer c.deinit();
    const good = c.registration.client_data_json;
    const R = struct { []const u8, []const u8, pk.registration.Error };
    for ([_]R{
        .{ "webauthn.create", "webauthn.get", error.WrongType },
        .{ "https://example.org", "https://example.org.evil.example", error.OriginMismatch },
        .{ "https://example.org", "http://example.org", error.OriginMismatch },
        .{ "https://example.com", "https://example.net", error.CrossOrigin },
        .{ "\"type\"", "\"type\":\"webauthn.create\",\"type\"", error.BadClientData },
        .{ "\"origin\"", "\"origins\"", error.BadClientData },
        .{ "{", "[{", error.BadClientData },
        .{ "\"challenge\":\"", "\"challenge\":\"A", error.ChallengeMismatch },
    }) |e| {
        errdefer std.debug.print("in {s} -> {s}\n", .{ e[0], e[1] });
        c.registration.client_data_json = try std.mem.replaceOwned(u8, c.arena.allocator(), good, e[0], e[1]);
        try c.expectRegister(e[2]);
    }
    c.registration.client_data_json = good;
    _ = try c.register();
    c.registration_options.client.cross_origin = false;
    try c.expectRegister(error.CrossOrigin);
    c.registration_options.client.cross_origin = true;
    c.registration_options.client.origins = &.{};
    try c.expectRegister(error.OriginMismatch);
    c.registration_options.client.origins = &.{"https://example.org"};
    // A challenge that was not set, or is too short to be one, matches nothing.
    c.registration_options.client.challenge = "";
    c.registration.client_data_json = try std.mem.replaceOwned(u8, c.arena.allocator(), good, "\"challenge\":\"", "\"challenge\":\"\",\"x\":\"");
    try c.expectRegister(error.ChallengeMismatch);
    // The login's challenge is not the registration's.
    c.registration.client_data_json = good;
    c.registration_options.client.challenge = c.login_options.client.challenge;
    try c.expectRegister(error.ChallengeMismatch);
    // A byte order mark is no part of the JSON, but it is part of what is signed.
    _ = try pk.client_data.verify(t.allocator, try std.mem.concat(c.arena.allocator(), u8, &.{ "\xef\xbb\xbf", good }), .create, blk: {
        var x = c.registration_options.client;
        x.challenge = try (try vector("none.ES256.topOrigin")).get(c.arena.allocator(), "registration.challenge");
        break :blk x;
    });
}

test "crossOrigin without topOrigin" {
    var c: Case = undefined;
    try c.init("none.ES256.crossOrigin");
    defer c.deinit();
    c.registration_options.client.cross_origin = false;
    try c.expectRegister(error.CrossOrigin);
}

test "registration: authenticator data" {
    var c: Case = undefined;
    try c.init("none.ES256");
    defer c.deinit();
    const a = c.arena.allocator();
    const good = try Object.read(a, c.registration.attestation_object);
    _ = try c.register();
    const flags = good.data[32];
    c.registration_options.user_verification = flags & 4 == 0;
    if (flags & 4 == 0) try c.expectRegister(error.UserNotVerified);
    c.registration_options.user_verification = true;
    const F = struct { u8, ?pk.registration.Error };
    for ([_]F{
        .{ 0x45, null },
        .{ 0x44, error.UserNotPresent },
        .{ 0x41, error.UserNotVerified },
        .{ 0x55, error.BadBackupState },
        .{ 0x5d, null },
        // No credential in it; extensions promised but not there.
        .{ 0x05, error.BadAuthenticatorData },
        .{ 0xc5, error.BadAuthenticatorData },
    }) |f| {
        errdefer std.debug.print("in {x}\n", .{f[0]});
        var o = good;
        o.data = try a.dupe(u8, good.data);
        o.data[32] = f[0];
        c.registration.attestation_object = try o.write(a);
        if (f[1]) |e| try c.expectRegister(e) else _ = try c.register();
    }
    {
        var o = good;
        o.data = try a.dupe(u8, good.data);
        o.data[32] = 0x44;
        c.registration.attestation_object = try o.write(a);
        c.registration_options.conditional = true;
        try t.expect(!(try c.register()).user_present);
        c.registration_options.conditional = false;
    }
    // Every length short of the whole, and one byte more.
    for (0..good.data.len) |n| {
        var o = good;
        o.data = good.data[0..n];
        c.registration.attestation_object = try o.write(a);
        try c.expectRegister(error.BadAuthenticatorData);
    }
    var o = good;
    o.data = try std.mem.concat(a, u8, &.{ good.data, &.{0} });
    c.registration.attestation_object = try o.write(a);
    try c.expectRegister(error.BadAuthenticatorData);

    c.registration.attestation_object = try good.write(a);
    c.registration_options.user_verification = false;
    c.registration_options.rp_id = "example.com";
    try c.expectRegister(error.RpIdMismatch);
    c.registration_options.rp_id = "example.org";
    c.registration_options.algorithms = &.{ .eddsa, .rs256 };
    try c.expectRegister(error.AlgorithmNotOffered);
    c.registration_options.algorithms = &pk.registration.default_algorithms;
    c.registration.credential_id = "another";
    try c.expectRegister(error.CredentialIdMismatch);
    c.registration.credential_id = null;
    _ = try c.register();
    c.registration_options.trust = .{ .anchors = &.{} };
    try c.expectRegister(error.AttestationNotAccepted);
    c.registration_options.trust = .any;

    o = good;
    o.format = "android-safetynet";
    c.registration.attestation_object = try o.write(a);
    try c.expectRegister(error.UnsupportedAttestationFormat);
    o.format = "None";
    c.registration.attestation_object = try o.write(a);
    try c.expectRegister(error.UnsupportedAttestationFormat);
    o = good;
    o.statement = &.{.{ .name = "sig", .value = &.{0} }};
    c.registration.attestation_object = try o.write(a);
    try c.expectRegister(error.BadAttestationStatement);
}

test "registration: a public key with more in it, or written another way" {
    var c: Case = undefined;
    try c.init("none.ES256");
    defer c.deinit();
    const a = c.arena.allocator();
    const good = try Object.read(a, c.registration.attestation_object);
    const id_len = std.mem.readInt(u16, good.data[53..55], .big);
    const before = good.data[0 .. 55 + id_len];
    const key = good.data[before.len..];
    try t.expectEqualStrings("\xa5\x01\x02\x03\x26\x20\x01\x21", key[0..8]);
    for ([_]struct { []const []const u8, Outcome }{
        .{ &.{key}, null },
        .{ &.{ "\xa6", key[1..], "\x38\x45\x40" }, error.BadKey }, // -70: h''
        .{ &.{ "\xa5\x03\x26\x01\x02", key[5..] }, error.BadKey },
        .{ &.{ "\xa5\x18\x01", key[2..] }, error.BadKey },
        .{ &.{ "\xb8\x05", key[1..] }, error.BadKey },
        .{ &.{ "\xbf", key[1..], "\xff" }, error.BadKey },
    }) |x| {
        var o = good;
        o.data = try std.mem.concat(a, u8, &.{ before, try std.mem.concat(a, u8, x[0]) });
        try expectObject(&c, o, x[1]);
    }
}

test "login: each check" {
    var c: Case = undefined;
    try c.init("none.ES256");
    defer c.deinit();
    const a = c.arena.allocator();
    _ = try c.register();
    _ = try c.authenticate();
    const good = c;

    c.login_options.allowed = &.{ "x", "y" };
    try c.expectLogin(error.CredentialNotAllowed);
    c.login_options.allowed = &.{ "x", c.login.credential_id };
    _ = try c.authenticate();
    c.login_options.credential.id = "x";
    try c.expectLogin(error.CredentialIdMismatch);
    c.restore(&good);
    c.login.user_handle = "other";
    try c.expectLogin(error.UserHandleMismatch);
    c.login.user_handle = "user";
    _ = try c.authenticate();
    c.login_options.user = .{ .discovered = "user" };
    _ = try c.authenticate();
    c.login.user_handle = null;
    try c.expectLogin(error.UserHandleMissing);
    c.login.user_handle = "";
    try c.expectLogin(error.UserHandleMismatch);
    c.restore(&good);
    c.login_options.rp_id = "example.net";
    try c.expectLogin(error.RpIdMismatch);
    c.restore(&good);
    c.login_options.credential.backup_eligible = !c.login_options.credential.backup_eligible;
    try c.expectLogin(error.BackupEligibilityChanged);
    c.restore(&good);
    c.login.client_data_json = c.registration.client_data_json;
    try c.expectLogin(error.WrongType);
    c.restore(&good);
    c.login_options.credential.sign_count = 1;
    try c.expectLogin(error.CounterNotIncreased);
    c.login_options.accept_stale_counter = true;
    const stale = try c.authenticate();
    try t.expectEqual(pk.authentication.Counter.not_increased, stale.counter);
    try t.expectEqual(1, stale.credential.sign_count);
    c.restore(&good);
    // Every bit of the signature, and of the data it covers after the checked header.
    for (0..c.login.signature.len) |i| {
        const s = try a.dupe(u8, good.login.signature);
        s[i] ^= 1;
        c.login.signature = s;
        try c.expectLogin(error.BadSignature);
    }
    c.restore(&good);
    c.login.signature = "";
    try c.expectLogin(error.BadSignature);
    c.restore(&good);
    const json = try a.dupe(u8, good.login.client_data_json);
    json[json.len - 1] = ' ';
    c.login.client_data_json = try std.mem.concat(a, u8, &.{ json, "}" });
    try c.expectLogin(error.BadSignature);

    // The published private key signs what the vector does not have.
    const pair = try keyPair(a, "none.ES256", "registration.credential_private_key");
    c.restore(&good);
    const data = try a.dupe(u8, good.login.authenticator_data);
    c.login.authenticator_data = data;
    const S = struct { u8, u32, u32, ?pk.authentication.Error };
    const be: u8 = if (good.login_options.credential.backup_eligible) 8 else 0;
    c.login_options.user_verification = true;
    for ([_]S{
        .{ 0x05, 0, 7, null },
        .{ 0x05, 6, 7, null },
        .{ 0x05, 7, 7, error.CounterNotIncreased },
        .{ 0x05, 8, 7, error.CounterNotIncreased },
        .{ 0x01, 0, 0, error.UserNotVerified },
        .{ 0x04, 0, 0, error.UserNotPresent },
        .{ 0x85, 0, 0, error.BadAuthenticatorData },
    }) |s| {
        data[32] = s[0] | be;
        std.mem.writeInt(u32, data[33..37], s[2], .big);
        c.login_options.credential.sign_count = s[1];
        c.login.signature = try sign(a, pair, &.{ data, &sha256(c.login.client_data_json) });
        if (s[3]) |e| try c.expectLogin(e) else try t.expectEqual(s[2], (try c.authenticate()).credential.sign_count);
    }
}

fn sha256(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

fn keyPair(a: std.mem.Allocator, name: []const u8, key: []const u8) !Ecdsa.KeyPair {
    const secret = if (std.mem.eql(u8, name, "")) find(a, section_16, key).? else try (try vector(name)).get(a, key);
    return .fromSecretKey(try .fromBytes(secret[0..32].*));
}

fn sign(a: std.mem.Allocator, pair: Ecdsa.KeyPair, parts: []const []const u8) ![]u8 {
    var signer = try pair.signer(null);
    for (parts) |p| signer.update(p);
    var buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    return a.dupe(u8, (try signer.finalize()).toDer(&buf));
}

/// An attestation object in parts, to be put together again with changes.
const Object = struct {
    format: []const u8,
    data: []u8,
    statement: []const Field,

    /// `value` is CBOR.
    const Field = struct { name: []const u8, value: []const u8 };

    fn read(a: std.mem.Allocator, bytes: []const u8) !Object {
        const m = (try cbor.parse(bytes, .{})).map().?;
        var fields: std.ArrayList(Field) = .empty;
        var s = m.get("attStmt").?.map().?;
        while (s.next()) |p| try fields.append(a, .{ .name = p.key.text().?, .value = p.value.raw });
        return .{ .format = m.get("fmt").?.text().?, .data = try a.dupe(u8, m.get("authData").?.bytes().?), .statement = fields.items };
    }

    fn write(o: Object, a: std.mem.Allocator) ![]u8 {
        const buf = try a.alloc(u8, 16384);
        var e: cbor.Encoder = .init(buf);
        try e.map(3);
        try e.text("fmt");
        try e.text(o.format);
        try e.text("attStmt");
        try e.map(o.statement.len);
        for (o.statement) |f| {
            try e.text(f.name);
            try e.raw(f.value);
        }
        try e.text("authData");
        try e.bytes(o.data);
        return buf[0..e.end];
    }

    fn get(o: Object, name: []const u8) cbor.Item {
        for (o.statement) |f| if (std.mem.eql(u8, f.name, name)) return .{ .raw = f.value };
        unreachable;
    }

    /// With another value for one field, or without it.
    fn with(o: Object, a: std.mem.Allocator, name: []const u8, value: ?[]const u8) !Object {
        var fields: std.ArrayList(Field) = .empty;
        for (o.statement) |f| if (!std.mem.eql(u8, f.name, name)) try fields.append(a, f) else if (value) |v| try fields.append(a, .{ .name = name, .value = v });
        var copy = o;
        copy.statement = fields.items;
        return copy;
    }
};

fn encoded(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const buf = try a.alloc(u8, bytes.len + 9);
    var e: cbor.Encoder = .init(buf);
    try e.bytes(bytes);
    return buf[0..e.end];
}

fn certificateList(a: std.mem.Allocator, list: []const []const u8) ![]u8 {
    const buf = try a.alloc(u8, 16384);
    var e: cbor.Encoder = .init(buf);
    try e.array(list.len);
    for (list) |c| try e.bytes(c);
    return buf[0..e.end];
}

fn firstCertificate(o: Object) []const u8 {
    var list = o.get("x5c").array().?;
    return list.next().?.bytes().?;
}

const Edit = struct { []const u8, []const u8 };

fn edited(a: std.mem.Allocator, bytes: []const u8, edits: []const Edit) ![]u8 {
    var out = try a.dupe(u8, bytes);
    for (edits) |e| {
        errdefer std.debug.print("edit {x}\n", .{e[0]});
        try t.expectEqual(1, std.mem.count(u8, out, e[0]));
        out = try std.mem.replaceOwned(u8, a, out, e[0], e[1]);
    }
    return out;
}

/// The certificate with edits that keep its length, signed again by the vectors' CA.
fn reissue(a: std.mem.Allocator, certificate: []const u8, edits: []const Edit) ![]u8 {
    var outer: pk.der.Reader = .{ .rest = certificate };
    var r = try outer.enter(pk.der.sequence);
    const before = (try r.any()).raw;
    const algorithm = (try r.any()).raw;
    const tbs = try edited(a, before, edits);
    try t.expectEqual(before.len, tbs.len);
    const signature = try sign(a, try keyPair(a, "", "attestation_ca_key"), &.{tbs});
    const tail = try std.mem.concat(a, u8, &.{ algorithm, &.{ 3, @intCast(signature.len + 1), 0 }, signature });
    const len = tbs.len + tail.len;
    return std.mem.concat(a, u8, &.{ &.{ 0x30, 0x82, @intCast(len >> 8), @truncate(len) }, tbs, tail });
}

const Outcome = ?pk.registration.Error;

/// Registers with the first certificate edited.
fn expectReissued(c: *Case, good: Object, edits: []const Edit, outcome: Outcome) !void {
    errdefer for (edits) |e| std.debug.print("{x} -> {x}\n", .{ e[0], e[1] });
    const a = c.arena.allocator();
    const cert = try reissue(a, firstCertificate(good), edits);
    try expectObject(c, try good.with(a, "x5c", try certificateList(a, &.{cert})), outcome);
}

fn expectObject(c: *Case, o: Object, outcome: Outcome) !void {
    c.registration.attestation_object = try o.write(c.arena.allocator());
    if (outcome) |e| try c.expectRegister(e) else _ = try c.register();
}

const key_usage = hex("300e0603551d0f0101ff040403020780");
const not_ca = hex("300c0603551d130101ff04023000");

test "packed: certificate requirements and path" {
    var c: Case = undefined;
    try c.init("packed.ES256");
    defer c.deinit();
    const a = c.arena.allocator();
    const good = try Object.read(a, c.registration.attestation_object);
    try expectReissued(&c, good, &.{}, null);
    const bad = error.BadAttestationCertificate;
    try expectReissued(&c, good, &.{.{ &hex("0c1941757468"), &hex("0c1941757469") }}, bad); // OU
    try expectReissued(&c, good, &.{.{ &hex("550406130241413059"), &hex("550407130241413059") }}, bad); // no C
    try expectReissued(&c, good, &.{.{ &hex("a003020102"), &hex("a003020101") }}, bad); // version 2
    try expectReissued(&c, good, &.{.{ &hex("551d23"), &hex("551d0e") }}, bad); // an extension twice
    try expectReissued(&c, good, &.{.{ &hex("0403023062311e"), &hex("0403033062311e") }}, bad); // two algorithms
    // A certificate authority.
    try expectReissued(&c, good, &.{.{ &(not_ca ++ key_usage), &hex("300f0603551d130101ff040530030101ff" ++ "300b0603551d0f040403020780") }}, bad);
    // Issued well, but not to be believed.
    try expectReissued(&c, good, &.{.{ &hex("551d0f"), &hex("551d63") }}, error.UntrustedCertificate); // unknown and critical
    try expectReissued(&c, good, &.{.{ "Attestation CA", "Attestation CB" }}, error.UntrustedCertificate);
    try expectReissued(&c, good, &.{.{ "240101000000Z\x18", "270101000000Z\x18" }}, error.CertificateExpired);
    try expectReissued(&c, good, &.{.{ "\x0f30240101", "\x0f20240102" }}, error.CertificateExpired);

    // The model's AAGUID, right, wrong, and critical.
    const cert = firstCertificate(good);
    const old = cert[std.mem.find(u8, cert, &key_usage).?..][0..47];
    const aaguid = good.data[37..53].*;
    const filler = hex("300a0603551d630403020105");
    const prefix = hex("3021060b2b0601040182e51c01010404120410");
    try expectReissued(&c, good, &.{.{ old, &(prefix ++ aaguid ++ filler) }}, null);
    var other = aaguid;
    other[15] ^= 1;
    try expectReissued(&c, good, &.{.{ old, &(prefix ++ other ++ filler) }}, error.AttestationMismatch);
    const critical = hex("3024060b2b0601040182e51c0101040101ff04120410");
    try expectReissued(&c, good, &.{.{ old, &(critical ++ aaguid ++ hex("30070603551d630400")) }}, bad);

    c.registration.attestation_object = try good.write(a);
    const root = c.registration_options.trust.anchors[0];
    const T = struct { []const []const u8, i64, Outcome };
    for ([_]T{
        .{ &.{root}, Case.now, null },
        .{ &.{cert}, Case.now, null },
        .{ &.{ try reissue(a, cert, &.{}), root }, Case.now, null },
        .{ &.{}, Case.now, error.UntrustedCertificate },
        // Another certificate of the same CA.
        .{ &.{try reissue(a, cert, &.{.{ &hex("551d0f"), &hex("551d63") }})}, Case.now, error.UntrustedCertificate },
        .{ &.{ "junk", root }, Case.now, error.BadAnchor },
        .{ &.{root}, 1000000000, error.CertificateExpired },
        .{ &.{root}, -1, error.CertificateExpired },
        .{ &.{cert}, 1000000000, error.CertificateExpired },
    }) |x| {
        c.registration_options.trust = .{ .anchors = x[0] };
        c.registration_options.now = x[1];
        if (x[2]) |e| try c.expectRegister(e) else try t.expect((try c.register()).trusted);
    }
    // An unknown critical extension counts even in a certificate that is its own anchor.
    const strange = try reissue(a, cert, &.{.{ &hex("551d0f"), &hex("551d63") }});
    c.registration_options.trust = .{ .anchors = &.{strange} };
    c.registration_options.now = Case.now;
    try expectObject(&c, try good.with(a, "x5c", try certificateList(a, &.{strange})), error.UntrustedCertificate);
    c.registration.attestation_object = try good.write(a);
    // Without anchors the statement is still verified, and nothing is claimed about it.
    c.registration_options.trust = .any;
    try t.expect(!(try c.register()).trusted);

    c.registration_options.trust = .{ .anchors = &.{root} };
    c.registration_options.now = Case.now;
    var nine: [9][]const u8 = @splat(cert);
    try expectObject(&c, try good.with(a, "x5c", try certificateList(a, nine[0..8])), null);
    try expectObject(&c, try good.with(a, "x5c", try certificateList(a, &nine)), error.BadAttestationStatement);
    try expectObject(&c, try good.with(a, "x5c", &.{0x80}), error.BadAttestationStatement);
    // Taken for self attestation, the signature is by the wrong key.
    try expectObject(&c, try good.with(a, "x5c", null), error.BadAttestationSignature);
    try expectObject(&c, try good.with(a, "alg", &.{0x27}), error.UnsupportedAttestation);
    try expectObject(&c, try good.with(a, "alg", null), error.BadAttestationStatement);
    try expectObject(&c, try good.with(a, "sig", null), error.BadAttestationStatement);
    var changed = good;
    changed.data = try a.dupe(u8, good.data);
    changed.data[36] ^= 1;
    try expectObject(&c, changed, error.BadAttestationSignature);
}

test "packed: self attestation" {
    var c: Case = undefined;
    try c.init("packed-self.ES256");
    defer c.deinit();
    const a = c.arena.allocator();
    const good = try Object.read(a, c.registration.attestation_object);
    try expectObject(&c, try good.with(a, "alg", &hex("3822")), error.AttestationMismatch);
    const s = try a.dupe(u8, good.get("sig").raw);
    s[s.len - 1] ^= 1;
    try expectObject(&c, try good.with(a, "sig", s), error.BadAttestationSignature);
    var ecdaa = good;
    ecdaa.statement = try std.mem.concat(a, Object.Field, &.{ good.statement, &.{.{ .name = "ecdaaKeyId", .value = &.{0x40} }} });
    try expectObject(&c, ecdaa, error.UnsupportedAttestation);
}

test "tpm: certificate, structures and what they are bound to" {
    var c: Case = undefined;
    try c.init("tpm.ES256");
    defer c.deinit();
    const a = c.arena.allocator();
    const good = try Object.read(a, c.registration.attestation_object);
    try expectReissued(&c, good, &.{}, null);
    const bad = error.BadAttestationCertificate;
    try expectReissued(&c, good, &.{.{ &hex("6781050803"), &hex("6781050804") }}, bad);
    try expectReissued(&c, good, &.{.{ &hex("6781050201"), &hex("6781050209") }}, bad);
    try expectReissued(&c, good, &.{.{ &hex("6781050202"), &hex("6781050209") }}, bad);
    try expectReissued(&c, good, &.{.{ &hex("6781050203"), &hex("6781050209") }}, bad);
    try expectReissued(&c, good, &.{.{ &hex("67810502010c0b69643a"), &hex("67810502010c0b69643b") }}, bad);
    try expectReissued(&c, good, &.{.{ &hex("67810502010c0b69643a30"), &hex("67810502010c0b69643a47") }}, bad);
    try expectReissued(&c, good, &.{.{ &hex("a003020102"), &hex("a003020101") }}, bad);
    try expectReissued(&c, good, &.{.{ &hex("551d25"), &hex("551d64") }}, bad);
    try expectReissued(&c, good, &.{.{ &hex("551d130101ff"), &hex("551d650101ff") }}, bad); // no basic constraints
    try expectReissued(&c, good, &.{.{ &(not_ca ++ key_usage), &hex("300f0603551d130101ff040530030101ff" ++ "300b0603551d0f040403020780") }}, bad);
    // A subject, in the place of the key identifier.
    const cert = firstCertificate(good);
    const identifier = cert[std.mem.find(u8, cert, &hex("301d0603551d0e")).?..][0..31];
    try expectReissued(&c, good, &.{
        .{ identifier, "" },
        .{ &hex("a381d33081d0"), &hex("a381b43081b1") },
        .{ &hex("5a30003059"), &(hex("5a301f311d301b06035504030c14") ++ "12345678901234567890".* ++ hex("3059")) },
    }, bad);

    const mismatch = error.AttestationMismatch;
    const malformed = error.BadAttestationStatement;
    const info = good.get("certInfo").bytes().?;
    const name = info[info.len - 36 ..][0..34];
    const extra = info[10..42]; // after an empty qualifiedSigner
    const pair = try keyPair(a, "tpm.ES256", "registration.attestation_private_key");
    const flipped = try a.dupe(u8, name);
    flipped[33] ^= 1;
    const I = struct { []const Edit, Outcome };
    for ([_]I{
        .{ &.{}, null },
        .{ &.{.{ &hex("ff544347"), &hex("ff544346") }}, malformed },
        .{ &.{.{ &hex("8017"), &hex("8018") }}, malformed },
        .{ &.{.{ extra, "12345678901234567890123456789012" }}, mismatch },
        .{ &.{.{ name, flipped }}, mismatch },
        .{ &.{.{ name, name[0..33] }}, malformed },
    }) |x| {
        errdefer std.debug.print("certInfo {x}\n", .{if (x[0].len > 0) x[0][0][0] else ""});
        const new = try edited(a, info, x[0]);
        const o = try good.with(a, "certInfo", try encoded(a, new));
        try expectObject(&c, try o.with(a, "sig", try encoded(a, try sign(a, pair, &.{new}))), x[1]);
        if (x[0].len > 0) try expectObject(&c, o, error.BadAttestationSignature);
    }
    const area = good.get("pubArea").bytes().?;
    const P = struct { []const Edit, Outcome };
    for ([_]P{
        // Another object attribute: the same key, but not what the TPM certified.
        .{ &.{.{ &hex("0023000b00040000"), &hex("0023000b00040001") }}, mismatch },
        .{ &.{.{ &hex("0023000b"), &hex("0023000c") }}, mismatch },
        .{ &.{.{ &hex("001000030010"), &hex("001000040010") }}, mismatch },
        .{ &.{.{ &hex("0023000b"), &hex("0001000b") }}, malformed },
        .{ &.{.{ area[area.len - 4 ..], area[area.len - 3 ..] }}, malformed },
        .{ &.{.{ area[area.len - 4 ..], "abcd" }}, mismatch },
    }) |x| try expectObject(&c, try good.with(a, "pubArea", try encoded(a, try edited(a, area, x[0]))), x[1]);
    // All of it in order, but for another key than the credential's, or on another curve.
    for ([_]Edit{ .{ area[area.len - 4 ..], "abcd" }, .{ &hex("001000030010"), &hex("001000040010") } }) |edit| {
        const other = try edited(a, area, &.{edit});
        const certified = try edited(a, info, &.{.{ name, &(hex("000b") ++ sha256(other)) }});
        const o = try (try good.with(a, "pubArea", try encoded(a, other))).with(a, "certInfo", try encoded(a, certified));
        try expectObject(&c, try o.with(a, "sig", try encoded(a, try sign(a, pair, &.{certified}))), mismatch);
    }
    try expectObject(&c, try good.with(a, "ver", "\x631.2"), error.UnsupportedAttestation);
    try expectObject(&c, try good.with(a, "x5c", null), malformed);
}

test "android-key: the key description" {
    var c: Case = undefined;
    try c.init("android-key.ES256");
    defer c.deinit();
    const a = c.arena.allocator();
    const good = try Object.read(a, c.registration.attestation_object);
    const mismatch = error.AttestationMismatch;
    const bad = error.BadAttestationCertificate;
    try expectReissued(&c, good, &.{}, null);
    try expectReissued(&c, good, &.{.{ &hex("a1053103020102"), &hex("a1053103020103") }}, mismatch);
    try expectReissued(&c, good, &.{.{ &hex("bf853e03020100"), &hex("bf853e03020101") }}, mismatch);
    try expectReissued(&c, good, &.{.{ &hex("0420b435"), &hex("0420b434") }}, mismatch);
    try expectReissued(&c, good, &.{.{ &hex("d679020111"), &hex("d679020112") }}, bad);
    // Without an origin, or a purpose: tags 703 and 2 instead.
    try expectReissued(&c, good, &.{.{ &hex("bf853e"), &hex("bf853f") }}, mismatch);
    try expectReissued(&c, good, &.{.{ &hex("a10531"), &hex("a20531") }}, mismatch);
    // allApplications, on the software list.
    try expectReissued(&c, good, &.{
        .{ &key_usage, &hex("30080603551d63040105") },
        .{ &hex("3053060a2b"), &hex("3059060a2b") },
        .{ &hex("04453043"), &hex("044b3049") },
        .{ &hex("04003000300e"), &hex("04003006bf8458020500300e") },
    }, mismatch);
    // The certificate's key signs for a credential with another one.
    const pair = try keyPair(a, "android-key.ES256", "registration.credential_private_key");
    const own = pair.public_key.toUncompressedSec1();
    const other = (try keyPair(a, "", "attestation_ca_key")).public_key.toUncompressedSec1();
    var swapped = good;
    swapped.data = try edited(a, good.data, &.{ .{ own[1..33], other[1..33] }, .{ own[33..], other[33..] } });
    const signature = try sign(a, pair, &.{ swapped.data, &sha256(c.registration.client_data_json) });
    try expectObject(&c, try swapped.with(a, "sig", try encoded(a, signature)), mismatch);
    // Both properties enforced by software only.
    const software: []const Edit = &.{.{ &hex("3000300ea1053103020102bf853e03020100"), &hex("300ea1053103020102bf853e030201003000") }};
    try expectReissued(&c, good, software, mismatch);
    c.registration_options.attestation.android_hardware_only = false;
    try expectReissued(&c, good, software, null);
    try expectReissued(&c, good, &.{.{ &hex("bf853e"), &hex("bf853f") }}, mismatch);
    try expectReissued(&c, good, &.{.{ &hex("a10531"), &hex("a20531") }}, mismatch);
}

test "apple and fido-u2f: what they are bound to" {
    var c: Case = undefined;
    try c.init("apple.ES256");
    defer c.deinit();
    const a = c.arena.allocator();
    const good = try Object.read(a, c.registration.attestation_object);
    try expectReissued(&c, good, &.{}, null);
    try expectReissued(&c, good, &.{.{ &hex("0420d7a86e"), &hex("0420d7a86f") }}, error.AttestationMismatch);
    try expectReissued(&c, good, &.{.{ &hex("f763640802"), &hex("f763640803") }}, error.BadAttestationCertificate);
    // The nonce is right, the key is another.
    const cert = firstCertificate(good);
    const own = cert[std.mem.find(u8, cert, &hex("03420004")).? + 4 ..][0..64];
    const other = (try keyPair(a, "", "attestation_ca_key")).public_key.toUncompressedSec1();
    try expectReissued(&c, good, &.{.{ own, other[1..] }}, error.AttestationMismatch);

    var u: Case = undefined;
    try u.init("fido-u2f.ES256");
    defer u.deinit();
    const b = u.arena.allocator();
    const u2f = try Object.read(b, u.registration.attestation_object);
    const leaf = firstCertificate(u2f);
    try expectObject(&u, u2f, null);
    try expectObject(&u, try u2f.with(b, "x5c", try certificateList(b, &.{ leaf, leaf })), error.BadAttestationStatement);
    var changed = u2f;
    changed.data = try b.dupe(u8, u2f.data);
    changed.data[60] ^= 1; // the credential ID
    u.registration.credential_id = null;
    try expectObject(&u, changed, error.BadAttestationSignature);
}

// Unoptimised cryptography is some fifty times slower; tools/mutate.py builds that way.
const damaged_rounds = if (@import("builtin").mode == std.builtin.OptimizeMode.Debug) 5 else 1500;

test "damaged input never gets through, and never panics" {
    const seed = 0x5eed;
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var it = vectors();
    while (it.next()) |v| {
        if (std.mem.find(u8, v.name, "12") != null or std.mem.find(u8, v.name, "448") != null or std.mem.find(u8, v.name, "RS") != null) continue;
        var c: Case = undefined;
        try c.init(v.name);
        defer c.deinit();
        const bound = std.mem.find(u8, v.name, "none") == null;
        const good = c.registration.attestation_object;
        const bytes = try c.arena.allocator().dupe(u8, good);
        c.registration.attestation_object = bytes;
        for (0..damaged_rounds) |_| {
            @memcpy(bytes, good);
            for (0..random.uintLessThan(usize, 3) + 1) |_| {
                const at = random.uintLessThan(usize, bytes.len);
                bytes[at] = switch (random.uintLessThan(u8, 4)) {
                    0 => 0xff,
                    1 => bytes[at] ^ @as(u8, 1) << random.int(u3),
                    2 => bytes[at] +% 1,
                    else => random.int(u8),
                };
            }
            const r = c.register() catch continue;
            // With "none", nothing guards the counter, the flags or the AAGUID.
            if (!bound) continue;
            // U2F's signature leaves out the flags, the counter and the AAGUID.
            if (r.format == .fido_u2f) {
                const data = std.mem.find(u8, good, "hauthData").? + 11;
                @memcpy(bytes[data + 32 ..][0..21], good[data + 32 ..][0..21]);
            }
            if (!std.mem.eql(u8, bytes, good)) {
                std.debug.print("{s} accepted, format {t}: {x}\n", .{ v.name, r.format, bytes });
                return error.TestUnexpectedResult;
            }
        }
        for (0..good.len) |n| {
            c.registration.attestation_object = good[0..n];
            try c.expectRegister(error.BadAttestationObject);
        }
    }
}
