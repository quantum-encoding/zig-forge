//! The client: which servers it believes, what it refuses, and both ends of this library
//! against each other.

const std = @import("std");
const tls = @import("zig_tls");
const tc = @import("test_client.zig");
const keys = @import("test_keys.zig");
const chains = @import("test_chains.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;

const now = 1_800_000_000; // 2027
const r_entropy = tls.system.entropy;

/// DER from the generated PEM.
fn der(a: std.mem.Allocator, pem: []const u8) ![]const u8 {
    var blocks = try tls.credentials.PemIterator.init(pem);
    return (try blocks.next()).?.decode(a);
}

const Rig = struct {
    arena: std.heap.ArenaAllocator,
    prng: tc.Prng,
    roots: tls.trust.Bundle = .empty,
    creds: [1]tls.Credential = undefined,
    server: tls.Config = undefined,
    client: tls.ClientConfig = undefined,

    /// A server with `leaf` below `issuers`, whose key is the P-256 test key unless given, and
    /// a client that trusts the test root and wants good.test.
    fn init(r: *Rig, leaf: []const u8, issuers: []const []const u8, key_pem: []const u8) !void {
        r.* = .{ .arena = .init(gpa), .prng = .init(5) };
        errdefer r.deinit();
        const a = r.arena.allocator();
        var chain: std.ArrayListUnmanaged([]const u8) = .empty;
        try chain.append(a, try der(a, leaf));
        for (issuers) |i| try chain.append(a, try der(a, i));
        r.creds[0] = .{ .chain = chain.items, .key = try tls.credentials.keyFromPem(a, key_pem) };
        r.server = .{ .entropy = r.prng.entropy(), .credentials = &r.creds };
        try tls.trust.addRootsFromPem(gpa, &r.roots, chains.root, now);
        r.client = .{ .entropy = r.prng.entropy(), .server_name = "good.test", .trust = .{ .roots = &r.roots }, .now = now };
    }

    fn good(r: *Rig) !void {
        return r.init(chains.good, &.{chains.intermediate}, keys.p256_pkcs8);
    }

    fn deinit(r: *Rig) void {
        r.roots.deinit(gpa);
        r.arena.deinit();
    }

    /// Connect the two in memory. The client's error comes first.
    fn connect(r: *Rig) !Pair {
        var p: Pair = .{ .server = try .init(gpa, &r.server, .{}), .client = undefined };
        errdefer p.server.deinit();
        p.client = try .init(gpa, &r.client, .{});
        errdefer p.client.deinit();
        try p.run();
        try expect(p.client.isHandshakeComplete() and p.server.isHandshakeComplete());
        return p;
    }

    fn result(r: *Rig) !void {
        var p = try r.connect();
        p.deinit();
    }
};

const Pair = struct {
    server: tls.Connection,
    client: tls.ClientConnection,
    /// What the server made of a client that gave up.
    server_error: ?anyerror = null,

    fn deinit(p: *Pair) void {
        p.client.deinit();
        p.server.deinit();
    }

    /// Carry bytes until neither side has more.
    fn run(p: *Pair) !void {
        while (true) {
            const up = p.client.pendingOutput();
            if (up.len != 0) {
                tc.sendTo(&p.server, up) catch |e| {
                    p.server_error = e;
                };
                p.client.outputSent(up.len);
            }
            if (p.client.failure) |e| return e;
            const down = p.server.pendingOutput();
            if (down.len == 0 and p.client.pendingOutput().len == 0) return;
            if (down.len != 0) {
                tc.sendTo(&p.client, down) catch {};
                p.server.outputSent(down.len);
            }
        }
    }
};

test "good chains with every kind of key" {
    const Case = struct { []const u8, []const u8, u16 };
    for ([_]Case{
        .{ chains.good, keys.p256_pkcs8, 0x0403 },
        .{ chains.good_ed25519, keys.ed25519, 0x0807 },
    }) |case| for ([_][]const u8{ "good.test", "GOOD.test", "any.wild.test", "192.0.2.1", "2001:db8::1" }) |name| {
        var r: Rig = undefined;
        try r.init(case[0], &.{chains.intermediate}, case[1]);
        defer r.deinit();
        r.client.server_name = name;
        var p = try r.connect();
        defer p.deinit();
        try expectEqual(case[2], p.client.hs.peer_scheme);
        // An address is checked against the certificate but never sent (RFC 6066 section 3).
        const is_address = name[0] == '1' or name[0] == '2';
        try expectEqual(is_address, p.server.hs.serverName() == null);
    };
    // Chains for keys our server does not sign with.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var roots: tls.trust.Bundle = .empty;
    defer roots.deinit(gpa);
    try tls.trust.addRootsFromPem(gpa, &roots, chains.root, now);
    for ([_][]const u8{ chains.good_rsa, chains.good_p384 }) |leaf| {
        const list = [_][]const u8{ try der(a, leaf), try der(a, chains.intermediate) };
        try tls.trust.verify(.{ .roots = &roots }, &list, "good.test", now);
        _ = try tls.trust.PublicKey.fromCertificate(list[0], 1024);
    }
    // RFC 9500's first RSA key has 1024 bits, which `min_rsa_bits` refuses by default.
    try expectError(error.UnsupportedCertificate, tls.trust.PublicKey.fromCertificate(try der(a, chains.good_rsa), (tls.ClientConfig{ .entropy = r_entropy, .server_name = "", .trust = .{ .roots = &roots }, .now = 0 }).min_rsa_bits));
}

test "bad chains, in the manner of badssl.com" {
    const mid = &[_][]const u8{chains.intermediate};
    const Case = struct { []const u8, []const []const u8, []const u8, tls.Error };
    const cases = [_]Case{
        .{ chains.good, mid, "wrong.test", error.CertificateNameMismatch },
        .{ chains.good, mid, "a.b.wild.test", error.CertificateNameMismatch },
        .{ chains.good, mid, "wild.test", error.CertificateNameMismatch },
        .{ chains.good, mid, "192.0.2.2", error.CertificateNameMismatch },
        .{ chains.expired, mid, "good.test", error.CertificateExpired },
        .{ chains.not_yet_valid, mid, "good.test", error.CertificateExpired },
        .{ chains.self_signed, &.{}, "good.test", error.UnknownCa },
        .{ chains.good, &.{}, "good.test", error.UnknownCa }, // the intermediate is missing
        .{ chains.good, &.{chains.other_root}, "good.test", error.UnknownCa }, // the wrong one is there
        .{ chains.from_not_a_ca, &.{chains.not_a_ca}, "good.test", error.BadCertificate },
        .{ chains.too_deep, &.{ chains.below_path_zero, chains.path_zero }, "good.test", error.BadCertificate },
        .{ chains.client_only, mid, "good.test", error.UnsupportedCertificate },
        .{ chains.no_signing, mid, "good.test", error.UnsupportedCertificate },
        .{ chains.critical_unknown, mid, "good.test", error.BadCertificate },
    };
    for (cases, 0..) |case, i| {
        var r: Rig = undefined;
        try r.init(case[0], case[1], keys.p256_pkcs8);
        defer r.deinit();
        r.client.server_name = case[2];
        expectError(case[3], r.result()) catch |e| {
            std.debug.print("case {d}\n", .{i});
            return e;
        };
    }

    // A root of the same key and another name; no roots at all; and a clock that is off.
    var r: Rig = undefined;
    try r.good();
    defer r.deinit();
    r.client.now = 1_000_000_000;
    try expectError(error.CertificateExpired, r.result());
    r.client.now = now;
    r.roots.deinit(gpa);
    r.roots = .empty;
    try expectError(error.UnknownCa, r.result());
    try tls.trust.addRootsFromPem(gpa, &r.roots, chains.other_root, now);
    try expectError(error.UnknownCa, r.result());
    // The alert that names the reason reaches the server.
    var p: Pair = .{ .server = try .init(gpa, &r.server, .{}), .client = try .init(gpa, &r.client, .{}) };
    defer p.deinit();
    try expectError(error.UnknownCa, p.run());
    try expectEqual(error.PeerAlert, p.server_error.?);
    try expectEqual(tls.AlertDescription.unknown_ca, p.server.peerAlert().?);
}

test "chains: names, algorithms, constraints and the way to a root" {
    const later = 1_900_000_000; // 2030, after `old_root`
    const Case = struct {
        leaf: []const u8,
        others: []const []const u8 = &.{},
        root: []const u8 = chains.root,
        name: []const u8 = "good.test",
        now: i64 = now,
        want: ?anyerror = null,
    };
    const mid = &[_][]const u8{chains.intermediate};
    const limited = &[_][]const u8{chains.limited};
    const cases = [_]Case{
        // RFC 9525 section 6: no common name, and an address is not a DNS name.
        .{ .leaf = chains.cn_only, .others = mid, .want = error.CertificateNameMismatch },
        .{ .leaf = chains.address_as_dns, .others = mid, .name = "192.0.2.1", .want = error.CertificateNameMismatch },
        .{ .leaf = chains.good, .others = mid, .name = "good.test." },
        .{ .leaf = chains.sha1, .want = error.BadCertificate }, // std does not know ECDSA with SHA-1
        .{ .leaf = chains.sha224, .want = error.UnsupportedCertificate },
        .{ .leaf = chains.from_small_ca, .others = &.{chains.small_ca}, .want = error.UnsupportedCertificate },
        // The root's own dates and path length.
        .{ .leaf = chains.from_old_root, .root = chains.old_root },
        .{ .leaf = chains.from_old_root, .root = chains.old_root, .now = later, .want = error.CertificateExpired },
        .{ .leaf = chains.from_new_root, .root = chains.new_root, .want = error.CertificateExpired },
        .{ .leaf = chains.too_deep_for_root, .others = &.{chains.below_zero_root}, .root = chains.zero_root, .want = error.BadCertificate },
        // RFC 5280 section 4.2.1.10.
        .{ .leaf = chains.limited_inside, .others = limited },
        .{ .leaf = chains.limited_outside, .others = limited, .want = error.BadCertificate },
        .{ .leaf = chains.limited_excluded, .others = limited, .want = error.BadCertificate },
        .{ .leaf = chains.limited_wildcard, .others = limited, .want = error.BadCertificate },
        .{ .leaf = chains.limited_address, .others = limited, .want = error.BadCertificate },
        .{ .leaf = chains.limited_email, .others = limited, .want = error.UnsupportedCertificate },
        .{ .leaf = chains.below_next, .others = &.{ chains.limited_next, chains.limited } },
        .{ .leaf = chains.limited_named_so, .others = limited, .want = error.BadCertificate },
        .{ .leaf = chains.from_clients_ca, .others = &.{chains.clients_ca}, .want = error.UnsupportedCertificate },
        .{ .leaf = chains.outside_root, .root = chains.limited_root, .want = error.BadCertificate },
        .{ .leaf = chains.leaf_with_constraints, .others = mid, .want = error.BadCertificate },
        // RFC 8446 section 4.4.2: any order, and some that lead nowhere.
        .{ .leaf = chains.good, .others = &.{ chains.other_root, chains.not_a_ca, chains.loop, chains.intermediate } },
        // Nine that each could have issued the other eight.
        .{ .leaf = chains.from_loop, .others = &@as([9][]const u8, @splat(chains.loop)), .want = error.BadCertificate },
        .{ .leaf = chains.good, .others = &@as([10][]const u8, @splat(chains.intermediate)), .want = error.BadCertificate },
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var failed = false;
    for (cases, 0..) |case, i| {
        var roots: tls.trust.Bundle = .empty;
        try tls.trust.addRootsFromPem(a, &roots, case.root, now);
        const chain = try a.alloc([]const u8, 1 + case.others.len);
        chain[0] = try der(a, case.leaf);
        for (chain[1..], case.others) |*c, pem| c.* = try der(a, pem);
        const got: ?anyerror = if (tls.trust.verify(.{ .roots = &roots }, chain, case.name, case.now)) |_| null else |e| e;
        // Not `got != case.want`: Zig 0.17.0's x86_64 backend gets that wrong for `?anyerror`.
        const same = if (got) |g| (if (case.want) |w| g == w else false) else case.want == null;
        if (!same) {
            failed = true;
            std.debug.print("case {d}: {?t}, not {?t}\n", .{ i, got, case.want });
        }
    }
    try expect(!failed);
    var roots: tls.trust.Bundle = .empty;
    try expectError(error.UnknownCa, tls.trust.verify(.{ .roots = &roots }, &.{}, "good.test", now));
    try expectError(error.UnknownCa, tls.trust.verifyChain(&roots, &.{}, now));
}

test "a certificate is one DER element with each extension once and one algorithm" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try a.dupe(u8, try der(a, chains.good));
    _ = try tls.trust.PublicKey.fromCertificate(good, 2048);
    try expectError(error.BadCertificate, tls.trust.PublicKey.fromCertificate(try std.mem.concat(a, u8, &.{ good, "\x00" }), 2048));
    // extKeyUsage becomes a second keyUsage; then the outer algorithm another than the inner.
    const eku = std.mem.indexOf(u8, good, "\x55\x1d\x25").?;
    good[eku + 2] = 0x0f;
    try expectError(error.BadCertificate, tls.trust.PublicKey.fromCertificate(good, 2048));
    good[eku + 2] = 0x25;
    const rsa = try a.dupe(u8, try der(a, chains.from_small_ca));
    _ = try tls.trust.PublicKey.fromCertificate(rsa, 2048);
    const sha256_rsa = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0b";
    rsa[std.mem.lastIndexOf(u8, rsa, sha256_rsa).? + sha256_rsa.len - 1] = 0x0c;
    try expectError(error.BadCertificate, tls.trust.PublicKey.fromCertificate(rsa, 2048));
}

test "a name with the root's dot is sent and matched without it" {
    var r: Rig = undefined;
    try r.good();
    defer r.deinit();
    r.client.server_name = "good.test.";
    var p = try r.connect();
    defer p.deinit();
    try std.testing.expectEqualStrings("good.test", p.server.hs.serverName().?);
}

test "close_notify is the last thing sent, and a steady writer still answers key updates" {
    var r: Rig = undefined;
    try r.good();
    defer r.deinit();
    var p = try r.connect();
    defer p.deinit();
    // The client never empties its output, yet two requests in turn get two answers.
    for (0..2) |_| {
        try p.server.updateKeys(true);
        const ask = p.server.pendingOutput();
        const before = p.client.pendingOutput().len;
        try tc.sendTo(&p.client, ask);
        p.server.outputSent(ask.len);
        const answered = p.client.pendingOutput().len;
        try expect(answered > before);
        _ = try p.client.write("more");
        try tc.sendTo(&p.server, p.client.pendingOutput()[0..answered]);
        p.client.outputSent(answered);
        try expect(p.client.pendingOutput().len != 0);
    }
    try p.server.updateKeys(true);
    p.client.close();
    const last = p.client.pendingOutput().len;
    try tc.sendTo(&p.client, p.server.pendingOutput());
    try expectEqual(last, p.client.pendingOutput().len);
}

test "a client configuration that cannot work is an error from Stream.handshake" {
    var r: Rig = undefined;
    try r.good();
    defer r.deinit();
    r.client.server_name = "";
    const Nowhere = struct {
        pub fn recv(_: *@This(), _: []u8) !usize {
            return 0;
        }
        pub fn sendAll(_: *@This(), _: []const u8) !void {}
    };
    var c: tls.ClientConnection = try .init(gpa, &r.client, .{});
    defer c.deinit();
    var nowhere: Nowhere = .{};
    try expectError(error.InternalError, tls.ClientStream(Nowhere).init(&c, &nowhere).handshake(null));
}

test "a key checks its own schemes only, and signatures of the right length" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const Key = tls.trust.PublicKey;
    const Case = struct { []const u8, []const u16 };
    for ([_]Case{
        .{ chains.good, &.{0x0403} },
        .{ chains.good_p384, &.{0x0503} },
        .{ chains.good_ed25519, &.{0x0807} },
        .{ chains.good_rsa, &.{ 0x0804, 0x0805, 0x0806 } },
    }) |case| {
        const key = try Key.fromCertificate(try der(a, case[0]), 1024); // RFC 9500's RSA key
        for (tls.trust.accepted_schemes ++ [_]u16{ 0x0203, 0x0603, 0x0808, 0x0809, 0 }) |scheme| {
            const fits = std.mem.indexOfScalar(u16, case[1], scheme) != null;
            for ([_]usize{ 0, 63, 64, 65, 127, 128, 129 }) |len| {
                const sig: [129]u8 = @splat(0);
                try expectError(if (fits) error.DecryptError else error.IllegalParameter, key.verifySignature(scheme, sig[0..len], &.{"x"}));
            }
        }
    }

    const signer = try tls.credentials.keyFromPem(gpa, keys.ed25519);
    var out: [tls.credentials.max_signature_len]u8 = @splat(0);
    _ = try signer.sign("both parts", @splat(0), &out);
    const cert = try a.dupe(u8, try der(a, chains.good_ed25519));
    const key = try Key.fromCertificate(cert, 2048);
    try key.verifySignature(0x0807, out[0..64], &.{ "both ", "parts" });
    try expectError(error.DecryptError, key.verifySignature(0x0807, out[0..65], &.{ "both ", "parts" }));

    // Two octets of the key become a field of their own behind it.
    const at = std.mem.indexOf(u8, cert, "\x03\x21\x00").?;
    cert[at + 1] = 0x1f;
    cert[at + 33 ..][0..2].* = .{ 5, 0 };
    try expectError(error.BadCertificate, Key.fromCertificate(cert, 2048));
}

