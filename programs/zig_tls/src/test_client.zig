//! Test support: a minimal TLS 1.3 client that can also misbehave. It is built from the
//! library's key schedule, so it proves nothing about interoperability (the RFC 8448 traces,
//! BoGo, OpenSSL and std.crypto.tls.Client do that); it exists to reach states and send bytes
//! those cannot, in-process.

const std = @import("std");
const tls = @import("zig_tls");
const ks = tls.key_schedule;
const X25519 = std.crypto.dh.X25519;
const P256 = std.crypto.ecc.P256;
const Protector = tls.record.Protector;

pub const List = std.ArrayListUnmanaged(u8);

/// Deterministic "randomness" so failures repeat.
pub const Prng = struct {
    state: std.Random.DefaultPrng,

    pub fn init(seed: u64) Prng {
        return .{ .state = .init(seed) };
    }
    pub fn entropy(p: *Prng) tls.Entropy {
        return .{ .ctx = p, .fillFn = fill };
    }
    fn fill(ctx: ?*anyopaque, out: []u8) void {
        const p: *Prng = @ptrCast(@alignCast(ctx.?));
        p.state.random().bytes(out);
    }
};

pub const FakeClock = struct {
    ms: u64 = 1_000_000,

    pub fn clock(c: *FakeClock) tls.Clock {
        return .{ .ctx = c, .nowFn = now };
    }
    fn now(ctx: ?*anyopaque) u64 {
        const c: *FakeClock = @ptrCast(@alignCast(ctx.?));
        return c.ms;
    }
};

pub const Ext = struct { type: u16, data: []const u8 };

pub const Session = struct { ticket: []const u8, psk: tls.Secret, suite: tls.CipherSuite };

pub const Hello = struct {
    suites: []const u16 = &.{ 0x1301, 0x1303, 0x1302 },
    compression: []const u8 = &.{0},
    session_id: []const u8 = "",
    versions: ?[]const u8 = &.{ 2, 0x03, 0x04 },
    groups: ?[]const u16 = &.{ 0x1d, 0x17 },
    /// Which groups to send a share for.
    shares: ?[]const u16 = &.{0x1d},
    schemes: ?[]const u16 = &.{ 0x0807, 0x0403 },
    server_name: ?[]const u8 = null,
    alpn: ?[]const []const u8 = null,
    psk_modes: ?[]const u8 = &.{ 1, 1 },
    early_data: bool = false,
    extra: []const Ext = &.{},
    session: ?Session = null,
    /// Flip a bit in the binder.
    bad_binder: bool = false,
};

