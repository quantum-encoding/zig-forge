//! What must be refused, and with which alert. The rule each case checks is named beside it;
//! BoGo (tools/bogo.sh) covers many of the same rules from outside.

const std = @import("std");
const tls = @import("zig_tls");
const tc = @import("test_client.zig");
const keys = @import("test_keys.zig");
const expectError = std.testing.expectError;
const expect = std.testing.expect;

const Server = struct {
    prng: tc.Prng = .init(1),
    creds: [2]tls.Credential,
    config: tls.Config,

    fn init(s: *Server) !void {
        const gpa = std.testing.allocator;
        s.prng = .init(1);
        s.creds[0] = try .fromPem(gpa, keys.ed25519_cert, keys.ed25519);
        errdefer s.creds[0].deinit(gpa);
        s.creds[1] = try .fromPem(gpa, keys.p256_cert, keys.p256_pkcs8);
        s.config = .{ .entropy = s.prng.entropy(), .credentials = &s.creds };
    }

    fn deinit(s: *Server) void {
        for (&s.creds) |*c| c.deinit(std.testing.allocator);
    }
};

fn refuse(server: *Server, options: tls.HandshakeOptions, hello: tc.Hello, want: tls.Error) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var c: tc.Client = .{ .a = arena.allocator() };
    var hs = tls.Handshake.init(std.testing.allocator, &server.config, options);
    defer hs.deinit();
    try expectError(want, hs.feed(.initial, try c.hello(hello)));
    try std.testing.expectEqual(tls.alertFor(want), hs.alert().?);
    try expect(hs.nextEvent() == null); // nothing half-done is sent
}

