//! Published vectors first (the anchors), then hostile input against the same handshakes.

const std = @import("std");
const noise = @import("root.zig");
const testing = std.testing;

const all_patterns = [_]noise.Pattern{ .NK, .XX, .IK, .IKpsk2 };
const all_hashes = [_]noise.HashFunction{ .blake2s, .sha256 };

const Message = struct { payload: []const u8, ciphertext: []const u8 };
const Vector = struct {
    protocol_name: []const u8,
    init_prologue: []const u8,
    init_ephemeral: []const u8,
    init_static: ?[]const u8 = null,
    init_remote_static: ?[]const u8 = null,
    init_psks: []const []const u8 = &.{},
    resp_prologue: []const u8,
    resp_ephemeral: []const u8,
    resp_static: ?[]const u8 = null,
    resp_psks: []const []const u8 = &.{},
    handshake_hash: ?[]const u8 = null,
    messages: []const Message,
};
const File = struct { source: []const u8, source_sha256: []const u8, vectors: []const Vector };

fn unhex(a: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try a.alloc(u8, s.len / 2);
    return std.fmt.hexToBytes(out, s);
}

fn key(s: []const u8) ![32]u8 {
    var out: [32]u8 = undefined;
    if ((try std.fmt.hexToBytes(&out, s)).len != 32) return error.BadVector;
    return out;
}

fn optKey(s: ?[]const u8) !?[32]u8 {
    return if (s) |x| try key(x) else null;
}

fn optPair(s: ?[]const u8) !?noise.KeyPair {
    return if (s) |x| .fromSecret(try key(x)) else null;
}

fn runVector(comptime P: type, a: std.mem.Allocator, v: Vector) !void {
    var ini = try P.Handshake.init(.{
        .role = .initiator,
        .prologue = try unhex(a, v.init_prologue),
        .ephemeral_secret = try key(v.init_ephemeral),
        .static = try optPair(v.init_static),
        .remote_static = try optKey(v.init_remote_static),
        .psk = if (v.init_psks.len > 0) try key(v.init_psks[0]) else null,
    });
    var res = try P.Handshake.init(.{
        .role = .responder,
        .prologue = try unhex(a, v.resp_prologue),
        .ephemeral_secret = try key(v.resp_ephemeral),
        .static = try optPair(v.resp_static),
        .psk = if (v.resp_psks.len > 0) try key(v.resp_psks[0]) else null,
    });
    var transports: ?[2]noise.Transport = null;
    var out: [1024]u8 = undefined;
    var back: [1024]u8 = undefined;
    for (v.messages, 0..) |m, i| {
        const payload = try unhex(a, m.payload);
        const expected = try unhex(a, m.ciphertext);
        const from_initiator = i % 2 == 0;
        if (i < P.message_count) {
            const w = if (from_initiator) &ini else &res;
            const r = if (from_initiator) &res else &ini;
            try testing.expectEqual(expected.len, payload.len + try w.overhead());
            const n = try w.writeMessage(payload, &out);
            try testing.expectEqualSlices(u8, expected, out[0..n]);
            // The reader is fed the published bytes, not ours.
            const k = try r.readMessage(expected, &back);
            try testing.expectEqualSlices(u8, payload, back[0..k]);
        } else {
            if (transports == null) transports = .{ try ini.split(), try res.split() };
            const t = &transports.?;
            const w = if (from_initiator) &t[0].send else &t[1].send;
            const r = if (from_initiator) &t[1].recv else &t[0].recv;
            const n = try w.encrypt("", payload, &out);
            try testing.expectEqualSlices(u8, expected, out[0..n]);
            const k = try r.decrypt("", expected, &back);
            try testing.expectEqualSlices(u8, payload, back[0..k]);
        }
    }
    try testing.expect(transports != null);
    if (v.handshake_hash) |h| {
        try testing.expectEqual(try key(h), try ini.handshakeHash());
        try testing.expectEqual(try key(h), try res.handshakeHash());
    }
    if (v.init_static) |s| try testing.expectEqual(noise.KeyPair.fromSecret(try key(s)).public, res.remoteStatic().?);
    if (v.resp_static) |s| try testing.expectEqual(noise.KeyPair.fromSecret(try key(s)).public, ini.remoteStatic().?);
}