test "a certificate without its key is worth nothing" {
    var r: Rig = undefined;
    // The right chain, signed for with another P-256 key.
    try r.good();
    defer r.deinit();
    const P256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    r.creds[0].key = .{ .ecdsa_p256 = try P256.KeyPair.generateDeterministic(@splat(9)) };
    try expectError(error.DecryptError, r.result());
    // The same through a custom policy that accepts any chain: the signature still counts.
    r.client.trust = .{ .custom = .{ .verifyFn = acceptAny } };
    try expectError(error.DecryptError, r.result());
    r.creds[0].key = try tls.credentials.keyFromPem(gpa, keys.p256_pkcs8);
    try r.result();
    // A key of another kind than the certificate's.
    r.creds[0].key = try tls.credentials.keyFromPem(gpa, keys.ed25519);
    try expectError(error.IllegalParameter, r.result());
    r.client.trust = .{ .custom = .{ .verifyFn = acceptNone } };
    try expectError(error.BadCertificate, r.result());
}

fn acceptAny(_: ?*anyopaque, chain: []const []const u8, name: []const u8, at: i64) tls.trust.Error!void {
    if (chain.len != 2 or !std.mem.eql(u8, name, "good.test") or at != now) return error.UnknownCa;
}

fn acceptNone(_: ?*anyopaque, _: []const []const u8, _: []const u8, _: i64) tls.trust.Error!void {
    return error.BadCertificate;
}