pub const Client = struct {
    a: std.mem.Allocator,
    x_secret: [32]u8 = @splat(0x42),
    p_secret: [32]u8 = @splat(0x24),
    transcript_bytes: List = .empty,
    first_hello: ?[]const u8 = null,
    suite: tls.CipherSuite = undefined,
    schedule: ks.KeySchedule = undefined,
    client_hs: tls.Secret = .{},
    server_hs: tls.Secret = .{},
    client_app: tls.Secret = .{},
    server_app: tls.Secret = .{},
    psk: ?tls.Secret = null,
    resumed: bool = false,
    /// The server's messages between ServerHello and Finished.
    flight: []const u8 = "",
    reader: ?Protector = null,
    writer: ?Protector = null,

    pub fn hello(c: *Client, h: Hello) ![]const u8 {
        const a = c.a;
        var ext: List = .empty;
        if (h.server_name) |n| {
            const l: u16 = @intCast(n.len);
            try addExt(a, &ext, 0, try std.mem.concat(a, u8, &.{ &be(l + 3), &.{0}, &be(l), n }));
        }
        if (h.versions) |v| try addExt(a, &ext, 43, v);
        if (h.groups) |g| try addExt(a, &ext, 10, try u16s(a, g));
        if (h.schemes) |s| try addExt(a, &ext, 13, try u16s(a, s));
        if (h.psk_modes) |m| try addExt(a, &ext, 45, m);
        if (h.shares) |list| {
            var body: List = .empty;
            for (list) |g| {
                const share: []const u8 = switch (g) {
                    0x1d => &X25519.recoverPublicKey(c.x_secret),
                    0x17 => &(try P256.basePoint.mul(c.p_secret, .big)).toUncompressedSec1(),
                    else => "unknown",
                };
                try body.appendSlice(a, &be(g));
                try body.appendSlice(a, &be(@intCast(share.len)));
                try body.appendSlice(a, share);
            }
            try addExt(a, &ext, 51, try std.mem.concat(a, u8, &.{ &be(@intCast(body.items.len)), body.items }));
        }
        if (h.alpn) |names| {
            var body: List = .empty;
            for (names) |n| {
                try body.append(a, @intCast(n.len));
                try body.appendSlice(a, n);
            }
            try addExt(a, &ext, 16, try std.mem.concat(a, u8, &.{ &be(@intCast(body.items.len)), body.items }));
        }
        if (h.early_data) try addExt(a, &ext, 42, "");
        for (h.extra) |e| try addExt(a, &ext, e.type, e.data);
        var binder_len: usize = 0;
        if (h.session) |s| {
            const n: u16 = @intCast(s.ticket.len);
            const hash_len = s.suite.hash().len();
            binder_len = 3 + hash_len;
            const zeros = try a.alloc(u8, hash_len);
            @memset(zeros, 0);
            try addExt(a, &ext, 41, try std.mem.concat(a, u8, &.{
                &be(n + 6), &be(n), s.ticket, &.{ 0, 0, 0, 0 }, &be(@intCast(hash_len + 1)), &.{@intCast(hash_len)}, zeros,
            }));
            c.psk = s.psk;
        }

        var suites: List = .empty;
        for (h.suites) |s| try suites.appendSlice(a, &be(s));
        const random: [32]u8 = @splat(0x77);
        const body = try std.mem.concat(a, u8, &.{
            &.{ 3, 3 },                      &random,
            &.{@intCast(h.session_id.len)},  h.session_id,
            &be(@intCast(suites.items.len)), suites.items,
            &.{@intCast(h.compression.len)}, h.compression,
            &be(@intCast(ext.items.len)),    ext.items,
        });
        const out = try message(a, 1, body);
        if (h.session) |s| {
            const alg = s.suite.hash();
            var early = ks.KeySchedule.init(alg, s.psk.slice());
            const empty = alg.digest("");
            const key = early.derive("res binder", empty.slice());
            const th = alg.digest(try std.mem.concat(a, u8, &.{ c.transcript_bytes.items, out[0 .. out.len - binder_len] }));
            const mac = ks.finishedMac(alg, key.slice(), th.slice());
            @memcpy(out[out.len - alg.len() ..], mac.slice());
            if (h.bad_binder) out[out.len - 1] ^= 1;
        }
        c.first_hello = out;
        try c.transcript_bytes.appendSlice(a, out);
        return out;
    }

    /// Follow a HelloRetryRequest: the transcript restarts with a hash of the first hello.
    pub fn onRetry(c: *Client, retry: []const u8) !void {
        const suite = tls.CipherSuite.fromInt(std.mem.readInt(u16, retry[39 + retry[38] ..][0..2], .big)).?;
        const d = suite.hash().digest(c.first_hello.?);
        c.transcript_bytes = .empty;
        try c.transcript_bytes.appendSlice(c.a, &.{ 254, 0, 0, d.len });
        try c.transcript_bytes.appendSlice(c.a, d.slice());
        try c.transcript_bytes.appendSlice(c.a, retry);
    }

    /// Learn the handshake secrets from the ServerHello.
    pub fn onServerHello(c: *Client, sh: []const u8) !void {
        try c.transcript_bytes.appendSlice(c.a, sh);
        var at: usize = 39 + @as(usize, sh[38]);
        c.suite = tls.CipherSuite.fromInt(std.mem.readInt(u16, sh[at..][0..2], .big)).?;
        at += 5;
        var shared: [32]u8 = undefined;
        c.resumed = false;
        while (at < sh.len) {
            const kind = std.mem.readInt(u16, sh[at..][0..2], .big);
            const len = std.mem.readInt(u16, sh[at + 2 ..][0..2], .big);
            const data = sh[at + 4 ..][0..len];
            at += 4 + @as(usize, len);
            if (kind == 41) c.resumed = true;
            if (kind != 51) continue;
            shared = if (data[1] == 0x1d)
                try X25519.scalarmult(c.x_secret, data[4..36].*)
            else
                (try (try P256.fromSec1(data[4..])).mul(c.p_secret, .big)).affineCoordinates().x.toBytes(.big);
        }
        const h = c.suite.hash();
        c.schedule = .init(h, if (c.resumed) c.psk.?.slice() else null);
        c.schedule.advance(&shared);
        const th = c.hash();
        c.client_hs = c.schedule.derive("c hs traffic", th.slice());
        c.server_hs = c.schedule.derive("s hs traffic", th.slice());
        c.reader = .init(c.suite, c.server_hs.slice());
        c.writer = .init(c.suite, c.client_hs.slice());
    }

    pub fn hash(c: *Client) tls.Secret {
        return c.suite.hash().digest(c.transcript_bytes.items);
    }

    /// Check the server's Finished and answer with ours (without a record around it).
    pub fn onFlight(c: *Client, flight: []const u8) ![]const u8 {
        const h = c.suite.hash();
        const fin = flight.len - 4 - h.len();
        try c.transcript_bytes.appendSlice(c.a, flight[0..fin]);
        const want = ks.finishedMac(h, c.server_hs.slice(), c.hash().slice());
        try std.testing.expectEqualSlices(u8, want.slice(), flight[fin + 4 ..]);
        try c.transcript_bytes.appendSlice(c.a, flight[fin..]);
        c.flight = flight;
        c.schedule.advance(null);
        const th = c.hash();
        c.client_app = c.schedule.derive("c ap traffic", th.slice());
        c.server_app = c.schedule.derive("s ap traffic", th.slice());
        const mac = ks.finishedMac(h, c.client_hs.slice(), th.slice());
        const out = try message(c.a, 20, mac.slice());
        try c.transcript_bytes.appendSlice(c.a, out);
        return out;
    }

    /// Turn a NewSessionTicket into something `Hello.session` can offer.
    pub fn onTicket(c: *Client, nst: []const u8) !Session {
        const h = c.suite.hash();
        const res = ks.deriveSecret(h, c.schedule.current.slice(), "res master", c.hash().slice());
        const nonce = nst[13..][0..nst[12]];
        const at = 13 + nonce.len;
        const len = std.mem.readInt(u16, nst[at..][0..2], .big);
        return .{
            .ticket = try c.a.dupe(u8, nst[at + 2 ..][0..len]),
            .psk = ks.resumptionPsk(h, res.slice(), nonce),
            .suite = c.suite,
        };
    }

    // ---- over records ----

    /// Run the whole handshake against `conn`; returns the first ticket when there is one.
    pub fn connect(c: *Client, conn: *tls.Connection, h: Hello) !?Session {
        try send(conn, try plainRecord(c.a, 22, try c.hello(h)));
        return c.finish(conn);
    }

    /// From a sent ClientHello to completion.
    pub fn finish(c: *Client, conn: *tls.Connection) !?Session {
        var out = Records{ .bytes = try c.take(conn) };
        try c.onServerHello(out.next().?.body);
        const flight = try c.open(&out);
        try send(conn, try c.seal(.handshake, try c.onFlight(flight.data)));
        c.reader = .init(c.suite, c.server_app.slice());
        c.writer = .init(c.suite, c.client_app.slice());
        var rest = Records{ .bytes = try c.take(conn) };
        if (rest.bytes.len == 0) return null;
        const nst = try c.open(&rest);
        return try c.onTicket(nst.data);
    }

    pub fn take(c: *Client, conn: *tls.Connection) ![]u8 {
        const out = try c.a.dupe(u8, conn.pendingOutput());
        conn.outputSent(out.len);
        return out;
    }

    /// Decrypt the next record from the server, stepping over ChangeCipherSpec.
    pub fn open(c: *Client, r: *Records) !Protector.Inner {
        var item = r.next() orelse return error.NoRecord;
        if (item.header[0] == 20) item = r.next() orelse return error.NoRecord;
        return c.reader.?.open(item.header, item.body);
    }

    pub fn seal(c: *Client, kind: tls.record.ContentType, data: []const u8) ![]const u8 {
        const out = try c.a.alloc(u8, Protector.sealedLen(data.len));
        _ = c.writer.?.seal(kind, data, out);
        return out;
    }
};