fn runFile(json: []const u8, expected_vectors: usize) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try std.json.parseFromSliceLeaky(File, a, json, .{});
    var ran: usize = 0;
    for (file.vectors) |v| {
        inline for (all_patterns) |p| inline for (all_hashes) |h| {
            const P = noise.Protocol(p, h);
            if (std.mem.eql(u8, P.name, v.protocol_name)) {
                runVector(P, a, v) catch |e| {
                    std.debug.print("vector failed: {s}\n", .{v.protocol_name});
                    return e;
                };
                ran += 1;
            }
        };
    }
    try testing.expectEqual(expected_vectors, file.vectors.len);
    try testing.expectEqual(expected_vectors, ran);
}

test "cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages)" {
    try runFile(@embedFile("cacophony.json"), 8);
}

test "snow vectors: NK, XX, IK with BLAKE2s and SHA-256 (6 vectors, 26 messages)" {
    try runFile(@embedFile("snow.json"), 6);
}

// ---- hostile input ----

const secrets = struct {
    const i_static: [32]u8 = @splat(0x11);
    const r_static: [32]u8 = @splat(0x22);
    const i_eph: [32]u8 = @splat(0x33);
    const r_eph: [32]u8 = @splat(0x44);
    const psk: [32]u8 = @splat(0x55);
};

fn newPair(comptime p: noise.Pattern) !Both(p) {
    const P = noise.Protocol(p, .blake2s);
    const rs: noise.KeyPair = .fromSecret(secrets.r_static);
    return .{
        .ini = try P.Handshake.init(.{
            .role = .initiator,
            .ephemeral_secret = secrets.i_eph,
            .static = if (p.initiatorHasStatic()) .fromSecret(secrets.i_static) else null,
            .remote_static = if (p.responderStaticKnown()) rs.public else null,
            .psk = if (p.usesPsk()) secrets.psk else null,
        }),
        .res = try P.Handshake.init(.{
            .role = .responder,
            .ephemeral_secret = secrets.r_eph,
            .static = rs,
            .psk = if (p.usesPsk()) secrets.psk else null,
        }),
    };
}

fn Both(comptime p: noise.Pattern) type {
    const H = noise.Protocol(p, .blake2s).Handshake;
    return struct { ini: H, res: H };
}

test "a changed byte anywhere is refused, at the latest by the next message, and state is untouched by a refusal" {
    inline for (all_patterns) |p| {
        var both = try newPair(p);
        var msg: [256]u8 = undefined;
        var out: [256]u8 = undefined;
        var step: usize = 0;
        while (!both.ini.finished()) : (step += 1) {
            const w = if (step % 2 == 0) &both.ini else &both.res;
            const r = if (step % 2 == 0) &both.res else &both.ini;
            const n = try w.writeMessage("payload", &msg);
            // XX's first message is unauthenticated by design; the transcript catches it later.
            if (!(p == .XX and step == 0)) for (0..n) |i| {
                // Bit 255 of a public key is ignored by X25519 but is still hashed.
                msg[i] ^= 0x80;
                const before = r.*;
                try testing.expectError(error.AuthenticationFailed, r.readMessage(msg[0..n], &out));
                try testing.expectEqualSlices(u8, std.mem.asBytes(&before.symmetric.h), std.mem.asBytes(&r.symmetric.h));
                try testing.expectEqual(before.step, r.step);
                msg[i] ^= 0x80;
            };
            const k = try r.readMessage(msg[0..n], &out);
            try testing.expectEqualStrings("payload", out[0..k]);
        }
        try testing.expectEqual(try both.ini.handshakeHash(), try both.res.handshakeHash());
    }
}

test "XX: a changed first message fails the second" {
    var both = try newPair(.XX);
    var msg: [256]u8 = undefined;
    var out: [256]u8 = undefined;
    var n = try both.ini.writeMessage("hello", &msg);
    msg[n - 1] ^= 1;
    _ = try both.res.readMessage(msg[0..n], &out);
    n = try both.res.writeMessage("", &msg);
    try testing.expectError(error.AuthenticationFailed, both.ini.readMessage(msg[0..n], &out));
}