test "ALPN is offered, and an answer is required" {
    var r: Rig = undefined;
    try r.good();
    defer r.deinit();
    r.client.alpn = &.{"ntske/1"};
    try expectError(error.NoApplicationProtocol, r.result()); // the server does not do ALPN
    r.client.require_alpn = false;
    {
        var p = try r.connect();
        defer p.deinit();
        try expect(p.client.hs.alpn() == null);
    }
    r.client.require_alpn = true;
    r.server.alpn = &.{ "h2", "ntske/1" };
    var p = try r.connect();
    defer p.deinit();
    try expectEqualStrings("ntske/1", p.client.hs.alpn().?);
    try expectEqualStrings("ntske/1", p.server.hs.alpn().?);
}

test "every suite and group, with and without a retry; exporters and data agree" {
    var r: Rig = undefined;
    try r.good();
    defer r.deinit();
    const all = [_]tls.NamedGroup{ .x25519, .secp256r1, .secp384r1 };
    for ([_]tls.CipherSuite{ .aes_128_gcm_sha256, .aes_256_gcm_sha384, .chacha20_poly1305_sha256 }) |suite| for (&all, 0..) |group, i| {
        r.server.cipher_suites = &.{suite};
        r.server.groups = all[i..][0..1];
        var p = try r.connect();
        defer p.deinit();
        try expectEqual(group, p.client.hs.group);
        try expectEqual(i != 0, p.client.hs.retried);
        var ours: [40]u8 = undefined;
        var theirs: [40]u8 = undefined;
        try p.client.hs.exportKeyingMaterial("EXPORTER-test", "ctx", &ours);
        try p.server.hs.exportKeyingMaterial("EXPORTER-test", "ctx", &theirs);
        try std.testing.expectEqualSlices(u8, &theirs, &ours);

        var buf: [32]u8 = undefined;
        try p.client.updateKeys(true);
        _ = try p.client.write("from the client");
        try p.run();
        try expectEqualStrings("from the client", buf[0..try p.server.read(&buf)]);
        try p.server.updateKeys(true);
        _ = try p.server.write("from the server");
        try p.run();
        try expectEqualStrings("from the server", buf[0..try p.client.read(&buf)]);
        try p.run();
        p.client.close();
        try p.run();
        try expect(p.server.peerClosed());
        p.server.close();
        try p.run();
        try expect(p.client.peerClosed());
    };
}

