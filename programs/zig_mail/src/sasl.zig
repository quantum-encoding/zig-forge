//! SASL (RFC 4422), the client's side: SCRAM-SHA-256 with and without channel binding (RFC 5802,
//! 7677, 9266), PLAIN (4616), LOGIN, OAUTHBEARER (7628) and XOAUTH2. Without I/O: SMTP and IMAP
//! carry the messages.

const std = @import("std");
const crypto = std.crypto;
const Allocator = std.mem.Allocator;
const Hmac = crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = crypto.hash.sha2.Sha256;
const text = @import("text.zig");
const Entropy = @import("compose.zig").Entropy;

/// Best first.
pub const Mechanism = enum {
    @"SCRAM-SHA-256-PLUS",
    @"SCRAM-SHA-256",
    OAUTHBEARER,
    XOAUTH2,
    PLAIN,
    LOGIN,

    pub fn parse(name: []const u8) ?Mechanism {
        inline for (comptime std.meta.fieldNames(Mechanism)) |n| if (std.ascii.eqlIgnoreCase(n, name)) return @field(Mechanism, n);
        return null;
    }
};

pub const Set = std.EnumSet(Mechanism);

pub const Secret = union(enum) {
    password: []const u8,
    /// An OAuth 2.0 access token.
    token: []const u8,
};

pub const Credentials = struct {
    user: []const u8,
    secret: Secret,
};

pub const Error = error{
    OutOfMemory,
    /// The server offers nothing that goes with the secret.
    NoMechanism,
    /// Controls, or a password for SCRAM that is not ASCII (SASLprep is not implemented).
    BadCredentials,
    /// The server's message is not what the mechanism prescribes.
    BadChallenge,
    /// Fewer than 4096 iterations, or more than `max_iterations`.
    BadIterationCount,
    /// The server said yes without having shown that it knows the password.
    ServerNotVerified,
};

pub const min_iterations = 4096;
/// About a second of work.
pub const max_iterations = 2_000_000;