test "every truncated length is refused" {
    inline for (all_patterns) |p| {
        var both = try newPair(p);
        var msg: [256]u8 = undefined;
        var out: [256]u8 = undefined;
        var step: usize = 0;
        while (!both.ini.finished()) : (step += 1) {
            const w = if (step % 2 == 0) &both.ini else &both.res;
            const r = if (step % 2 == 0) &both.res else &both.ini;
            const extra = try w.overhead();
            const n = try w.writeMessage("", &msg);
            try testing.expectEqual(extra, n);
            for (0..n) |short| try testing.expectError(error.MessageTooShort, r.readMessage(msg[0..short], &out));
            _ = try r.readMessage(msg[0..n], &out);
        }
    }
}

/// The small-order u-coordinates below 2^255, from https://cr.yp.to/ecdh.html#validate.
const small_order = [_][]const u8{
    "0000000000000000000000000000000000000000000000000000000000000000",
    "0100000000000000000000000000000000000000000000000000000000000000",
    "e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800",
    "5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157",
    "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
    "edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
    "eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
};

test "small-order public keys are refused, with and without the ignored top bit" {
    for (small_order) |hex| {
        var pk = try key(hex);
        try testing.expectError(error.InvalidPublicKey, noise.dh(&secrets.r_static, &pk));
        pk[31] |= 0x80;
        try testing.expectError(error.InvalidPublicKey, noise.dh(&secrets.r_static, &pk));

        var both = try newPair(.NK);
        var msg: [48]u8 = @splat(0);
        msg[0..32].* = pk;
        var out: [48]u8 = undefined;
        try testing.expectError(error.InvalidPublicKey, both.res.readMessage(&msg, &out));
    }
}

test "wrong PSK, wrong prologue, wrong responder key" {
    const P = noise.Protocol(.IKpsk2, .blake2s);
    var msg: [256]u8 = undefined;
    var out: [256]u8 = undefined;
    {
        var both = try newPair(.IKpsk2);
        var n = try both.ini.writeMessage("", &msg);
        _ = try both.res.readMessage(msg[0..n], &out);
        try both.res.setPsk(@splat(0x56));
        n = try both.res.writeMessage("", &msg);
        try testing.expectError(error.AuthenticationFailed, both.ini.readMessage(msg[0..n], &out));
    }
    {
        var both = try newPair(.IKpsk2);
        both.res = try P.Handshake.init(.{
            .role = .responder,
            .prologue = "other",
            .ephemeral_secret = secrets.r_eph,
            .static = .fromSecret(secrets.r_static),
        });
        const n = try both.ini.writeMessage("", &msg);
        try testing.expectError(error.AuthenticationFailed, both.res.readMessage(msg[0..n], &out));
    }
    {
        var both = try newPair(.IKpsk2);
        both.res = try P.Handshake.init(.{
            .role = .responder,
            .ephemeral_secret = secrets.r_eph,
            .static = .fromSecret(@splat(0x23)),
        });
        const n = try both.ini.writeMessage("", &msg);
        try testing.expectError(error.AuthenticationFailed, both.res.readMessage(msg[0..n], &out));
    }
}

test "a responder without its PSK cannot answer, and can once it has it" {
    const P = noise.Protocol(.IKpsk2, .sha256);
    const rs: noise.KeyPair = .fromSecret(secrets.r_static);
    var ini = try P.Handshake.init(.{ .role = .initiator, .ephemeral_secret = secrets.i_eph, .static = .fromSecret(secrets.i_static), .remote_static = rs.public, .psk = secrets.psk });
    var res = try P.Handshake.init(.{ .role = .responder, .ephemeral_secret = secrets.r_eph, .static = rs });
    var msg: [256]u8 = undefined;
    var out: [256]u8 = undefined;
    var n = try ini.writeMessage("", &msg);
    _ = try res.readMessage(msg[0..n], &out);
    try testing.expectError(error.MissingPsk, res.writeMessage("", &msg));
    try res.setPsk(secrets.psk);
    n = try res.writeMessage("", &msg);
    _ = try ini.readMessage(msg[0..n], &out);
    try testing.expectEqual(try ini.handshakeHash(), try res.handshakeHash());
}