/// The server's half, with its messages in the clear for a test to alter.
const Script = struct {
    r: Rig = undefined,
    hs: tls.Handshake = undefined,
    c: tls.ClientHandshake = undefined,
    hello: []const u8 = "",
    flight: []const u8 = "",

    fn init(s: *Script, options: tls.ClientOptions) !void {
        try s.r.good();
        errdefer s.r.deinit();
        s.r.server.alpn = &.{"h3"};
        s.r.client.alpn = &.{"h3"};
        s.r.client.groups = &.{ .x25519, .secp256r1 };
        s.hs = .init(gpa, &s.r.server, .{ .transport = if (options.transport == .quic) .{ .quic = .{ .transport_parameters = "theirs" } } else .tls });
        errdefer s.hs.deinit();
        s.c = .init(gpa, &s.r.client, options);
        errdefer s.c.deinit();
        const a = s.r.arena.allocator();
        try s.c.start();
        try s.hs.feed(.initial, s.c.nextEvent().?.write.bytes);
        while (s.hs.nextEvent()) |ev| switch (ev) {
            .write => |w| if (w.level == .initial) {
                s.hello = try a.dupe(u8, w.bytes);
            } else {
                s.flight = try a.dupe(u8, w.bytes);
            },
            else => {},
        };
    }

    fn deinit(s: *Script) void {
        s.c.deinit();
        s.hs.deinit();
        s.r.deinit();
    }

    fn drain(s: *Script) void {
        while (s.c.nextEvent()) |_| {}
    }

    /// The nth message of the encrypted flight.
    fn message(s: *Script, n: usize) []const u8 {
        var at: usize = 0;
        for (0..n) |_| at += 4 + std.mem.readInt(u24, s.flight[at + 1 ..][0..3], .big);
        return s.flight[at..][0 .. 4 + std.mem.readInt(u24, s.flight[at + 1 ..][0..3], .big)];
    }
};

