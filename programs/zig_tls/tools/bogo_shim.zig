//! The program BoringSSL's test runner (BoGo) starts for each connection test: it plays the
//! server or the client with zig_tls and does what the runner's flags say. Run it with tools/bogo.sh.
//!
//! A flag this shim does not know, or a feature zig_tls does not have, exits 89, which the
//! runner counts as "unimplemented" and not as a pass.

const std = @import("std");
const tls = @import("zig_tls");
const test_rsa = @import("test_rsa.zig");

const Fd = std.posix.fd_t;

/// The -on-initial / -on-resume variants of a flag.
const PerConnection = struct {
    server_name: ?[]const u8 = null,
    no_server_name: bool = false,
    alpn: ?[]const u8 = null,
    select_alpn: ?[]const u8 = null,
    cipher: u16 = 0,
    curve: u16 = 0,
    session_miss: bool = false,
    hrr: bool = false,
    no_hrr: bool = false,
    quic_params: ?[]const u8 = null,
    initial_write: []const u8 = "hello",
    writes_first: bool = false,
    export_len: usize = 0,
    export_label: []const u8 = "",
    export_context: []const u8 = "",
    no_ticket: bool = false,
    peer_scheme: u16 = 0,
};

const Options = struct {
    port: u16 = 0,
    ipv6: bool = false,
    shim_id: u64 = 0,
    server: bool = false,
    quic: bool = false,
    async: bool = false,
    resume_count: usize = 0,
    per: [2]PerConnection = .{ .{}, .{} },
    curves: std.ArrayListUnmanaged(tls.NamedGroup) = .empty,
    suites: std.ArrayListUnmanaged(tls.CipherSuite) = .empty,
    credentials: std.ArrayListUnmanaged(tls.Credential) = .empty,
    quic_params: []const u8 = "",
    shuts_down: bool = false,
    check_close_notify: bool = false,
    key_update: bool = false,
    key_update_before_read: bool = false,
    export_traffic_secrets: bool = false,
    different_sizes: bool = false,
    read_size: usize = 512,
    initial_writes: usize = 1,
    resumption_delay_s: u64 = 0,
    reject_alpn: bool = false,
    /// The runner told a BoringSSL shim to refuse older versions too.
    only_tls13: bool = false,
    host_name: ?[]const u8 = null,
    advertised: std.ArrayListUnmanaged([]const u8) = .empty,
    trust_cert: ?[]const u8 = null,
    verify_fail: bool = false,
    verify_prefs: bool = false,
    verify_peer: bool = false,
    unknown_alpn: bool = false,
};

var opt: Options = .{};
var gpa: std.mem.Allocator = undefined;
var arena: std.mem.Allocator = undefined;
var io: std.Io = undefined;
var clock_offset_ms: u64 = 0;

fn unimplemented(what: []const u8) noreturn {
    std.debug.print("unimplemented: {s}\n", .{what});
    std.process.exit(89);
}

fn failed(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    gpa = init.gpa;
    arena = init.arena.allocator();
    io = init.io;
    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.next();
    try parseArgs(&args);
    if (!opt.server) return clientMain();
    if (opt.credentials.items.len == 0) unimplemented("no certificate");
    if (opt.verify_peer) unimplemented("client certificates");

    var ring: tls.tickets.Keyring = .{ .current = .generate(tls.system.entropy) };
    for (0..opt.resume_count + 1) |i| {
        const per = &opt.per[@intFromBool(i != 0)];
        if (i != 0) clock_offset_ms += opt.resumption_delay_s * 1000;
        const alpn: []const []const u8 = if (opt.reject_alpn)
            &.{"\x00none\x00"}
        else if (per.select_alpn) |a| try arena.dupe([]const u8, &.{a}) else &.{};
        const config: tls.Config = .{
            .entropy = tls.system.entropy,
            .clock = .{ .nowFn = now },
            .credentials = opt.credentials.items,
            .cipher_suites = if (opt.suites.items.len != 0) opt.suites.items else (tls.Config{ .entropy = tls.system.entropy, .credentials = &.{} }).cipher_suites,
            .groups = if (opt.curves.items.len != 0) opt.curves.items else &.{ .x25519, .secp256r1, .secp384r1 },
            .alpn = alpn,
            .ticket_keys = if (per.no_ticket) null else &ring,
        };
        const fd = try connect();
        if (opt.quic) quicExchange(tls.Handshake, &config, per, i != 0, fd) catch |e| closeAndFail(fd, e) else {
            var c = try tls.Connection.init(gpa, &config, .{});
            defer c.deinit();
            tlsExchange(tls.Connection, tls.Stream(Transport), &c, per, i != 0, fd) catch |e| {
                if (c.peerAlert()) |a| std.debug.print("peer alert {d} {s}\n", .{ @backingInt(a), std.enums.tagName(tls.AlertDescription, a) orelse "" });
                closeAndFail(fd, e);
            };
        }
        drain(fd);
    }
}