test "keys that the pattern does not use, or that are missing, are refused" {
    const NK = noise.Protocol(.NK, .blake2s).Handshake;
    const XX = noise.Protocol(.XX, .blake2s).Handshake;
    const IK = noise.Protocol(.IK, .blake2s).Handshake;
    const pair: noise.KeyPair = .fromSecret(secrets.i_static);
    const e = secrets.i_eph;
    try testing.expectError(error.MissingRemoteStaticKey, NK.init(.{ .role = .initiator, .ephemeral_secret = e }));
    try testing.expectError(error.UnexpectedStaticKey, NK.init(.{ .role = .initiator, .ephemeral_secret = e, .static = pair, .remote_static = pair.public }));
    try testing.expectError(error.MissingStaticKey, NK.init(.{ .role = .responder, .ephemeral_secret = e }));
    try testing.expectError(error.MissingStaticKey, XX.init(.{ .role = .initiator, .ephemeral_secret = e }));
    try testing.expectError(error.UnexpectedRemoteStaticKey, XX.init(.{ .role = .initiator, .ephemeral_secret = e, .static = pair, .remote_static = pair.public }));
    try testing.expectError(error.UnexpectedRemoteStaticKey, IK.init(.{ .role = .responder, .ephemeral_secret = e, .static = pair, .remote_static = pair.public }));
    try testing.expectError(error.UnexpectedPsk, IK.init(.{ .role = .responder, .ephemeral_secret = e, .static = pair, .psk = secrets.psk }));
}

test "turns, early split, finished handshakes and small buffers" {
    var both = try newPair(.IK);
    var msg: [256]u8 = undefined;
    var out: [256]u8 = undefined;
    try testing.expectError(error.WrongTurn, both.res.writeMessage("", &msg));
    try testing.expectError(error.WrongTurn, both.ini.readMessage(&msg, &out));
    try testing.expectError(error.HandshakeNotFinished, both.ini.split());
    try testing.expectError(error.HandshakeNotFinished, both.ini.handshakeHash());
    try testing.expectError(error.BufferTooSmall, both.ini.writeMessage("abc", msg[0 .. 96 + 2]));
    var n = try both.ini.writeMessage("abc", msg[0 .. 96 + 3]);
    try testing.expectError(error.BufferTooSmall, both.res.readMessage(msg[0..n], out[0..2]));
    _ = try both.res.readMessage(msg[0..n], out[0..3]);
    n = try both.res.writeMessage("", &msg);
    _ = try both.ini.readMessage(msg[0..n], &out);
    try testing.expectError(error.HandshakeFinished, both.ini.writeMessage("", &msg));
    try testing.expectError(error.HandshakeFinished, both.ini.readMessage(&msg, &out));
}

test "message length limit is 65535 on the wire" {
    const a = testing.allocator;
    const big = try a.alloc(u8, 70000);
    defer a.free(big);
    const out = try a.alloc(u8, 70100);
    defer a.free(out);
    @memset(big, 0);
    var both = try newPair(.NK);
    try testing.expectError(error.MessageTooLong, both.ini.writeMessage(big[0 .. 65535 - 48 + 1], out));
    try testing.expectError(error.MessageTooLong, both.res.readMessage(big[0..65536], out));
    try testing.expectEqual(65535, try both.ini.writeMessage(big[0 .. 65535 - 48], out));
    var c: noise.CipherState = .{ .key = @splat(1) };
    try testing.expectError(error.MessageTooLong, c.encrypt("", big[0 .. 65535 - 16 + 1], out));
    try testing.expectError(error.MessageTooLong, c.decrypt("", big[0..65536], out));
    try testing.expectEqual(65535, try c.encrypt("", big[0 .. 65535 - 16], out));
}

