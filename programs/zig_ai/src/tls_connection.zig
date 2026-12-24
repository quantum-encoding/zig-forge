//! A TLS connection to a server known by name.
//!
//! The server must show a certificate for that name, in date, with a chain to a root the system
//! trusts. There is no way to ask for less: an API key goes over every one of these. The checks are
//! those of Zig's standard library, which has known gaps (ziglang/zig #35877 and #37353), so they
//! are not proof yet of who the server is.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const tls = std.crypto.tls;
const Bundle = std.crypto.Certificate.Bundle;
const Allocator = std.mem.Allocator;
const random = @import("random.zig");

// Certificates are checked by Zig's standard library, whose release does not check that the one
// who signed a certificate may do so (ziglang/zig #35877, #37353). Built with that, anyone on the
// way could pass for a server, so it is refused. `isCa` is the forge's patch's own name: a Zig
// release with these checks may not have it, so this goes when the forge drops the patch.
comptime {
    if (!@hasDecl(std.crypto.Certificate.Parsed, "isCa")) @compileError(
        "this Zig's standard library lacks certificate checks that zig_ai needs (ziglang/zig #35877, #37353). " ++
            "Build with the forge's Zig: scripts/patch-zig-0.17.sh installs it, and `zig` on PATH may be another one",
    );
}

pub const TlsConnection = struct {
    stream: net.Stream,
    stream_reader: net.Stream.Reader,
    stream_writer: net.Stream.Writer,
    tls_client: tls.Client,
    buffers: *[4][tls.Client.min_buffer_len]u8,
    allocator: Allocator,

    /// Shake hands over `stream`, which stays the caller's to close. Nothing of the caller's is
    /// sent before the certificate has been accepted.
    pub fn init(allocator: Allocator, stream: net.Stream, io: Io, host: []const u8) !*TlsConnection {
        // The keys of the connection come from these.
        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &entropy);
        try random.fill(&entropy);
        const now = Io.Timestamp.now(io, .real);
        return open(allocator, stream, io, host, try systemRoots(io, now), now, &entropy);
    }

    fn open(allocator: Allocator, stream: net.Stream, io: Io, host: []const u8, roots: *Roots, now: Io.Timestamp, entropy: *const [tls.Client.Options.entropy_len]u8) !*TlsConnection {
        const buffers = try allocator.create([4][tls.Client.min_buffer_len]u8);
        errdefer allocator.destroy(buffers);
        const conn = try allocator.create(TlsConnection);
        errdefer allocator.destroy(conn);
        conn.* = .{
            .stream = stream,
            .stream_reader = stream.reader(io, &buffers[0]),
            .stream_writer = stream.writer(io, &buffers[1]),
            .tls_client = undefined,
            .buffers = buffers,
            .allocator = allocator,
        };
        conn.tls_client = try tls.Client.init(&conn.stream_reader.interface, &conn.stream_writer.interface, .{
            .host = .{ .explicit = host },
            .ca = .{ .bundle = .{ .gpa = std.heap.page_allocator, .io = io, .lock = &roots.lock, .bundle = &roots.bundle } },
            .read_buffer = &buffers[2],
            .write_buffer = &buffers[3],
            .entropy = entropy,
            .realtime_now = now,
        });
        return conn;
    }

    pub fn deinit(self: *TlsConnection) void {
        self.tls_client.end() catch {};
        self.allocator.destroy(self.buffers);
        self.allocator.destroy(self);
    }

    pub fn writeAll(self: *TlsConnection, data: []const u8) !void {
        try self.tls_client.writer.writeAll(data);
        try self.tls_client.writer.flush();
        try self.stream_writer.interface.flush();
    }

    pub fn read(self: *TlsConnection, buf: []u8) !usize {
        var w: Io.Writer = .fixed(buf);
        while (true) {
            const n = try self.tls_client.reader.stream(&w, .limited(buf.len));
            if (n != 0) return n;
        }
    }
};

/// Certificates trusted to vouch for servers.
const Roots = struct {
    lock: Io.RwLock = .init,
    bundle: Bundle = .empty,
};

/// The system's, read once and kept for as long as the program runs.
var system: Roots = .{};
var system_read = false;
var system_mutex: Io.Mutex = .init;

fn systemRoots(io: Io, now: Io.Timestamp) !*Roots {
    system_mutex.lockUncancelable(io);
    defer system_mutex.unlock(io);
    if (!system_read) {
        try readRoots(&system.bundle, io, now, Bundle.rescan);
        system_read = true;
    }
    return &system;
}

const Rescan = fn (*Bundle, Allocator, Io, Io.Timestamp) Bundle.RescanError!void;

fn readRoots(into: *Bundle, io: Io, now: Io.Timestamp, comptime rescan: Rescan) !void {
    var found: Bundle = .empty;
    errdefer found.deinit(std.heap.page_allocator);
    rescan(&found, std.heap.page_allocator, io, now) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        else => return noRoots(@errorName(e)),
    };
    if (found.map.count() == 0) return noRoots("it is empty or missing");
    into.* = found;
}

fn noRoots(why: []const u8) error{NoTrustedCertificates} {
    if (!@import("builtin").is_test) std.debug.print("The system's list of trusted certificates cannot be used ({s}), so no secure connection can be made. On Linux it comes with the package ca-certificates.\n", .{why});
    return error.NoTrustedCertificates;
}

// ---- tests ------------------------------------------------------------------------------------------

const testing = std.testing;