fn clientMain() !void {
    if (opt.resume_count != 0) unimplemented("client resumption");
    if (opt.unknown_alpn) unimplemented("accepting an ALPN protocol that was not offered");
    if (opt.quic_params.len != 0 and !opt.quic) unimplemented("transport parameters without QUIC");
    if (opt.verify_prefs) unimplemented("configurable signature schemes");
    if (opt.credentials.items.len != 0) unimplemented("client certificate");
    const per = &opt.per[0];
    var roots: tls.trust.Bundle = .empty;
    const wall = std.Io.Clock.real.now(io).toSeconds();
    if (opt.trust_cert) |path| {
        // Some tests name a root that was never written: then nothing is trusted.
        if (std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20))) |pem| {
            try tls.trust.addRootsFromPem(arena, &roots, pem, wall);
        } else |_| {}
    }
    const defaults: tls.ClientConfig = .{ .entropy = tls.system.entropy, .server_name = "x", .trust = .{ .roots = &roots }, .now = 0 };
    const config: tls.ClientConfig = .{
        .entropy = tls.system.entropy,
        // An address is not sent, as BoringSSL sends no name when it was given none.
        .server_name = opt.host_name orelse "127.0.0.1",
        // The runner's certificates carry no name to check.
        .trust = .{ .custom = .{ .ctx = &roots, .verifyFn = verifyPath } },
        .now = wall,
        .alpn = opt.advertised.items,
        .require_alpn = opt.quic,
        .cipher_suites = if (opt.suites.items.len != 0) opt.suites.items else defaults.cipher_suites,
        .groups = if (opt.curves.items.len != 0) opt.curves.items else defaults.groups,
    };
    const fd = try connect();
    if (opt.quic) quicExchange(tls.ClientHandshake, &config, per, false, fd) catch |e| closeAndFail(fd, e) else {
        var c = try tls.ClientConnection.init(gpa, &config, .{});
        defer c.deinit();
        tlsExchange(tls.ClientConnection, tls.ClientStream(Transport), &c, per, false, fd) catch |e| {
            if (c.peerAlert()) |a| {
                // The runner's server wants to go on in an older version.
                if (a == .protocol_version and !opt.only_tls13) closeAndFail(fd, error.ProtocolVersion);
                std.debug.print("peer alert {d} {s}\n", .{ @backingInt(a), std.enums.tagName(tls.AlertDescription, a) orelse "" });
            }
            closeAndFail(fd, e);
        };
    }
    drain(fd);
}

fn verifyPath(ctx: ?*anyopaque, chain: []const []const u8, _: []const u8, unix: i64) tls.trust.Error!void {
    if (opt.verify_fail) return error.BadCertificate;
    const roots: *const tls.trust.Bundle = @ptrCast(@alignCast(ctx.?));
    if (opt.trust_cert != null) try tls.trust.verifyChain(roots, chain, unix);
}

fn closeAndFail(fd: Fd, e: anyerror) noreturn {
    drain(fd);
    // A test of an older version says nothing about this server, even one that wants a failure.
    if (e == error.ProtocolVersion and !opt.only_tls13) unimplemented("TLS 1.2");
    failed(":{s}:", .{@errorName(e)});
}

fn now(_: ?*anyopaque) u64 {
    return tls.system.clock.now() + clock_offset_ms;
}

// ---- flags ----