test "the last nonce is never used, and a forgery does not advance the counter" {
    var tx: noise.CipherState = .{ .key = @splat(7), .nonce = std.math.maxInt(u64) - 1 };
    var rx = tx;
    var ct: [20]u8 = undefined;
    var pt: [20]u8 = undefined;
    const n = try tx.encrypt("ad", "data", &ct);
    ct[0] ^= 1;
    try testing.expectError(error.AuthenticationFailed, rx.decrypt("ad", ct[0..n], &pt));
    ct[0] ^= 1;
    try testing.expectError(error.AuthenticationFailed, rx.decrypt("", ct[0..n], &pt));
    try testing.expectEqual(4, try rx.decrypt("ad", ct[0..n], &pt));
    try testing.expectError(error.NonceExhausted, tx.encrypt("ad", "data", &ct));
    try testing.expectError(error.NonceExhausted, rx.decrypt("ad", ct[0..n], &pt));
    try testing.expectError(error.MessageTooShort, rx.decrypt("ad", ct[0..15], &pt));
}

test "wipe leaves no key bytes" {
    var both = try newPair(.IKpsk2);
    both.ini.wipe();
    const zero: [32]u8 = @splat(0);
    try testing.expect(both.ini.finished());
    try testing.expectEqual(zero, both.ini.symmetric.ck);
    try testing.expectEqual(zero, both.ini.e);
}

fn holds(haystack: []const u8, secret: *const [32]u8) bool {
    return std.mem.find(u8, haystack, secret) != null;
}

test "wipe leaves none of the secrets a handshake was given or derived" {
    var both = try newPair(.IKpsk2);
    var msg: [256]u8 = undefined;
    var out: [256]u8 = undefined;
    const n = try both.ini.writeMessage("", &msg);
    _ = try both.res.readMessage(msg[0..n], &out);
    for ([_]*@TypeOf(both.ini){ &both.ini, &both.res }) |hs| {
        const secret = [_][32]u8{ hs.symmetric.ck, hs.symmetric.cipher.?.key, hs.s.?.secret, hs.e, hs.psk.? };
        for (&secret) |*x| try testing.expect(holds(std.mem.asBytes(hs), x));
        hs.wipe();
        for (&secret) |*x| try testing.expect(!holds(std.mem.asBytes(hs), x));
    }
    var t: noise.Transport = .{ .send = .{ .key = @splat(1) }, .recv = .{ .key = @splat(2) } };
    t.wipe();
    const zero: [32]u8 = @splat(0);
    try testing.expectEqual(zero, t.send.key);
    try testing.expectEqual(zero, t.recv.key);
    var pair: noise.KeyPair = .fromSecret(secrets.i_static);
    pair.wipe();
    try testing.expectEqual(zero, pair.secret);
}

test "a wiped handshake yields no transport keys, no hash and no messages" {
    var both = try newPair(.IK);
    var msg: [256]u8 = undefined;
    var out: [256]u8 = undefined;
    var n = try both.ini.writeMessage("", &msg);
    _ = try both.res.readMessage(msg[0..n], &out);
    n = try both.res.writeMessage("", &msg);
    _ = try both.ini.readMessage(msg[0..n], &out);
    _ = try both.ini.split();
    for ([_]*@TypeOf(both.ini){ &both.ini, &both.res }) |hs| {
        hs.wipe();
        try testing.expectError(error.HandshakeNotFinished, hs.split());
        try testing.expectError(error.HandshakeNotFinished, hs.handshakeHash());
        try testing.expectError(error.HandshakeFinished, hs.writeMessage("", &msg));
        try testing.expectError(error.HandshakeFinished, hs.readMessage(msg[0..n], &out));
    }
}

test "setPsk is refused by a pattern without one" {
    var both = try newPair(.IK);
    try testing.expectError(error.UnexpectedPsk, both.res.setPsk(secrets.psk));
    try testing.expectEqual(null, both.res.psk);
}