/// A TLS 1.2 server that sends its certificate and then a worthless signature. A 1.2 server sends
/// the certificate unencrypted, so fixed bytes reach every check on it.
const CertificateServer = struct {
    io: Io,
    listener: net.Server,
    certificate: []const u8,

    fn run(s: *CertificateServer) void {
        const stream = s.listener.accept(s.io) catch return;
        defer stream.close(s.io);
        s.answer(stream) catch {};
    }

    fn answer(s: *CertificateServer, stream: net.Stream) !void {
        var buf: [4096]u8 = undefined;
        var reader = stream.reader(s.io, &buf);
        const head = try reader.interface.takeArray(5);
        try reader.interface.discardAll(std.mem.readInt(u16, head[3..5], .big));
        var writer = stream.writer(s.io, &.{});
        const w = &writer.interface;
        const len = s.certificate.len;
        // ServerHello: 1.2, a random, no session id, ECDHE_RSA_WITH_AES_128_GCM_SHA256.
        const hello: [32]u8 = @splat(7);
        try w.writeAll("\x16\x03\x03\x00\x2a" ++ "\x02\x00\x00\x26" ++ "\x03\x03" ++ hello ++ "\x00" ++ "\xc0\x2f" ++ "\x00");
        try w.writeAll("\x16\x03\x03");
        try w.writeInt(u16, @intCast(4 + 3 + 3 + len), .big);
        try w.writeByte(11);
        try w.writeInt(u24, @intCast(3 + 3 + len), .big);
        try w.writeInt(u24, @intCast(3 + len), .big);
        try w.writeInt(u24, @intCast(len), .big);
        try w.writeAll(s.certificate);
        // named_curve secp256r1, a 65-byte point, rsa_pkcs1_sha256, 256 bytes.
        const point: [65]u8 = @splat(4);
        const signature: [256]u8 = @splat(9);
        try w.writeAll("\x16\x03\x03\x01\x4d" ++ "\x0c\x00\x01\x49" ++ "\x03\x00\x17\x41" ++ point ++ "\x04\x01\x01\x00" ++ signature);
        // Until the client hangs up: closing with its alert unread could reset the connection
        // before it has read the certificate.
        stream.shutdown(s.io, .send) catch {};
        _ = reader.interface.discardRemaining() catch {};
    }
};

// Each is for secure.example from the test root and valid 2026 to 2056, apart from what its name
// says. The private keys were not kept.
fn certificate(comptime name: []const u8) []const u8 {
    return @embedFile("testdata/tls/" ++ name ++ ".der");
}

/// Expect the handshake with a server that shows `shown` to fail with `want`.
fn expectRefused(want: anyerror, shown: []const u8) !void {
    const io = testing.io;
    const loopback = try net.IpAddress.parseIp4("127.0.0.1", 0);
    var server: CertificateServer = .{ .io = io, .listener = try loopback.listen(io, .{}), .certificate = shown };
    defer server.listener.deinit(io);
    const thread = try std.Thread.spawn(.{}, CertificateServer.run, .{&server});
    defer thread.join();
    const stream = try server.listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    const day = 1_800_000_000; // 2027-01-15
    var roots: Roots = .{};
    defer roots.bundle.deinit(testing.allocator);
    try roots.bundle.bytes.appendSlice(testing.allocator, certificate("root"));
    try roots.bundle.parseCert(testing.allocator, 0, day);
    const conn = TlsConnection.open(testing.allocator, stream, io, "secure.example", &roots, .{ .nanoseconds = day * std.time.ns_per_s }, &@splat(5)) catch |got| return testing.expectEqual(want, got);
    conn.deinit();
    return error.TestAccepted;
}

test "a server with the wrong name, out of date or from an unknown issuer is refused" {
    try expectRefused(error.CertificateHostMismatch, certificate("wrong_name"));
    try expectRefused(error.CertificateExpired, certificate("expired"));
    try expectRefused(error.CertificateNotYetValid, certificate("not_yet"));
    try expectRefused(error.TlsCertificateNotVerified, certificate("untrusted"));
    try expectRefused(error.TlsCertificateNotVerified, certificate("self_signed"));
    // Names the trusted root as its issuer, signed by another key.
    try expectRefused(error.CertificateSignatureInvalid, certificate("forged"));
    // A good certificate passes, and the handshake breaks off at the signature after it.
    try expectRefused(error.InvalidSignature, certificate("good"));
}

test "without the system's certificates there is no connection" {
    const T = struct {
        fn none(_: *Bundle, _: Allocator, _: Io, _: Io.Timestamp) Bundle.RescanError!void {}
        fn fails(_: *Bundle, _: Allocator, _: Io, _: Io.Timestamp) Bundle.RescanError!void {
            return error.FileNotFound;
        }
    };
    var into: Bundle = .empty;
    try testing.expectError(error.NoTrustedCertificates, readRoots(&into, testing.io, .{ .nanoseconds = 0 }, T.none));
    try testing.expectError(error.NoTrustedCertificates, readRoots(&into, testing.io, .{ .nanoseconds = 0 }, T.fails));
}

test "no connection without random bytes" {
    try random.expectRefusal(struct {
        fn f() !void {
            // Refused before the stream is used.
            _ = try TlsConnection.init(std.heap.page_allocator, undefined, testing.io, "host");
        }
    }.f);
}

// Set ZIG_AI_LIVE_TLS to run it: handshakes with the services themselves, and nothing sent after.
test "the real services are accepted" {
    if (std.c.getenv("ZIG_AI_LIVE_TLS") == null) return error.SkipZigTest;
    for ([_][]const u8{ "api.grok.com", "generativelanguage.googleapis.com" }) |host| {
        const name = try net.HostName.init(host);
        const stream = try name.connect(testing.io, 443, .{ .mode = .stream });
        defer stream.close(testing.io);
        const conn = try TlsConnection.init(testing.allocator, stream, testing.io, host);
        conn.deinit();
    }
}