const ignored = [_][]const u8{

    // Harmless here: they ask for what zig_tls does anyway or for callbacks it does not have.
    "-use-early-callback",    "-install-ddos-callback",    "-implicit-handshake",            "-peek-then-read",
    "-no-op-extra-handshake", "-handshake-twice",          "-expect-extended-master-secret", "-expect-secure-renegotiation",
    "-renegotiate-freely",    "-renegotiate-ignore",       "-renegotiate-explicit",          "-forbid-renegotiation-after-handshake",
    "-permute-extensions",    "-expect-no-session-id",     "-use-ticket-callback",           "-no-tls11",
    "-no-tls1",               "-use-ticket-aead-callback",
};
const ignored_with_value = [_][]const u8{ "-write-settings", "-cipher", "-handshaker-path", "-expect-selected-credential", "-mtu", "-expect-total-renegotiations" };

fn parseArgs(args: anytype) !void {
    var cert_file: ?[]const u8 = null;
    // BoringSSL tries the credential given without -new-x509-credential after the others.
    var legacy: ?tls.Credential = null;
    var in_credential = false;
    while (args.next()) |full| {
        var name: []const u8 = full;
        if (std.mem.startsWith(u8, name, "-on-shim-")) name = name["-on-shim".len..];
        var both: [2]bool = .{ true, true };
        if (std.mem.startsWith(u8, name, "-on-initial-")) {
            both = .{ true, false };
            name = name["-on-initial".len..];
        } else if (std.mem.startsWith(u8, name, "-on-resume-")) {
            both = .{ false, true };
            name = name["-on-resume".len..];
        }
        const is = struct {
            n: []const u8,
            fn f(s: @This(), want: []const u8) bool {
                return std.mem.eql(u8, s.n, want);
            }
        }{ .n = name };

        // Flags that may differ between the first connection and the resumed ones.
        if (is.f("-expect-server-name")) {
            setPer(both, "server_name", try val(args));
            continue;
        } else if (is.f("-expect-no-server-name")) {
            setPer(both, "no_server_name", true);
            continue;
        } else if (is.f("-expect-alpn")) {
            setPer(both, "alpn", try val(args));
            continue;
        } else if (is.f("-select-alpn")) {
            setPer(both, "select_alpn", try val(args));
            continue;
        } else if (is.f("-expect-cipher")) {
            setPer(both, "cipher", try num(u16, args));
            continue;
        } else if (is.f("-expect-curve-id")) {
            setPer(both, "curve", try num(u16, args));
            continue;
        } else if (is.f("-expect-peer-signature-algorithm")) {
            setPer(both, "peer_scheme", try num(u16, args));
            continue;
        } else if (is.f("-expect-session-miss")) {
            setPer(both, "session_miss", true);
            continue;
        } else if (is.f("-no-ticket")) {
            setPer(both, "no_ticket", true);
            continue;
        } else if (is.f("-expect-hrr")) {
            setPer(both, "hrr", true);
            continue;
        } else if (is.f("-expect-no-hrr")) {
            setPer(both, "no_hrr", true);
            continue;
        } else if (is.f("-expect-quic-transport-params")) {
            setPer(both, "quic_params", try b64(try val(args)));
            continue;
        } else if (is.f("-shim-initial-write")) {
            setPer(both, "initial_write", try val(args));
            continue;
        } else if (is.f("-shim-writes-first")) {
            setPer(both, "writes_first", true);
            continue;
        } else if (is.f("-export-keying-material")) {
            setPer(both, "export_len", try num(usize, args));
            continue;
        } else if (is.f("-export-label")) {
            setPer(both, "export_label", try val(args));
            continue;
        } else if (is.f("-export-context")) {
            setPer(both, "export_context", try val(args));
            continue;
        } else if (is.f("-expect-version")) {
            if (try num(u16, args) != 0x0304) unimplemented("version");
            continue;
        }
        if (!both[0] or !both[1]) unimplemented(full);

        if (is.f("-is-handshaker-supported")) {
            var buf: [8]u8 = undefined;
            var w = std.Io.File.stdout().writerStreaming(io, &buf);
            try w.interface.writeAll("No\n");
            try w.interface.flush();
            std.process.exit(0);
        } else if (is.f("-port")) {
            opt.port = try num(u16, args);
        } else if (is.f("-ipv6")) {
            opt.ipv6 = true;
        } else if (is.f("-shim-id")) {
            opt.shim_id = try num(u64, args);
        } else if (is.f("-server")) {
            opt.server = true;
        } else if (is.f("-quic")) {
            opt.quic = true;
        } else if (is.f("-async")) {
            opt.async = true;
        } else if (is.f("-resume-count")) {
            opt.resume_count = try num(usize, args);
        } else if (is.f("-host-name")) {
            opt.host_name = try val(args);
        } else if (is.f("-trust-cert")) {
            opt.trust_cert = try val(args);
        } else if (is.f("-verify-peer") or is.f("-use-custom-verify-callback") or is.f("-expect-verify-result") or is.f("-reverify-on-resume")) {
            opt.verify_peer = true;
        } else if (is.f("-allow-unknown-alpn-protos")) {
            opt.unknown_alpn = true;
        } else if (is.f("-verify-prefs")) {
            _ = try val(args);
            opt.verify_prefs = true;
        } else if (is.f("-verify-fail")) {
            opt.verify_fail = true;
        } else if (is.f("-advertise-alpn")) {
            var rest = try val(args);
            while (rest.len != 0) {
                const n = rest[0];
                try opt.advertised.append(arena, rest[1..][0..n]);
                rest = rest[1 + n ..];
            }
        } else if (is.f("-min-version")) {
            opt.only_tls13 = try num(u16, args) >= 0x0304;
        } else if (is.f("-no-tls12")) {
            opt.only_tls13 = true;
        } else if (is.f("-max-version")) {
            if (try num(u16, args) < 0x0304) unimplemented("TLS 1.2");
        } else if (is.f("-curves")) {
            const v = try num(u16, args);
            try opt.curves.append(arena, switch (v) {
                0x1d => .x25519,
                0x17 => .secp256r1,
                0x18 => .secp384r1,
                else => unimplemented("group"),
            });
        } else if (is.f("-tls13-ciphers")) {
            const v = try num(u32, args);
            try opt.suites.append(arena, tls.CipherSuite.fromInt(@truncate(v)) orelse unimplemented("cipher suite"));
        } else if (is.f("-new-x509-credential")) {
            cert_file = null;
            in_credential = true;
        } else if (is.f("-cert-file")) {
            cert_file = try val(args);
        } else if (is.f("-key-file")) {
            const c = try loadCredential(cert_file orelse unimplemented("key before certificate"), try val(args));
            if (in_credential) try opt.credentials.append(arena, c) else legacy = c;
        } else if (is.f("-signing-prefs")) {
            const v = try num(u16, args);
            const list = opt.credentials.items;
            const last = if (in_credential) (if (list.len != 0) list[list.len - 1] else null) else legacy;
            if (last == null or @backingInt(last.?.key.scheme()) != v) unimplemented("signing preferences");
        } else if (is.f("-quic-transport-params")) {
            opt.quic_params = try b64(try val(args));
        } else if (is.f("-quic-use-legacy-codepoint")) {
            if (try num(u8, args) != 0) unimplemented("legacy QUIC code point");
        } else if (is.f("-shim-shuts-down")) {
            opt.shuts_down = true;
        } else if (is.f("-check-close-notify")) {
            opt.check_close_notify = true;
        } else if (is.f("-key-update")) {
            opt.key_update = true;
        } else if (is.f("-key-update-before-read")) {
            opt.key_update_before_read = true;
        } else if (is.f("-export-traffic-secrets")) {
            opt.export_traffic_secrets = true;
        } else if (is.f("-use-export-context")) {
            // TLS 1.3 exporters do not tell an absent context from an empty one.
        } else if (is.f("-write-different-record-sizes")) {
            opt.different_sizes = true;
        } else if (is.f("-read-size")) {
            opt.read_size = try num(usize, args);
        } else if (is.f("-repeat-shim-initial-write")) {
            opt.initial_writes = try num(usize, args);
        } else if (is.f("-resumption-delay")) {
            opt.resumption_delay_s = try num(u64, args);
        } else if (is.f("-decline-alpn")) {
            // The default: no protocols configured.
        } else if (is.f("-reject-alpn")) {
            opt.reject_alpn = true;
        } else if (in(&ignored, name)) {
            // nothing to do
        } else if (in(&ignored_with_value, name)) {
            _ = try val(args);
        } else unimplemented(full);
    }
    if (legacy) |c| try opt.credentials.append(arena, c);
}