test "the longest messages allowed are read as well as written" {
    const a = testing.allocator;
    const plain = try a.alloc(u8, 65535);
    defer a.free(plain);
    const sealed = try a.alloc(u8, 65535);
    defer a.free(sealed);
    const back = try a.alloc(u8, 65535);
    defer a.free(back);
    @memset(plain, 0x5a);
    var both = try newPair(.NK);
    try testing.expectEqual(65535, try both.ini.writeMessage(plain[0 .. 65535 - 48], sealed));
    try testing.expectEqual(65535 - 48, try both.res.readMessage(sealed, back));
    try testing.expectEqualSlices(u8, plain[0 .. 65535 - 48], back[0 .. 65535 - 48]);
    var tx: noise.CipherState = .{ .key = @splat(1) };
    var rx = tx;
    try testing.expectEqual(65535, try tx.encrypt("", plain[0 .. 65535 - 16], sealed));
    try testing.expectEqual(65535 - 16, try rx.decrypt("", sealed, back));
    try testing.expectEqualSlices(u8, plain[0 .. 65535 - 16], back[0 .. 65535 - 16]);
}

// ---- fuzzing: Zig's fuzzer under `zig build test --fuzz`; otherwise the corpus ----

/// Every reader state of one pattern, with the message each is waiting for.
fn Readers(comptime p: noise.Pattern) type {
    const P = noise.Protocol(p, .blake2s);
    return struct {
        states: [P.message_count]P.Handshake,
        messages: [P.message_count][256]u8,
        lengths: [P.message_count]usize,
        transport: noise.Transport,

        fn init() !@This() {
            var self: @This() = undefined;
            var both = try newPair(p);
            var out: [256]u8 = undefined;
            for (0..P.message_count) |step| {
                const w = if (step % 2 == 0) &both.ini else &both.res;
                const r = if (step % 2 == 0) &both.res else &both.ini;
                self.lengths[step] = try w.writeMessage("p", &self.messages[step]);
                self.states[step] = r.*;
                _ = try r.readMessage(self.messages[step][0..self.lengths[step]], &out);
            }
            self.transport = try both.ini.split();
            return self;
        }

        /// Feeds arbitrary bytes to every reader. Nothing but the genuine message can be valid,
        /// except as XX's unauthenticated first message; any other acceptance is a failure.
        fn feed(self: *const @This(), bytes: []const u8) !void {
            var out: [2048]u8 = undefined;
            for (&self.states, 0..) |*state, step| {
                var probe = state.*;
                if (probe.readMessage(bytes, &out)) |_| {
                    const genuine = std.mem.eql(u8, bytes, self.messages[step][0..self.lengths[step]]);
                    if (!(p == .XX and step == 0) and !genuine) return error.ForgeryAccepted;
                } else |_| {}
            }
            var t = self.transport;
            if (t.recv.decrypt("", bytes, &out)) |_| return error.ForgeryAccepted else |_| {}
        }
    };
}

const AllReaders = struct {
    nk: Readers(.NK),
    xx: Readers(.XX),
    ik: Readers(.IK),
    ikpsk2: Readers(.IKpsk2),

    fn init() !AllReaders {
        return .{ .nk = try .init(), .xx = try .init(), .ik = try .init(), .ikpsk2 = try .init() };
    }

    fn feed(self: *const AllReaders, bytes: []const u8) !void {
        try self.nk.feed(bytes);
        try self.xx.feed(bytes);
        try self.ik.feed(bytes);
        try self.ikpsk2.feed(bytes);
    }
};

fn fuzzOne(readers: *const AllReaders, smith: *testing.Smith) anyerror!void {
    var buf: [1024]u8 = undefined;
    const n = smith.slice(&buf);
    try readers.feed(buf[0..n]);
}

test "fuzz: handshake readers" {
    const readers = try AllReaders.init();
    try testing.fuzz(&readers, fuzzOne, .{});
}

test "hostile: random messages of every plausible length against every reader (40 in Debug, 4000 optimised)" {
    var prng = std.Random.DefaultPrng.init(0x6e6f697365);
    const rng = prng.random();
    const readers = try AllReaders.init();
    var buf: [1024]u8 = undefined;
    const rounds: usize = if (@import("builtin").mode == .debug) 40 else 4000;
    for (0..rounds) |i| {
        const n = if (i % 2 == 0) rng.uintAtMost(usize, 130) else rng.uintAtMost(usize, buf.len);
        rng.bytes(buf[0..n]);
        try readers.feed(buf[0..n]);
    }
}