const Hello = struct {
    legacy: u16 = 0x0303,
    random: [32]u8 = @splat(1),
    session: []const u8 = "",
    suite: u16 = 0x1301,
    compression: u8 = 0,
    exts: []const tls.Extension,
};

/// A ServerHello built from parts.
fn serverHello(a: std.mem.Allocator, h: Hello) ![]u8 {
    var e: tc.List = .empty;
    for (h.exts) |x| {
        try e.appendSlice(a, &tc.be(x.type));
        try e.appendSlice(a, &tc.be(@intCast(x.data.len)));
        try e.appendSlice(a, x.data);
    }
    return tc.message(a, 2, try std.mem.concat(a, u8, &.{
        &tc.be(h.legacy), &h.random, &.{@intCast(h.session.len)}, h.session, &tc.be(h.suite), &.{h.compression}, &tc.be(@intCast(e.items.len)), e.items,
    }));
}

test "ServerHello: what is refused, and how" {
    const v13: tls.Extension = .{ .type = 43, .data = &.{ 3, 4 } };
    const v12: tls.Extension = .{ .type = 43, .data = &.{ 3, 3 } };
    const share: tls.Extension = .{ .type = 51, .data = &([_]u8{ 0, 0x1d, 0, 32 } ++ @as([32]u8, @splat(9))) };
    const zero: tls.Extension = .{ .type = 51, .data = &([_]u8{ 0, 0x1d, 0, 32 } ++ @as([32]u8, @splat(0))) };
    const p256: tls.Extension = .{ .type = 51, .data = &([_]u8{ 0, 0x17, 0, 32 } ++ @as([32]u8, @splat(9))) };
    const retry = tls.messages.hello_retry_random;
    const Case = struct { Hello, tls.Error };
    const cases = [_]Case{
        .{ .{ .exts = &.{share} }, error.ProtocolVersion }, // TLS 1.2 or older
        .{ .{ .exts = &.{ v12, share } }, error.IllegalParameter },
        .{ .{ .legacy = 0x0302, .exts = &.{ v13, share } }, error.IllegalParameter },
        .{ .{ .session = "x", .exts = &.{ v13, share } }, error.IllegalParameter },
        .{ .{ .suite = 0x1304, .exts = &.{ v13, share } }, error.IllegalParameter },
        .{ .{ .compression = 1, .exts = &.{ v13, share } }, error.IllegalParameter },
        .{ .{ .exts = &.{v13} }, error.MissingExtension },
        .{ .{ .exts = &.{ v13, p256 } }, error.IllegalParameter }, // no share was sent for it
        .{ .{ .exts = &.{ v13, zero } }, error.IllegalParameter },
        .{ .{ .exts = &.{ v13, v13, share } }, error.IllegalParameter },
        .{ .{ .exts = &.{ v13, share, .{ .type = 41, .data = &.{ 0, 0 } } } }, error.UnsupportedExtension }, // no PSK was offered
        .{ .{ .exts = &.{ v13, share, .{ .type = 44, .data = &.{ 0, 1, 1 } } } }, error.UnsupportedExtension },
        .{ .{ .random = retry, .exts = &.{v13} }, error.IllegalParameter }, // asks for nothing new
        .{ .{ .random = retry, .exts = &.{ v13, .{ .type = 51, .data = &.{ 0, 0x1d } } } }, error.IllegalParameter },
        .{ .{ .random = retry, .exts = &.{ v13, .{ .type = 51, .data = &.{ 0, 0x19 } } } }, error.IllegalParameter },
        .{ .{ .random = retry, .exts = &.{ v13, .{ .type = 44, .data = &.{ 0, 0 } } } }, error.DecodeError },
    };
    for (cases, 0..) |case, i| {
        var s: Script = .{};
        try s.init(.{ .middlebox_compat = false });
        defer s.deinit();
        const msg = try serverHello(s.r.arena.allocator(), case[0]);
        expectError(case[1], s.c.feed(.initial, msg)) catch |e| {
            std.debug.print("case {d}\n", .{i});
            return e;
        };
        try expectEqual(tls.alertFor(case[1]), s.c.alert().?);
        try expect(s.c.nextEvent() == null);
        try expect(std.mem.allEqual(u8, &s.c.key.?.secret, 0));
        try expectError(error.UnexpectedMessage, s.c.feed(.initial, msg)); // it stays dead
        try expectError(error.UnexpectedMessage, s.c.feed(.application, ""));
        try expectEqual(tls.alertFor(case[1]), s.c.alert().?);
    }

    // One retry is all there is, and the suite must stay.
    var s: Script = .{};
    try s.init(.{ .middlebox_compat = false });
    defer s.deinit();
    const a = s.r.arena.allocator();
    const again = try serverHello(a, .{ .random = retry, .exts = &.{ v13, .{ .type = 51, .data = &.{ 0, 0x17 } } } });
    try s.c.feed(.initial, again);
    s.drain();
    try expectError(error.UnexpectedMessage, s.c.feed(.initial, again));
    var t: Script = .{};
    try t.init(.{ .middlebox_compat = false });
    defer t.deinit();
    try t.c.feed(.initial, again);
    t.drain();
    const point: tls.Extension = .{ .type = 51, .data = &([_]u8{ 0, 0x17, 0, 65 } ++ std.crypto.ecc.P256.basePoint.toUncompressedSec1()) };
    try expectError(error.IllegalParameter, t.c.feed(.initial, try serverHello(a, .{ .suite = 0x1303, .exts = &.{ v13, point } })));
}