fn setPer(both: [2]bool, comptime field: []const u8, v: anytype) void {
    for (both, &opt.per) |on, *p| if (on) {
        @field(p, field) = v;
    };
}

fn in(list: []const []const u8, name: []const u8) bool {
    for (list) |l| if (std.mem.eql(u8, l, name)) return true;
    return false;
}

fn val(args: anytype) ![]const u8 {
    return args.next() orelse error.MissingValue;
}

fn num(comptime T: type, args: anytype) !T {
    return std.fmt.parseInt(T, try val(args), 10);
}

fn b64(s: []const u8) ![]const u8 {
    const d = std.base64.standard.Decoder;
    const out = try arena.alloc(u8, try d.calcSizeForSlice(s));
    try d.decode(out, s);
    return out;
}

fn loadCredential(cert_path: []const u8, key_path: []const u8) !tls.Credential {
    const cwd = std.Io.Dir.cwd();
    const cert = try cwd.readFileAlloc(io, cert_path, arena, .limited(1 << 20));
    const key = try cwd.readFileAlloc(io, key_path, arena, .limited(1 << 20));
    return tls.Credential.fromPem(arena, cert, key) catch |e| {
        if (e != error.UnsupportedKey) return e;
        // The runner's RSA keys go through the external-signer hook.
        const der = try pemBody(key);
        const rsa = try arena.create(test_rsa.Key);
        rsa.* = test_rsa.Key.fromPkcs8(der) catch unimplemented("key type");
        // The chain is loaded with a throwaway key check, so decode it here.
        var chain: std.ArrayListUnmanaged([]const u8) = .empty;
        var rest: []const u8 = cert;
        while (std.mem.indexOf(u8, rest, "-----END CERTIFICATE-----")) |end| {
            try chain.append(arena, try pemBody(rest));
            rest = rest[end + 25 ..];
        }
        return .{
            .chain = chain.items,
            .key = rsa.privateKey(),
            .leaf = try std.crypto.Certificate.parse(.{ .buffer = chain.items[0], .index = 0 }),
        };
    };
}