test "ClientHello: what is refused, and how" {
    var s: Server = undefined;
    try s.init();
    defer s.deinit();
    const Case = struct { tc.Hello, tls.Error };
    const cases = [_]Case{
        // RFC 8446 section 4.2.1: no supported_versions, or none that is 1.3, is an older client.
        .{ .{ .versions = null }, error.ProtocolVersion },
        .{ .{ .versions = &.{ 2, 0x03, 0x03 } }, error.ProtocolVersion },
        .{ .{ .versions = &.{ 3, 0x03, 0x04, 0x03 } }, error.DecodeError },
        .{ .{ .versions = &.{0} }, error.DecodeError },
        .{ .{ .versions = &.{ 2, 0x03, 0x04, 0 } }, error.DecodeError }, // a byte after the list
        // 4.1.2: exactly the null compression method.
        .{ .{ .compression = &.{ 0, 1 } }, error.IllegalParameter },
        .{ .{ .compression = &.{1} }, error.IllegalParameter },
        .{ .{ .compression = "" }, error.DecodeError },
        .{ .{ .session_id = "123456789012345678901234567890123" }, error.DecodeError },
        .{ .{ .suites = &.{ 0x1304, 0xc02f } }, error.HandshakeFailure },
        .{ .{ .suites = &.{} }, error.DecodeError },
        // 9.2: extensions a certificate handshake needs.
        .{ .{ .groups = null }, error.MissingExtension },
        .{ .{ .shares = null }, error.MissingExtension },
        .{ .{ .schemes = null }, error.MissingExtension },
        .{ .{ .schemes = &.{ 0x0804, 0x0503 } }, error.HandshakeFailure },
        .{ .{ .groups = &.{ 0x18, 0x19 }, .shares = &.{} }, error.HandshakeFailure },
        // 4.2.8: shares only for offered groups, once each, well formed.
        .{ .{ .groups = &.{0x17}, .shares = &.{0x1d} }, error.IllegalParameter },
        .{ .{ .shares = &.{ 0x1d, 0x1d } }, error.IllegalParameter },
        // RFC 7748 section 6.1: a share that forces an all-zero secret.
        .{ .{ .shares = null, .extra = &.{.{ .type = 51, .data = &([_]u8{ 0, 36, 0, 0x1d, 0, 32 } ++ @as([32]u8, @splat(0))) }} }, error.IllegalParameter },
        .{ .{ .shares = null, .extra = &.{.{ .type = 51, .data = &.{ 0, 6, 0, 0x1d, 0, 2, 9, 9 } }} }, error.IllegalParameter },
        // X25519's 32 bytes and one more.
        .{ .{ .shares = null, .extra = &.{.{ .type = 51, .data = &([_]u8{ 0, 37, 0, 0x1d, 0, 33 } ++ @as([33]u8, @splat(9))) }} }, error.IllegalParameter },
        // A P-256 point off the curve.
        .{ .{ .shares = null, .extra = &.{.{ .type = 51, .data = &([_]u8{ 0, 69, 0, 0x17, 0, 65, 4 } ++ @as([64]u8, @splat(5))) }} }, error.IllegalParameter },
        .{ .{ .extra = &.{ .{ .type = 99, .data = "" }, .{ .type = 99, .data = "" } } }, error.DecodeError },
        // RFC 6066 section 3.
        .{ .{ .extra = &.{.{ .type = 0, .data = &.{ 0, 3, 0, 0, 0 } }} }, error.DecodeError },
        .{ .{ .server_name = "a\x00b" }, error.IllegalParameter },
        .{ .{ .server_name = "caf\xc3\xa9.test" }, error.IllegalParameter },
        .{ .{ .server_name = &@as([256]u8, @splat('a')) }, error.DecodeError },
        .{ .{ .extra = &.{.{ .type = 0, .data = &.{ 0, 4, 1, 0, 1, 'a' } }} }, error.DecodeError }, // no host_name
        // Vectors that RFC 8446 and RFC 7301 say are never empty.
        .{ .{ .shares = null, .extra = &.{.{ .type = 51, .data = &.{ 0, 4, 0, 0x1d, 0, 0 } }} }, error.DecodeError },
        .{ .{ .extra = &.{.{ .type = 16, .data = &.{ 0, 0 } }} }, error.DecodeError },
        .{ .{ .psk_modes = null, .extra = &.{.{ .type = 45, .data = &.{0} }} }, error.DecodeError },
        .{ .{ .extra = &.{.{ .type = 44, .data = &.{ 0, 0 } }} }, error.DecodeError },
        .{ .{ .extra = &.{.{ .type = 41, .data = &.{ 0, 0, 0, 0 } }} }, error.DecodeError },
        .{ .{ .extra = &.{.{ .type = 41, .data = &([_]u8{ 0, 6, 0, 0, 0, 0, 0, 0, 0, 33, 32 } ++ @as([32]u8, @splat(0))) }} }, error.DecodeError },
        // RFC 9001 section 8.2.
        .{ .{ .extra = &.{.{ .type = 0x39, .data = "" }} }, error.UnsupportedExtension },
        // 4.2.11: pre_shared_key last, modes present, as many binders as identities.
        .{ .{ .extra = &.{ .{ .type = 41, .data = &([_]u8{ 0, 7, 0, 1, 1, 0, 0, 0, 0, 0, 33, 32 } ++ @as([32]u8, @splat(0))) }, .{ .type = 99, .data = "" } } }, error.IllegalParameter },
        .{ .{ .psk_modes = null, .extra = &.{.{ .type = 41, .data = &([_]u8{ 0, 7, 0, 1, 1, 0, 0, 0, 0, 0, 33, 32 } ++ @as([32]u8, @splat(0))) }} }, error.MissingExtension },
        .{ .{ .extra = &.{.{ .type = 41, .data = &([_]u8{ 0, 14, 0, 1, 1, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 33, 32 } ++ @as([32]u8, @splat(0))) }} }, error.IllegalParameter },
        .{ .{ .extra = &.{.{ .type = 41, .data = &.{ 0, 7, 0, 1, 1, 0, 0, 0, 0, 0, 2, 1, 0 } }} }, error.DecodeError },
    };
    for (cases, 0..) |case, i| {
        refuse(&s, .{}, case[0], case[1]) catch |e| {
            std.debug.print("case {d}\n", .{i});
            return e;
        };
    }

    // Appendix D.5: legacy_version 0x0300 is refused, whatever supported_versions says. From
    // 0x0301 on it is ignored (4.1.2).
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { u16, bool }{ .{ 0x0002, false }, .{ 0x0300, false }, .{ 0x0301, true }, .{ 0x0304, true }, .{ 0xffff, true } }) |case| {
        var c: tc.Client = .{ .a = arena.allocator() };
        const hello = try arena.allocator().dupe(u8, try c.hello(.{}));
        std.mem.writeInt(u16, hello[4..6], case[0], .big);
        var hs = tls.Handshake.init(std.testing.allocator, &s.config, .{});
        defer hs.deinit();
        if (case[1]) try hs.feed(.initial, hello) else try expectError(error.ProtocolVersion, hs.feed(.initial, hello));
    }
}