test "the encrypted flight: order, extensions, and every altered byte" {
    const a_ext = struct {
        fn ee(a: std.mem.Allocator, body: []const u8) ![]u8 {
            return tc.message(a, 8, try std.mem.concat(a, u8, &.{ &tc.be(@intCast(body.len)), body }));
        }
    }.ee;
    const Case = struct { []const u8, tls.Error };
    const cases = [_]Case{
        .{ "", error.NoApplicationProtocol },
        .{ "\x00\x10\x00\x05\x00\x03\x02h2", error.IllegalParameter }, // not offered
        .{ "\x00\x10\x00\x08\x00\x06\x02h3\x02h3", error.DecodeError }, // two answers
        .{ "\x00\x10\x00\x03\x00\x01\x00", error.DecodeError }, // an empty one
        .{ "\x00\x33\x00\x00", error.IllegalParameter }, // key_share does not belong here
        .{ "\x00\x2a\x00\x00", error.UnsupportedExtension }, // early_data was not offered
        .{ "\x00\x39\x00\x00", error.UnsupportedExtension }, // QUIC's, over TLS
        .{ "\x00\x00\x00\x01x", error.DecodeError },
        // supported_groups may come, but as a list of whole groups.
        .{ "\x00\x0a\x00\x02\x00\x00", error.DecodeError },
        .{ "\x00\x0a\x00\x03\x00\x01x", error.DecodeError },
        .{ "\x00\x0a\x00\x04\x00\x02\x00\x1d", error.NoApplicationProtocol },
    };
    for (cases, 0..) |case, i| {
        var s: Script = .{};
        try s.init(.{});
        defer s.deinit();
        try s.c.feed(.initial, s.hello);
        s.drain();
        expectError(case[1], s.c.feed(.handshake, try a_ext(s.r.arena.allocator(), case[0]))) catch |e| {
            std.debug.print("case {d}\n", .{i});
            return e;
        };
    }

    // Certificate messages (RFC 8446 section 4.4.2).
    const entry = "\x00\x00\x01x\x00\x00";
    const lists = [_]Case{
        .{ "\x01\x07\x00\x00\x06" ++ entry, error.IllegalParameter }, // a request's context
        .{ "\x00\x00\x00\x00", error.DecodeError }, // no certificate
        .{ "\x00\x00\x00\x05\x00\x00\x00\x00\x00", error.DecodeError }, // an empty one
        .{ "\x00\x00\x00\x0a\x00\x00\x01x\x00\x04\x00\x05\x00\x00", error.UnsupportedExtension }, // stapled, not asked for
        .{ "\x00\x00\x00\x06" ++ entry, error.BadCertificate },
        .{ "\x00\x00\x00\x42" ++ entry ++ entry ++ entry ++ entry ++ entry ++ entry ++ entry ++ entry ++ entry ++ entry ++ entry, error.BadCertificate },
    };
    for (lists, 0..) |case, i| {
        var s: Script = .{};
        try s.init(.{});
        defer s.deinit();
        try s.c.feed(.initial, s.hello);
        s.drain();
        try s.c.feed(.handshake, s.message(0));
        expectError(case[1], s.c.feed(.handshake, try tc.message(s.r.arena.allocator(), 11, case[0]))) catch |e| {
            std.debug.print("certificate case {d}\n", .{i});
            return e;
        };
    }

    // A Finished that is wrong, or of another hash's length.
    for ([_]struct { usize, tls.Error }{ .{ 0, error.DecryptError }, .{ 1, error.DecodeError } }) |case| {
        var s: Script = .{};
        try s.init(.{});
        defer s.deinit();
        try s.c.feed(.initial, s.hello);
        s.drain();
        for (0..3) |n| try s.c.feed(.handshake, s.message(n));
        const zeros: [48]u8 = @splat(0);
        const len = s.c.suite.hash().len() - case[0];
        try expectError(case[1], s.c.feed(.handshake, try tc.message(s.r.arena.allocator(), 20, zeros[0..len])));
        try expect(!s.c.isComplete());
    }

    // Answers to what this client did not ask: an address is not sent, nor an empty ALPN list.
    for ([_][]const u8{ "\x00\x00\x00\x00", "\x00\x10\x00\x05\x00\x03\x02h3" }, 0..) |body, i| for ([_]bool{ true, false }) |asked| {
        var s: Script = .{};
        try s.init(.{});
        defer s.deinit();
        try s.c.feed(.initial, s.hello);
        s.drain();
        s.r.client.require_alpn = false;
        if (!asked) if (i == 0) {
            s.r.client.server_name = "192.0.2.1";
        } else {
            s.r.client.alpn = &.{};
        };
        const result = s.c.feed(.handshake, try a_ext(s.r.arena.allocator(), body));
        if (asked) try result else try expectError(error.UnsupportedExtension, result);
    };

    // Skipping or repeating a message. 0 EncryptedExtensions, 1 Certificate, 2 CertificateVerify, 3 Finished.
    for ([_][]const usize{ &.{1}, &.{ 0, 2 }, &.{ 0, 3 }, &.{ 0, 1, 3 }, &.{ 0, 0 }, &.{ 0, 1, 1 }, &.{ 0, 1, 2, 2 } }) |order| {
        var s: Script = .{};
        try s.init(.{});
        defer s.deinit();
        try s.c.feed(.initial, s.hello);
        s.drain();
        const result = for (order) |n| {
            s.c.feed(.handshake, s.message(n)) catch |e| break e;
        } else {};
        try expectError(error.UnexpectedMessage, result);
    }

    // No single changed byte gets through.
    var s: Script = .{};
    try s.init(.{});
    const len = s.flight.len;
    s.deinit();
    const stride: usize = if (@import("builtin").mode == std.builtin.OptimizeMode.Debug) 37 else 1;
    var at: usize = 0;
    while (at < len) : (at += stride) {
        var x: Script = .{};
        try x.init(.{});
        defer x.deinit();
        try x.c.feed(.initial, x.hello);
        x.drain();
        const copy = try x.r.arena.allocator().dupe(u8, x.flight);
        copy[at] ^= 0x04;
        if (x.c.feed(.handshake, copy)) |_| {
            // A longer length field only leaves the client waiting.
            try expect(!x.c.isComplete());
        } else |_| {}
    }
}