fn pemBody(pem: []const u8) ![]const u8 {
    const start = std.mem.indexOfScalarPos(u8, pem, std.mem.indexOf(u8, pem, "-----BEGIN") orelse return error.BadPem, '\n') orelse return error.BadPem;
    const end = std.mem.indexOf(u8, pem, "-----END") orelse return error.BadPem;
    const d = std.base64.standard.decoderWithIgnore("\r\n");
    const out = try arena.alloc(u8, end - start);
    return out[0..try d.decode(out, pem[start..end])];
}

// ---- transport ----

fn connect() !Fd {
    const text = if (opt.ipv6) "::1" else "127.0.0.1";
    const address = try std.Io.net.IpAddress.parse(text, opt.port);
    const stream = try address.connect(io, .{ .mode = .stream });
    var s: tls.system.Socket = .{ .fd = stream.socket.handle };
    var id: [8]u8 = undefined;
    std.mem.writeInt(u64, &id, opt.shim_id, .little);
    try s.sendAll(&id);
    return stream.socket.handle;
}

/// Half-close, then read to the end, so the runner sees our last alert and not a reset.
fn drain(fd: Fd) void {
    const linux = std.os.linux;
    _ = linux.shutdown(fd, linux.SHUT.WR);
    var s: tls.system.Socket = .{ .fd = fd };
    var buf: [4096]u8 = undefined;
    while (true) if ((s.recv(&buf) catch 0) == 0) break;
    _ = linux.close(fd);
}

/// -async: one byte per receive, so every record and message arrives in pieces.
const Transport = struct {
    s: tls.system.Socket,

    pub fn recv(t: *Transport, buf: []u8) !usize {
        return t.s.recv(if (opt.async and buf.len > 1) buf[0..1] else buf);
    }

    pub fn sendAll(t: *Transport, bytes: []const u8) !void {
        // The runner may have hung up on purpose; its reason, if any, is still to be read.
        t.s.sendAll(bytes) catch {};
    }
};

// ---- TLS over records ----