pub const Records = struct {
    bytes: []u8,

    pub const Item = struct { header: *const [5]u8, body: []u8 };

    pub fn next(r: *Records) ?Item {
        if (r.bytes.len < 5) return null;
        const len = std.mem.readInt(u16, r.bytes[3..5], .big);
        defer r.bytes = r.bytes[5 + @as(usize, len) ..];
        return .{ .header = r.bytes[0..5], .body = r.bytes[5..][0..len] };
    }
};

pub fn send(conn: *tls.Connection, bytes: []const u8) !void {
    return sendTo(conn, bytes);
}

/// The same for either side's connection.
pub fn sendTo(conn: anytype, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = try conn.recv(rest);
        if (n == 0) return error.Stuck;
        rest = rest[n..];
    }
}

pub fn plainRecord(a: std.mem.Allocator, kind: u8, body: []const u8) ![]u8 {
    return std.mem.concat(a, u8, &.{ &.{ kind, 3, 3 }, &be(@intCast(body.len)), body });
}

pub fn message(a: std.mem.Allocator, kind: u8, body: []const u8) ![]u8 {
    var len: [3]u8 = undefined;
    std.mem.writeInt(u24, &len, @intCast(body.len), .big);
    return std.mem.concat(a, u8, &.{ &.{kind}, &len, body });
}

pub fn be(v: u16) [2]u8 {
    return .{ @truncate(v >> 8), @truncate(v) };
}

fn u16s(a: std.mem.Allocator, list: []const u16) ![]const u8 {
    var out: List = .empty;
    try out.appendSlice(a, &be(@intCast(list.len * 2)));
    for (list) |v| try out.appendSlice(a, &be(v));
    return out.items;
}

fn addExt(a: std.mem.Allocator, out: *List, kind: u16, data: []const u8) !void {
    try out.appendSlice(a, &be(kind));
    try out.appendSlice(a, &be(@intCast(data.len)));
    try out.appendSlice(a, data);
}