test "a client certificate request is answered with an empty one" {
    // Messages by hand, since this library's server never asks.
    var s: Script = .{};
    try s.init(.{});
    defer s.deinit();
    const ks = tls.key_schedule;
    try s.c.feed(.initial, s.hello);
    s.drain();
    const a = s.r.arena.allocator();
    try s.c.feed(.handshake, s.message(0));
    const request = [_]u8{ 13, 0, 0, 11, 0, 0, 8, 0, 13, 0, 4, 0, 2, 4, 3 };
    try s.c.feed(.handshake, &request);
    try s.c.feed(.handshake, s.message(1));
    const th = s.c.transcript.peek();
    var sig: [tls.credentials.max_signature_len]u8 = undefined;
    const spaces: [64]u8 = @splat(' ');
    const signed = try s.r.creds[0].key.sign(try std.mem.concat(a, u8, &.{ &spaces, "TLS 1.3, server CertificateVerify\x00", th.slice() }), @splat(0), &sig);
    try s.c.feed(.handshake, try tc.message(a, 15, try std.mem.concat(a, u8, &.{ &tc.be(0x0403), &tc.be(@intCast(signed.len)), signed })));
    const fin = ks.finishedMac(s.c.suite.hash(), s.c.server_hs.slice(), s.c.transcript.peek().slice());
    try s.c.feed(.handshake, try tc.message(a, 20, fin.slice()));
    try expect(s.c.isComplete());
    try expect(std.mem.startsWith(u8, s.c.nextEvent().?.write.bytes, &.{ 11, 0, 0, 4, 0, 0, 0, 0, 20 }));

    const Case = struct { []const u8, tls.Error };
    for ([_]Case{
        .{ &.{ 13, 0, 0, 3, 0, 0, 0 }, error.MissingExtension }, // no signature_algorithms (RFC 8446 section 4.3.2)
        .{ &.{ 13, 0, 0, 4, 1, 7, 0, 0 }, error.IllegalParameter }, // a context, during the handshake
        .{ &.{ 13, 0, 0, 9, 0, 0, 6, 0, 13, 0, 2, 0, 0 }, error.DecodeError }, // no scheme
        .{ &.{ 13, 0, 0, 10, 0, 0, 7, 0, 13, 0, 3, 0, 1, 4 }, error.DecodeError }, // half a scheme
    }) |case| {
        var t: Script = .{};
        try t.init(.{});
        defer t.deinit();
        try t.c.feed(.initial, t.hello);
        t.drain();
        try t.c.feed(.handshake, t.message(0));
        try expectError(case[1], t.c.feed(.handshake, case[0]));
    }
}