pub const Exchange = struct {
    mechanism: Mechanism,
    credentials: Credentials,
    /// "p=tls-exporter,,", "y,," or "n,,".
    gs2: []const u8,
    binding: ?[32]u8,
    step: u8 = 0,
    nonce_buf: [24]u8 = undefined,
    bare: []const u8 = "",
    server_signature: [32]u8 = undefined,
    verified: bool = false,

    /// Picks the best of `offered`. `binding`: what the transport has for channel binding.
    pub fn init(credentials: Credentials, offered: Set, binding: ?[32]u8, entropy: Entropy) Error!Exchange {
        const secret = switch (credentials.secret) {
            .password, .token => |s| s,
        };
        if (credentials.user.len == 0 or text.hasControl(credentials.user) or secret.len == 0) return error.BadCredentials;
        for (secret) |c| if (c < ' ' or c == 0x7f) return error.BadCredentials;
        const mechanism = for (std.enums.values(Mechanism)) |m| {
            if (!offered.contains(m)) continue;
            const fits = switch (m) {
                .@"SCRAM-SHA-256-PLUS" => credentials.secret == .password and binding != null and text.isAscii(secret) and text.isAscii(credentials.user),
                .@"SCRAM-SHA-256" => credentials.secret == .password and text.isAscii(secret) and text.isAscii(credentials.user),
                .PLAIN, .LOGIN => credentials.secret == .password,
                .OAUTHBEARER, .XOAUTH2 => credentials.secret == .token,
            };
            if (fits) break m;
        } else return error.NoMechanism;
        var x: Exchange = .{
            .mechanism = mechanism,
            .credentials = credentials,
            // "y": could have bound the channel, but the server did not offer it. If somebody took
            // the offer out, the server notices.
            .gs2 = if (mechanism == .@"SCRAM-SHA-256-PLUS") "p=tls-exporter,," else if (binding != null) "y,," else "n,,",
            .binding = binding,
        };
        var random: [18]u8 = undefined;
        entropy.fill(&random);
        _ = std.base64.standard.Encoder.encode(&x.nonce_buf, &random);
        return x;
    }

    /// What goes with the AUTH command; null if the server has to speak first.
    pub fn initial(x: *Exchange, a: Allocator) Error!?[]const u8 {
        const user = x.credentials.user;
        const secret = switch (x.credentials.secret) {
            .password, .token => |s| s,
        };
        switch (x.mechanism) {
            .PLAIN => return try std.mem.concat(a, u8, &.{ "\x00", user, "\x00", secret }),
            .LOGIN => return null,
            .XOAUTH2 => return try std.mem.concat(a, u8, &.{ "user=", user, "\x01auth=Bearer ", secret, "\x01\x01" }),
            .OAUTHBEARER => return try std.mem.concat(a, u8, &.{ "n,a=", try escape(a, user), ",\x01auth=Bearer ", secret, "\x01\x01" }),
            .@"SCRAM-SHA-256", .@"SCRAM-SHA-256-PLUS" => {
                x.bare = try std.mem.concat(a, u8, &.{ "n=", try escape(a, user), ",r=", &x.nonce_buf });
                return try std.mem.concat(a, u8, &.{ x.gs2, x.bare });
            },
        }
    }

    /// The answer to a challenge.
    pub fn respond(x: *Exchange, a: Allocator, challenge: []const u8) Error![]const u8 {
        defer x.step +|= 1;
        switch (x.mechanism) {
            .PLAIN => return error.BadChallenge,
            // The prompts are "Username:" and "Password:", but nothing prescribes them.
            .LOGIN => return switch (x.step) {
                0 => x.credentials.user,
                1 => x.credentials.secret.password,
                else => error.BadChallenge,
            },
            // An error as JSON. The refusal comes after an answer.
            .XOAUTH2 => return if (x.step == 0) "" else error.BadChallenge,
            .OAUTHBEARER => return if (x.step == 0) "\x01" else error.BadChallenge,
            .@"SCRAM-SHA-256", .@"SCRAM-SHA-256-PLUS" => return switch (x.step) {
                0 => x.proof(a, challenge),
                1 => {
                    try x.serverFinal(challenge);
                    return "";
                },
                else => error.BadChallenge,
            },
        }
    }

    /// To be called when the server says that the login succeeded.
    pub fn finish(x: *const Exchange) Error!void {
        switch (x.mechanism) {
            .@"SCRAM-SHA-256", .@"SCRAM-SHA-256-PLUS" => if (!x.verified) return error.ServerNotVerified,
            else => {},
        }
    }

    /// RFC 5802 section 3.
    fn proof(x: *Exchange, a: Allocator, first: []const u8) Error![]const u8 {
        var it = std.mem.splitScalar(u8, first, ',');
        const nonce = try attribute(&it, 'r');
        const salt64 = try attribute(&it, 's');
        const count = try attribute(&it, 'i');
        if (nonce.len <= x.nonce_buf.len or !std.mem.startsWith(u8, nonce, &x.nonce_buf)) return error.BadChallenge;
        for (nonce) |c| if (c <= ' ' or c >= 0x7f) return error.BadChallenge;
        if (count.len == 0 or count.len > 9) return error.BadIterationCount;
        for (count) |c| if (!std.ascii.isDigit(c)) return error.BadChallenge;
        const n = std.fmt.parseInt(u32, count, 10) catch return error.BadIterationCount;
        if (n < min_iterations or n > max_iterations) return error.BadIterationCount;
        const decoder = std.base64.standard.Decoder;
        const salt = try a.alloc(u8, decoder.calcSizeForSlice(salt64) catch return error.BadChallenge);
        decoder.decode(salt, salt64) catch return error.BadChallenge;
        if (salt.len == 0) return error.BadChallenge;

        const bound = x.binding orelse @as([32]u8, @splat(0));
        const cb = try std.mem.concat(a, u8, &.{ x.gs2, if (x.mechanism == .@"SCRAM-SHA-256-PLUS") &bound else "" });
        const without = try std.fmt.allocPrint(a, "c={b64},r={s}", .{ cb, nonce });
        const message = try std.mem.concat(a, u8, &.{ x.bare, ",", first, ",", without });

        var salted: [32]u8 = undefined;
        defer crypto.secureZero(u8, &salted);
        crypto.pwhash.pbkdf2(&salted, x.credentials.secret.password, salt, n, Hmac) catch return error.BadIterationCount;
        var client_key: [32]u8 = undefined;
        defer crypto.secureZero(u8, &client_key);
        Hmac.create(&client_key, "Client Key", &salted);
        var stored: [32]u8 = undefined;
        Sha256.hash(&client_key, &stored, .{});
        var signature: [32]u8 = undefined;
        Hmac.create(&signature, message, &stored);
        for (&signature, client_key) |*s, k| s.* ^= k;
        var server_key: [32]u8 = undefined;
        defer crypto.secureZero(u8, &server_key);
        Hmac.create(&server_key, "Server Key", &salted);
        Hmac.create(&x.server_signature, message, &server_key);
        return std.fmt.allocPrint(a, "{s},p={b64}", .{ without, &signature });
    }

    fn serverFinal(x: *Exchange, s: []const u8) Error!void {
        var it = std.mem.splitScalar(u8, s, ',');
        const v = try attribute(&it, 'v');
        var got: [32]u8 = undefined;
        const decoder = std.base64.standard.Decoder;
        if ((decoder.calcSizeForSlice(v) catch 0) != got.len) return error.ServerNotVerified;
        decoder.decode(&got, v) catch return error.ServerNotVerified;
        if (!crypto.timing_safe.eql([32]u8, got, x.server_signature)) return error.ServerNotVerified;
        x.verified = true;
    }

    fn attribute(it: *std.mem.SplitIterator(u8, .scalar), name: u8) Error![]const u8 {
        const s = it.next() orelse return error.BadChallenge;
        if (s.len < 2 or s[0] != name or s[1] != '=') return error.BadChallenge;
        return s[2..];
    }
};