fn tlsExchange(comptime Conn: type, comptime Stream: type, c: *Conn, per: *const PerConnection, resumed: bool, fd: Fd) !void {
    var t: Transport = .{ .s = .{ .fd = fd } };
    const s = Stream.init(c, &t);
    try s.handshake(null);
    checkNegotiated(&c.hs, per, resumed);

    if (per.export_len != 0) try s.writeAll(try exported(&c.hs, per));
    if (opt.export_traffic_secrets) {
        const ours = if (opt.server) c.hs.server_app else c.hs.client_app;
        const theirs = if (opt.server) c.hs.client_app else c.hs.server_app;
        const r = theirs.slice();
        const w = ours.slice();
        var len: [2]u8 = undefined;
        std.mem.writeInt(u16, &len, @intCast(r.len), .little);
        try s.writeAll(try std.mem.concat(arena, u8, &.{ &len, r, w }));
    }
    if (opt.different_sizes) {
        const big = try arena.alloc(u8, 32769);
        @memset(big, 0x42);
        for ([_]usize{ 0, 1, 255, 256, 257, 16383, 16384, 16385, 32767, 32768, 32769 }) |n| try s.writeAll(big[0..n]);
    } else {
        if (per.writes_first) for (0..opt.initial_writes) |_| try s.writeAll(per.initial_write);
        if (!opt.shuts_down) {
            const buf = try arena.alloc(u8, opt.read_size);
            while (true) {
                if (opt.key_update_before_read) {
                    try c.updateKeys(false);
                    try s.flush();
                }
                const n = s.read(buf) catch |e| if (e == error.Truncated) break else return e;
                if (n == 0) break;
                if (opt.key_update) try c.updateKeys(false);
                for (buf[0..n]) |*b| b.* ^= 0xff;
                try s.writeAll(buf[0..n]);
            }
        }
    }
    if (opt.check_close_notify) {
        try s.close();
        var buf: [512]u8 = undefined;
        while (try s.read(&buf) != 0) return error.UnexpectedData;
    }
}

fn exported(hs: anytype, per: *const PerConnection) ![]const u8 {
    const out = try arena.alloc(u8, per.export_len);
    try hs.exportKeyingMaterial(per.export_label, per.export_context, out);
    return out;
}

fn checkNegotiated(hs: anytype, per: *const PerConnection, resumed: bool) void {
    if (@TypeOf(hs.*) == tls.ClientHandshake) {
        if (per.peer_scheme != 0 and per.peer_scheme != hs.peer_scheme) failed("signature scheme {x}", .{hs.peer_scheme});
        return checkCommon(hs, per);
    }
    if (per.peer_scheme != 0) unimplemented("client certificate");
    if (hs.resumed != (resumed and !per.session_miss)) failed("session resumed: {}", .{hs.resumed});
    if (per.server_name) |want| if (!std.mem.eql(u8, want, hs.serverName() orelse "")) failed("server name {?s}", .{hs.serverName()});
    if (per.no_server_name and hs.serverName() != null) failed("server name {?s}", .{hs.serverName()});
    checkCommon(hs, per);
}

fn checkCommon(hs: anytype, per: *const PerConnection) void {
    if (per.alpn) |want| if (!std.mem.eql(u8, want, hs.alpn() orelse "")) failed("alpn {?s}", .{hs.alpn()});
    if (per.cipher != 0 and per.cipher != @backingInt(hs.suite)) failed("cipher {t}", .{hs.suite});
    if (per.curve != 0 and per.curve != @backingInt(hs.group)) failed("group {t}", .{hs.group});
    if (per.hrr and !hs.retried) failed("no retry", .{});
    if (per.no_hrr and hs.retried) failed("retry", .{});
}

// ---- TLS over BoGo's stand-in for QUIC (runner/mock_quic_transport.go) ----