test "QUIC mode as the client" {
    var s: Script = .{};
    try s.init(.{ .transport = .{ .quic = "ours" } });
    defer s.deinit();
    var early: Script = .{};
    try early.init(.{ .transport = .{ .quic = "ours" } });
    defer early.deinit();
    // A whole ServerHello, but in another level's stream.
    try expectError(error.UnexpectedMessage, early.c.feed(.handshake, early.hello));
    try expectEqualStrings("ours", s.hs.peer_params.?);
    try expectEqual(0, s.c.session_id_len);
    try s.c.feed(.initial, s.hello);
    s.drain();
    try s.c.feed(.handshake, s.flight);
    try expectEqualStrings("theirs", s.c.nextEvent().?.peer_transport_parameters);
    try expectEqual(tls.Level.handshake, s.c.nextEvent().?.write.level);
    try expectEqual(tls.Side.server, s.c.nextEvent().?.secret.side);
    try expectEqual(tls.Side.client, s.c.nextEvent().?.secret.side);
    try expect(s.c.nextEvent().? == .complete);
    try expectError(error.UnexpectedMessage, s.c.feed(.application, &.{ 24, 0, 0, 1, 0 }));

    // A server that answers ALPN but sends no transport parameters (RFC 9001 section 8.2).
    var t: Script = .{};
    try t.init(.{ .transport = .{ .quic = "ours" } });
    defer t.deinit();
    try t.c.feed(.initial, t.hello);
    t.drain();
    try expectError(error.MissingExtension, t.c.feed(.handshake, "\x08\x00\x00\x0b\x00\x09\x00\x10\x00\x05\x00\x03\x02h3"));

    var r: Rig = undefined;
    try r.good();
    defer r.deinit();
    var c = tls.ClientHandshake.init(gpa, &r.client, .{ .transport = .{ .quic = "" } });
    defer c.deinit();
    try expectError(error.InternalError, c.start()); // no ALPN
}

/// `n` empty extensions of types 100, 101, …
fn numbered(comptime n: usize) [4 * n]u8 {
    var out: [4 * n]u8 = @splat(0);
    for (0..n) |i| out[4 * i + 1] = 100 + @as(u8, @intCast(i));
    return out;
}

test "bounds and settings of the client" {
    var r: Rig = undefined;
    try r.good();
    defer r.deinit();
    var c: tls.ClientConnection = try .init(gpa, &r.client, .{});
    defer c.deinit();
    var out: [16]u8 = undefined;
    try expectError(error.NotComplete, c.hs.exportKeyingMaterial("EXPORTER-x", "", &out));
    r.client.max_message_len = 300; // the certificates are longer
    try expectError(error.DecodeError, r.result());
    r.client.max_message_len = 64 * 1024;
    r.client.alpn = &.{""};
    try expectError(error.InternalError, r.result());
}

test "tickets are read past, malformed ones refused, and other messages too" {
    const Case = struct { []const u8, ?tls.Error };
    for ([_]Case{
        .{ &.{ 4, 0, 0, 14, 0, 0, 0, 9, 1, 2, 3, 4, 0, 0, 1, 7, 0, 0 }, null },
        .{ &.{ 4, 0, 0, 13, 0, 0, 0, 9, 1, 2, 3, 4, 0, 0, 0, 0, 0 }, error.DecodeError },
        // Sixteen extensions are remembered to find a second of one type; one more is too many.
        .{ &([_]u8{ 4, 0, 0, 78, 0, 0, 0, 9, 1, 2, 3, 4, 0, 0, 1, 7, 0, 64 } ++ numbered(16)), null },
        .{ &([_]u8{ 4, 0, 0, 82, 0, 0, 0, 9, 1, 2, 3, 4, 0, 0, 1, 7, 0, 68 } ++ numbered(17)), error.DecodeError },
        .{ &.{ 11, 0, 0, 1, 0 }, error.UnexpectedMessage },
        .{ &.{ 13, 0, 0, 1, 0 }, error.UnexpectedMessage },
        .{ &.{ 24, 0, 0, 1, 2 }, error.IllegalParameter },
        .{ &.{ 24, 0, 0, 0 }, error.DecodeError },
        .{ &.{ 24, 0, 0, 2, 0, 0 }, error.DecodeError },
        .{ &.{ 0, 0, 0, 0 }, error.UnexpectedMessage }, // HelloRequest
        // A good KeyUpdate, but a good ticket behind it under the old keys (RFC 8446 section 5.1).
        .{ &.{ 24, 0, 0, 1, 0 }, null },
        .{ &.{ 24, 0, 0, 1, 0, 4, 0, 0, 14, 0, 0, 0, 9, 1, 2, 3, 4, 0, 0, 1, 7, 0, 0 }, error.UnexpectedMessage },
    }) |case| {
        var r: Rig = undefined;
        try r.good();
        defer r.deinit();
        var p = try r.connect();
        defer p.deinit();
        const h = &p.client.hs;
        const result = h.feed(.application, case[0]);
        if (case[1]) |want| try expectError(want, result) else try result;
    }
}

test "every allocation failure in a client is an error, not a leak or a crash" {
    var r: Rig = undefined;
    try r.good();
    defer r.deinit();
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn f(a: std.mem.Allocator, rig: *Rig) !void {
            var client = try tls.ClientConnection.init(a, &rig.client, .{});
            defer client.deinit();
            var p: Pair = .{ .server = try .init(gpa, &rig.server, .{}), .client = client };
            defer p.server.deinit();
            defer client = p.client;
            p.run() catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else e;
        }
    }.f, .{&r});
}