test "ALPN and SNI policy" {
    var s: Server = undefined;
    try s.init();
    defer s.deinit();
    s.config.alpn = &.{"h2"};
    try refuse(&s, .{}, .{ .alpn = &.{"http/1.1"} }, error.NoApplicationProtocol);
    try refuse(&s, .{}, .{ .alpn = &.{""} }, error.DecodeError);
    s.config.require_alpn = true;
    try refuse(&s, .{}, .{}, error.NoApplicationProtocol);
    s.config.require_alpn = false;
    s.config.strict_sni = true;
    try refuse(&s, .{}, .{ .server_name = "elsewhere.test" }, error.UnrecognizedName);
    // The name's only certificate has a key this client cannot check.
    try refuse(&s, .{}, .{ .server_name = "ec.example.test", .schemes = &.{0x0807} }, error.HandshakeFailure);
}

test "QUIC mode follows RFC 9001 section 8" {
    var s: Server = undefined;
    try s.init();
    defer s.deinit();
    s.config.alpn = &.{"h3"};
    const quic: tls.HandshakeOptions = .{ .transport = .{ .quic = .{ .transport_parameters = "ours" } } };
    const theirs: tc.Ext = .{ .type = 0x39, .data = "theirs" };
    try refuse(&s, quic, .{ .alpn = &.{"h3"} }, error.MissingExtension);
    try refuse(&s, quic, .{ .extra = &.{theirs} }, error.NoApplicationProtocol);
    try refuse(&s, quic, .{ .alpn = &.{"h2"}, .extra = &.{theirs} }, error.NoApplicationProtocol);
    try refuse(&s, quic, .{ .alpn = &.{"h3"}, .extra = &.{theirs}, .session_id = "x" }, error.IllegalParameter);
    // Fails after the client's parameters were queued as an event: that event must go too.
    try refuse(&s, quic, .{ .alpn = &.{"h3"}, .extra = &.{theirs}, .schemes = null }, error.MissingExtension);
}

test "EncryptedExtensions holds nothing the client did not offer" {
    var s: Server = undefined;
    try s.init();
    defer s.deinit();
    for ([_]bool{ true, false }) |offered| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var c: tc.Client = .{ .a = arena.allocator() };
        var hs = tls.Handshake.init(std.testing.allocator, &s.config, .{ .encrypted_extensions = &.{.{ .type = 28, .data = "\x40\x01" }} });
        defer hs.deinit();
        try hs.feed(.initial, try c.hello(.{ .extra = if (offered) &.{.{ .type = 28, .data = "\x40\x01" }} else &.{} }));
        _ = hs.nextEvent();
        _ = hs.nextEvent();
        _ = hs.nextEvent();
        const flight = hs.nextEvent().?.write.bytes;
        const want: []const u8 = if (offered) &.{ 8, 0, 0, 8, 0, 6, 0, 28, 0, 2, 0x40, 1 } else &.{ 8, 0, 0, 2, 0, 0 };
        try std.testing.expectEqualSlices(u8, want, flight[0..want.len]);
    }
}