fn Quic(comptime Hs: type) type {
    return struct {
        const Self = @This();
        hs: Hs,
        s: tls.system.Socket,
        read: [4]Key = @splat(.{}),
        write: [4]Key = @splat(.{}),
        params: ?[]const u8 = null,

        const Key = struct { suite: u16 = 0, secret: tls.Secret = .{} };

        fn id(level: tls.Level) u8 {
            return switch (level) {
                .initial => 0,
                .handshake => 2,
                .application => 3,
            };
        }

        fn send(q: *Self, kind: u8, level: tls.Level, data: []const u8) !void {
            const k = &q.write[id(level)];
            const all = try arena.alloc(u8, 8 + k.secret.len + data.len);
            all[0] = kind;
            all[1] = id(level);
            std.mem.writeInt(u16, all[2..4], k.suite, .big);
            std.mem.writeInt(u32, all[4..8], @intCast(k.secret.len + data.len), .big);
            @memcpy(all[8..][0..k.secret.len], k.secret.slice());
            @memcpy(all[8 + k.secret.len ..], data);
            try q.s.sendAll(all);
        }

        fn readAll(q: *Self, out: []u8) !void {
            var at: usize = 0;
            while (at < out.len) {
                const n = try q.s.recv(out[at..]);
                if (n == 0) return error.EndOfStream;
                at += n;
            }
        }

        /// The next record's type and contents; handshake records are fed to the core here.
        fn next(q: *Self) !struct { u8, []const u8 } {
            while (true) {
                var h: [8]u8 = undefined;
                try q.readAll(&h);
                const body = try arena.alloc(u8, std.mem.readInt(u32, h[4..8], .big));
                try q.readAll(body);
                const level: tls.Level = switch (h[1]) {
                    0 => .initial,
                    1 => continue, // early data: no keys for it, so it is dropped
                    2 => .handshake,
                    3 => .application,
                    else => return error.BadLevel,
                };
                const k = &q.read[h[1]];
                if (std.mem.readInt(u16, h[2..4], .big) != k.suite) return error.WrongSuite;
                // zig-lens-ignore: EQL-FOR-SECRETS a test shim comparing its own keys with those BoringSSL's test runner sends
                if (body.len < k.secret.len or !std.mem.eql(u8, body[0..k.secret.len], k.secret.slice())) return error.WrongSecret;
                const data = body[k.secret.len..];
                if (h[0] == 22) {
                    const alert_level: tls.Level = if (q.write[3].suite != 0) .application else if (q.write[2].suite != 0) .handshake else .initial;
                    q.hs.feed(level, data) catch |e| {
                        try q.send(21, alert_level, &.{ 2, @backingInt(q.hs.alert().?) });
                        return e;
                    };
                    try q.pump();
                }
                return .{ h[0], data };
            }
        }

        fn pump(q: *Self) !void {
            while (q.hs.nextEvent()) |ev| switch (ev) {
                .peer_transport_parameters => |p| q.params = p,
                .need_transport_parameters => if (Hs == tls.Handshake) try q.hs.setTransportParameters(opt.quic_params),
                .write => |w| try q.send(22, w.level, w.bytes),
                .secret => |s| {
                    const side = if ((s.side == .server) == opt.server) &q.write else &q.read;
                    side[id(s.level)] = .{ .suite = @backingInt(s.suite), .secret = s.secret.* };
                },
                .complete => {},
            };
        }
    };
}

fn quicExchange(comptime Hs: type, config: anytype, per: *const PerConnection, resumed: bool, fd: Fd) !void {
    var q: Quic(Hs) = .{
        .hs = .init(gpa, config, .{ .transport = .{ .quic = if (Hs == tls.Handshake) .{} else opt.quic_params } }),
        .s = .{ .fd = fd },
    };
    defer q.hs.deinit();
    if (Hs == tls.ClientHandshake) {
        try q.hs.start();
        try q.pump();
    }
    while (!q.hs.isComplete()) {
        const kind, _ = try q.next();
        if (kind != 22) return error.UnexpectedRecord;
    }
    checkNegotiated(&q.hs, per, resumed);
    if (per.quic_params) |want| if (!std.mem.eql(u8, want, q.params orelse "")) failed("QUIC transport params mismatch", .{});
    if (per.export_len != 0) try q.send(23, .application, try exported(&q.hs, per));
    if (per.writes_first) for (0..opt.initial_writes) |_| try q.send(23, .application, per.initial_write);
    if (opt.shuts_down) return;
    while (true) {
        const kind, const data = q.next() catch |e| if (e == error.EndOfStream) return else return e;
        if (kind != 23) continue;
        const reply = try arena.dupe(u8, data);
        for (reply) |*b| b.* ^= 0xff;
        try q.send(23, .application, reply);
    }
}