/// A saslname: "," and "=" are written as =2C and =3D.
fn escape(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: text.List = .empty;
    for (s) |c| switch (c) {
        ',' => try out.appendSlice(a, "=2C"),
        '=' => try out.appendSlice(a, "=3D"),
        else => try out.append(a, c),
    };
    return out.items;
}

fn noEntropy(_: ?*anyopaque, out: []u8) void {
    @memset(out, 0);
}

test "RFC 7677 section 3" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start = "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=";
    const good = start ++ "4096";
    var x: Exchange = try .init(.{ .user = "user", .secret = .{ .password = "pencil" } }, .full, null, .{ .ctx = null, .fillFn = noEntropy });
    try t.expectEqual(Mechanism.@"SCRAM-SHA-256", x.mechanism);
    x.nonce_buf = "rOprNGfwEbeRWgbNEkqO%hvY".*;
    // The RFC's nonce is 20 characters long; its first four of the server's stand in for the rest,
    // so what is signed is set as in the RFC.
    _ = try x.initial(a);
    x.bare = "n=user,r=rOprNGfwEbeRWgbNEkqO";
    const fresh = x;
    try t.expectEqualStrings("c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=", try x.respond(a, good));
    try t.expectError(error.ServerNotVerified, x.finish());
    var y = x;
    try t.expectEqualStrings("", try x.respond(a, "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="));
    try x.finish();
    for ([_][]const u8{ "v=7rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=", "v=", "v=6rri" }) |bad| {
        var z = y;
        try t.expectError(error.ServerNotVerified, z.respond(a, bad));
        try t.expectError(error.ServerNotVerified, z.finish());
    }
    try t.expectError(error.BadChallenge, y.respond(a, "e=other-error"));

    for ([_][]const u8{ "", "r=", "s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096", "r=rOprNGfwEbeRWgbNEkqO%hvY,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096", "r=xOprNGfwEbeRWgbNEkqO%hvYDpWU,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096", "m=x," ++ good, "r=rOprNGfwEbeRWgbNEkqO%hvYDpWU,s=W2,i=4096", start ++ "4k96" }) |bad| {
        var z = fresh;
        try t.expectError(error.BadChallenge, z.respond(a, bad));
    }
    for ([_][]const u8{ start, start ++ "4095", start ++ "1", start ++ "2000001", start ++ "99999999999" }) |bad| {
        var z = fresh;
        try t.expectError(error.BadIterationCount, z.respond(a, bad));
    }
}