/// A retry forced by offering no share, then a second hello that may differ.
fn secondHello(options: tls.HandshakeOptions, first: tc.Hello, second: tc.Hello) !void {
    var s: Server = undefined;
    try s.init();
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var c: tc.Client = .{ .a = arena.allocator() };
    var hs = tls.Handshake.init(std.testing.allocator, &s.config, options);
    defer hs.deinit();
    try hs.feed(.initial, try c.hello(first));
    try c.onRetry(hs.nextEvent().?.write.bytes);
    try expect(hs.nextEvent() == null);
    try hs.feed(.initial, try c.hello(second));
}

test "the second ClientHello may only change what the retry asked for" {
    const first: tc.Hello = .{ .shares = &.{} };
    try secondHello(.{}, first, .{});
    try expectError(error.IllegalParameter, secondHello(.{}, first, first)); // still no share
    try expectError(error.IllegalParameter, secondHello(.{}, first, .{ .shares = &.{0x17} }));
    try expectError(error.IllegalParameter, secondHello(.{}, first, .{ .shares = &.{ 0x1d, 0x17 } }));
    try expectError(error.IllegalParameter, secondHello(.{}, first, .{ .suites = &.{0x1301} }));
    try expectError(error.IllegalParameter, secondHello(.{}, first, .{ .session_id = "x" }));
    try expectError(error.IllegalParameter, secondHello(.{}, first, .{ .server_name = "localhost" }));
    try expectError(error.IllegalParameter, secondHello(.{}, first, .{ .early_data = true }));
    const cookie: tc.Ext = .{ .type = 44, .data = "\x00\x03abc" };
    try secondHello(.{ .retry_cookie = "abc" }, first, .{ .extra = &.{cookie} });
    try expectError(error.IllegalParameter, secondHello(.{ .retry_cookie = "abc" }, first, .{}));
    try expectError(error.IllegalParameter, secondHello(.{ .retry_cookie = "abd" }, first, .{ .extra = &.{cookie} }));
    try expectError(error.IllegalParameter, secondHello(.{}, first, .{ .extra = &.{cookie} }));
}

test "message order, sizes and key changes at the core" {
    var s: Server = undefined;
    try s.init();
    defer s.deinit();
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var c: tc.Client = .{ .a = a };
    const hello = try c.hello(.{});

    const Case = struct { tls.Level, []const u8, tls.Error };
    const over = [_]u8{ 1, 0, 0x80, 1 }; // one byte over the default bound
    const cases = [_]Case{
        .{ .handshake, hello, error.UnexpectedMessage }, // wrong level
        .{ .initial, &.{ 20, 0, 0, 32 }, error.UnexpectedMessage }, // Finished first
        .{ .initial, &.{ 11, 0, 0, 0 }, error.UnexpectedMessage }, // Certificate
        .{ .initial, &over, error.DecodeError }, // refused at its header, before its body
        .{ .initial, try std.mem.concat(a, u8, &.{ hello, &.{20} }), error.UnexpectedMessage }, // past a key change
    };
    for (cases) |case| {
        var hs = tls.Handshake.init(gpa, &s.config, .{});
        defer hs.deinit();
        try expectError(case[2], hs.feed(case[0], case[1]));
        try expectError(error.UnexpectedMessage, hs.feed(.initial, hello)); // and it stays dead
        try expectError(error.UnexpectedMessage, hs.feed(.application, ""));
        try std.testing.expectEqual(tls.alertFor(case[2]), hs.alert().?); // the first reason stands
    }

    // A wrong Finished, and one of the wrong length.
    inline for (.{ .{ 32, error.DecryptError }, .{ 31, error.DecodeError }, .{ 48, error.DecodeError } }) |case| {
        var hs = tls.Handshake.init(gpa, &s.config, .{});
        defer hs.deinit();
        try hs.feed(.initial, hello);
        while (hs.nextEvent()) |_| {}
        const zeros: [case[0]]u8 = @splat(0);
        try expectError(case[1], hs.feed(.handshake, try tc.message(a, 20, &zeros)));
        try expect(!hs.isComplete());
        // The failure wiped what the handshake had derived.
        inline for (.{ "client_hs", "server_hs", "client_app", "server_app", "exporter", "master" }) |f| {
            try expect(std.mem.allEqual(u8, &@field(hs, f).buf, 0));
        }
    }
}