test "the other mechanisms" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e: Entropy = .{ .ctx = null, .fillFn = noEntropy };
    const tim: Credentials = .{ .user = "tim", .secret = .{ .password = "tanstaaftanstaaf" } };
    var x: Exchange = try .init(tim, .initMany(&.{ .PLAIN, .LOGIN }), null, e);
    try t.expectEqualStrings("\x00tim\x00tanstaaftanstaaf", (try x.initial(a)).?); // RFC 4616 section 4
    try t.expectError(error.BadChallenge, x.respond(a, ""));
    x = try .init(tim, .initOne(.LOGIN), null, e);
    try t.expectEqual(null, try x.initial(a));
    try t.expectEqualStrings("tim", try x.respond(a, "Username:"));
    try t.expectEqualStrings("tanstaaftanstaaf", try x.respond(a, "Password:"));
    try t.expectError(error.BadChallenge, x.respond(a, ""));

    // RFC 7628 section 4.1, without its host and port.
    const token: Credentials = .{ .user = "user@example.com", .secret = .{ .token = "vF9dft4qmTc2Nvb3RlckBhbHRhdmlzdGEuY29tCg==" } };
    x = try .init(token, .full, null, e);
    try t.expectEqualStrings("n,a=user@example.com,\x01auth=Bearer vF9dft4qmTc2Nvb3RlckBhbHRhdmlzdGEuY29tCg==\x01\x01", (try x.initial(a)).?);
    try t.expectEqualStrings("\x01", try x.respond(a, "{\"status\":\"invalid_token\"}"));
    // A token is no password, and the other way round.
    try t.expectError(error.NoMechanism, Exchange.init(token, .initMany(&.{ .PLAIN, .LOGIN, .@"SCRAM-SHA-256" }), null, e));
    try t.expectError(error.NoMechanism, Exchange.init(tim, .initMany(&.{ .XOAUTH2, .OAUTHBEARER }), null, e));

    // Channel binding: used when offered, and said when it was not.
    const binding: [32]u8 = @splat(7);
    x = try .init(.{ .user = "a,b=c", .secret = tim.secret }, .full, binding, e);
    try t.expectEqualStrings("p=tls-exporter,,n=a=2Cb=3Dc,r=AAAAAAAAAAAAAAAAAAAAAAAA", (try x.initial(a)).?);
    const last = try x.respond(a, "r=AAAAAAAAAAAAAAAAAAAAAAAAx,s=AAAA,i=4096");
    try t.expect(std.mem.startsWith(u8, last, try std.fmt.allocPrint(a, "c={b64},r=", .{"p=tls-exporter,," ++ &binding})));
    x = try .init(tim, .initMany(&.{ .@"SCRAM-SHA-256", .PLAIN }), binding, e);
    try t.expect(std.mem.startsWith(u8, (try x.initial(a)).?, "y,,"));
    x = try .init(tim, .initMany(&.{ .@"SCRAM-SHA-256-PLUS", .PLAIN }), null, e);
    try t.expectEqual(Mechanism.PLAIN, x.mechanism);

    for ([_]Credentials{
        .{ .user = "", .secret = tim.secret },
        .{ .user = "a\x00b", .secret = tim.secret },
        .{ .user = "a", .secret = .{ .password = "a\x00b" } },
        .{ .user = "a", .secret = .{ .token = "a\x01b" } },
        .{ .user = "a", .secret = .{ .password = "" } },
    }) |bad| try t.expectError(error.BadCredentials, Exchange.init(bad, .full, null, e));
    try t.expectError(error.NoMechanism, Exchange.init(.{ .user = "a", .secret = .{ .password = "\xc3\xa9" } }, .initOne(.@"SCRAM-SHA-256"), null, e));
}
