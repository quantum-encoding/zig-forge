//! The server against a client that is written here, message by message, from RFC 4252 and 4254.

const std = @import("std");
const ssh = @import("zig_ssh");
const helpers = @import("testing.zig");
const put = helpers.put;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectError = std.testing.expectError;

const Pair = struct {
    random: helpers.Prng = .{ .seed = 1 },
    host: ssh.keys.PrivateKey,
    key: ssh.keys.PrivateKey,
    c: ssh.Transport,
    s: ssh.Server,

    fn init(p: *Pair, passwords: bool) !void {
        p.random = .{ .seed = 1 };
        p.host = try .fromSeed(@splat(7));
        p.key = try .fromSeed(@splat(3));
        p.c = try .init(gpa, .client, .{ .entropy = p.random.entropy(), .methods = &.{.curve25519_sha256} });
        errdefer p.c.deinit();
        p.s = try .init(gpa, .{ .transport = .{ .entropy = p.random.entropy(), .host_key = p.host.signer() }, .passwords = passwords, .max_sessions = 2 });
        errdefer p.s.deinit();
        for (0..6) |_| {
            _ = helpers.move(&p.c, &p.s.t, 1 << 20);
            try expectEqual(null, try p.s.next());
            _ = helpers.move(&p.s.t, &p.c, 1 << 20);
            while (try p.c.next()) |e| switch (e) {
                .host_key => try p.c.acceptHostKey(),
                .ready => {
                    try p.say(.{ @as(u8, 5), "ssh-userauth" });
                    try expectEqual(null, try p.event());
                    return p.expectHeard(.{ @as(u8, 6), "ssh-userauth" });
                },
                else => {},
            };
        }
        return error.NoLogin;
    }

    fn deinit(p: *Pair) void {
        p.c.deinit();
        p.s.deinit();
    }

    fn event(p: *Pair) !?ssh.server.Event {
        while (true) {
            if (try p.s.next()) |e| return e;
            if (helpers.move(&p.c, &p.s.t, 1 << 20) == 0) return null;
        }
    }

    fn say(p: *Pair, parts: anytype) !void {
        var buf: [40000]u8 = undefined;
        var w: ssh.wire.Writer = .init(&buf);
        try put(&w, parts);
        try p.c.send(w.written());
    }

    fn heard(p: *Pair) !?[]const u8 {
        while (true) {
            if (try p.c.next()) |e| switch (e) {
                .message => |m| return m,
                .disconnect => |d| {
                    try expect(d.reason == 2 or d.reason == 14);
                    return error.Disconnected;
                },
                else => continue,
            };
            if (helpers.move(&p.s.t, &p.c, 1 << 20) == 0) return null;
        }
    }

    fn expectHeard(p: *Pair, parts: anytype) !void {
        var buf: [40000]u8 = undefined;
        var w: ssh.wire.Writer = .init(&buf);
        try put(&w, parts);
        try expectEqualSlices(u8, w.written(), (try p.heard()) orelse return error.Silence);
    }

    fn refused(p: *Pair) !void {
        try expectEqual(null, try p.event());
        try p.expectHeard(.{ @as(u8, 51), if (p.s.config.passwords) "publickey,password" else "publickey", false });
    }

    /// A request signed as RFC 4252 section 7 says, with bit `flip` of the signature turned.
    fn signed(p: *Pair, user: []const u8, session: []const u8, flip: ?usize) !void {
        const blob = p.key.publicKey().blob();
        var buf: [512]u8 = undefined;
        var w: ssh.wire.Writer = .init(&buf);
        try put(&w, .{ session, @as(u8, 50), user, "ssh-connection", "publickey", true, "ssh-ed25519", &blob });
        var sig = try p.key.signer().sign(w.written());
        if (flip) |bit| sig[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        try p.say(.{ @as(u8, 50), user, "ssh-connection", "publickey", true, "ssh-ed25519", &blob, &ssh.keys.signatureBlob(sig) });
    }

    fn toOpen(p: *Pair) !void {
        try p.signed("me", &p.c.session_id.?, null);
        try expect((try p.event()).?.login.how == .key);
        try p.s.answer(true);
        try p.expectHeard(.{@as(u8, 52)});
        try expectEqual(.open, (try p.event()).?);
        p.c.setAuthenticated();
    }
};

test "a key" {
    var p: Pair = undefined;
    try p.init(false);
    defer p.deinit();
    const blob = p.key.publicKey().blob();
    try p.say(.{ @as(u8, 50), "me", "ssh-connection", "none" });
    try p.refused();
    try expectEqual(0, p.s.failures);
    try p.say(.{ @as(u8, 50), "me", "ssh-connection", "publickey", false, "ssh-ed25519", &blob });
    const offer = (try p.event()).?.login;
    try expectEqualStrings("me", offer.user);
    try expectEqual(p.key.publicKey(), offer.how.key_offer);
    try expectEqual(null, offer.signature);
    try p.s.answer(true);
    try p.expectHeard(.{ @as(u8, 60), "ssh-ed25519", &blob });
    // The yes to the offer has let nobody in.
    try expectEqual(null, try p.event());
    try expect(p.s.stage == .login and !p.s.t.authenticated);
    // Signed for another connection, or damaged: the caller does not hear of it.
    try p.signed("me", &@as([32]u8, @splat(0)), null);
    try p.refused();
    try p.signed("me", &p.c.session_id.?, 300);
    try p.refused();
    try p.signed("me", &p.c.session_id.?, null);
    const login = (try p.event()).?.login;
    try expectEqual(p.key.publicKey(), login.how.key);
    // Another process can check it from what it knows itself.
    var buf: [512]u8 = undefined;
    const signature = ssh.keys.signatureBlob(login.signature.?);
    try login.how.key.verify(ssh.keys.proofOf(&buf, &p.c.session_id.?, "me", login.how.key).?, &signature);
    try expectError(error.BadSignature, login.how.key.verify(ssh.keys.proofOf(&buf, &p.c.session_id.?, "root", login.how.key).?, &signature));
    try expect(ssh.keys.proofOf(&buf, &p.c.session_id.?, &@as([ssh.server.max_user]u8, @splat('x')), login.how.key) != null);
    try p.s.answer(false);
    try p.refused();
    try expectEqual(3, p.s.failures);
    try p.toOpen();
    try expectEqualStrings("me", p.s.user());
    // Requests that were under way are ignored.
    try p.say(.{ @as(u8, 50), "root", "ssh-connection", "none" });
    try expectEqual(null, try p.event());
    try expectEqual(null, try p.heard());
}

test "a password" {
    for ([_]bool{ true, false }) |allowed| {
        var p: Pair = undefined;
        try p.init(allowed);
        defer p.deinit();
        try p.say(.{ @as(u8, 50), "me", "ssh-connection", "password", false, "secret" });
        if (!allowed) {
            try p.refused();
            continue;
        }
        try expectEqualStrings("secret", (try p.event()).?.login.how.password);
        try p.s.answer(false);
        try p.refused();
        // Changing it is not offered.
        try p.say(.{ @as(u8, 50), "me", "ssh-connection", "password", true, "secret", "new" });
        try p.refused();
        try p.say(.{ @as(u8, 50), "me", "ssh-connection", "password", false, "secret" });
        _ = try p.event();
        try p.s.answer(true);
        try p.expectHeard(.{@as(u8, 52)});
        try expectEqual(.open, (try p.event()).?);
    }
}

test "attempts are counted" {
    var p: Pair = undefined;
    try p.init(true);
    defer p.deinit();
    for (0..5) |_| {
        try p.say(.{ @as(u8, 50), "me", "ssh-connection", "password", false, "x" });
        _ = (try p.event()).?.login;
        try p.s.answer(false);
        try p.refused();
    }
    try p.say(.{ @as(u8, 50), "me", "ssh-connection", "password", false, "x" });
    _ = (try p.event()).?.login;
    try expectError(error.TooManyAttempts, p.s.answer(false));
    try expectError(error.Disconnected, p.heard());

    // Offers that were taken count too, in the end.
    var q: Pair = undefined;
    try q.init(false);
    defer q.deinit();
    for (0..30) |_| {
        try q.say(.{ @as(u8, 50), "me", "ssh-connection", "publickey", false, "ssh-ed25519", &q.key.publicKey().blob() });
        _ = (try q.event()).?.login;
        try q.s.answer(true);
    }
    try q.say(.{ @as(u8, 50), "me", "ssh-connection", "publickey", false, "ssh-ed25519", &q.key.publicKey().blob() });
    try expectError(error.TooManyAttempts, q.event());
}

test "methods and kinds of keys that are not there" {
    var p: Pair = undefined;
    try p.init(false);
    defer p.deinit();
    try p.say(.{ @as(u8, 50), "me", "ssh-connection", "hostbased", "x" });
    try p.refused();
    try p.say(.{ @as(u8, 50), "me", "ssh-connection", "publickey", false, "ssh-rsa", "\x00\x00\x00\x07ssh-rsa" });
    try p.refused();
    // The name of one kind and the key of another.
    try p.say(.{ @as(u8, 50), "me", "ssh-connection", "publickey", false, "ssh-ed25519", "\x00\x00\x00\x07ssh-rsa" });
    try p.refused();
    // A second "none" is an attempt.
    try p.say(.{ @as(u8, 50), "me", "ssh-connection", "none" });
    try p.refused();
    try expectEqual(4, p.s.failures);
}

fn broken(open: bool, first: bool, parts: anytype) !void {
    var p: Pair = undefined;
    try p.init(false);
    defer p.deinit();
    if (open) try p.toOpen();
    if (first) {
        try p.say(.{ @as(u8, 50), "me", "ssh-connection", "none" });
        try p.refused();
    }
    try p.say(parts);
    if (p.event()) |_| return error.Accepted else |e| try expect(e == error.ProtocolError or e == error.Malformed or e == error.MessageTooLong);
}

test "a client out of step" {
    // Another user on the same connection.
    try broken(false, true, .{ @as(u8, 50), "you", "ssh-connection", "none" });
    try broken(false, false, .{ @as(u8, 50), "me", "ssh-other", "none" });
    try broken(false, false, .{ @as(u8, 50), &@as([256]u8, @splat('u')), "ssh-connection", "none" });
    // What a server says.
    try broken(false, false, .{@as(u8, 52)});
    // A session before there is a user.
    try broken(false, true, .{ @as(u8, 90), "session", 0, 100, 100 });
    try broken(true, false, .{@as(u8, 52)});
    try broken(true, false, .{ @as(u8, 94), 0, "x" });
}

test "sessions" {
    var p: Pair = undefined;
    try p.init(false);
    defer p.deinit();
    try p.toOpen();
    const ch = &p.s.channels;
    const t = &p.s.t;
    for (0..2) |i| {
        try p.say(.{ @as(u8, 90), "session", @as(u32, @intCast(50 + i)), 100, 100 });
        try expectEqual(i, (try p.event()).?.channel.opened);
        try p.expectHeard(.{ @as(u8, 91), @as(u32, @intCast(50 + i)), @as(u32, @intCast(i)), ssh.channels.window, ssh.channels.max_data });
    }
    try p.say(.{ @as(u8, 90), "session", 52, 100, 100 });
    try expectEqual(null, try p.event());
    try p.expectHeard(.{ @as(u8, 92), 52, 4, "not allowed", "" });
    try p.say(.{ @as(u8, 90), "direct-tcpip", 52, 100, 100, "127.0.0.1", 22, "", 0 });
    try expectEqual(null, try p.event());
    try p.expectHeard(.{ @as(u8, 92), 52, 3, "not allowed", "" });

    try p.say(.{ @as(u8, 98), 1, "pty-req", true, "vt100", 80, 24, 0, 0, "" });
    const pty = (try p.event()).?.channel.request;
    try expectEqual(1, pty.id);
    try expectEqualStrings("vt100", pty.request.pty.term);
    try expectEqual(24, pty.request.pty.rows);
    try ch.reply(t, 1, true);
    try p.expectHeard(.{ @as(u8, 99), 51 });
    try p.say(.{ @as(u8, 98), 1, "exec", false, "ls" });
    try expectEqualStrings("ls", (try p.event()).?.channel.request.request.exec);
    try ch.reply(t, 1, true);
    try expectEqual(null, try p.heard());
    for ([_][]const u8{ "exit-status", "auth-agent-req@openssh.com", "x11-req" }) |name| {
        try p.say(.{ @as(u8, 98), 1, name, true, 0 });
        try expectEqual(null, try p.event());
        try p.expectHeard(.{ @as(u8, 100), 51 });
    }
    // One that the caller forgets is refused when the next one comes.
    try p.say(.{ @as(u8, 98), 1, "env", true, "A", "b" });
    try expectEqualStrings("A", (try p.event()).?.channel.request.request.env.name);
    try p.say(.{ @as(u8, 98), 1, "exec", true, "ls" });
    try expectEqualStrings("ls", (try p.event()).?.channel.request.request.exec);
    try p.expectHeard(.{ @as(u8, 100), 51 });
    try ch.reply(t, 1, true);
    try p.expectHeard(.{ @as(u8, 99), 51 });
    try p.say(.{ @as(u8, 80), "tcpip-forward", true, "", 0 });
    try expectEqual(null, try p.event());
    try p.expectHeard(.{@as(u8, 82)});

    try expectEqual(2, try ch.write(t, 1, "hi"));
    try p.expectHeard(.{ @as(u8, 94), 51, "hi" });
    try expectEqual(2, try ch.writeStderr(t, 1, "no"));
    try p.expectHeard(.{ @as(u8, 95), 51, 1, "no" });
    try ch.send(t, 1, .{ .exit_status = 3 });
    try p.expectHeard(.{ @as(u8, 98), 51, "exit-status", false, 3 });
    try ch.send(t, 1, .{ .exit_signal = .{ .name = "KILL", .core = false, .text = "" } });
    try p.expectHeard(.{ @as(u8, 98), 51, "exit-signal", false, "KILL", false, "", "" });
    try ch.close(t, 1);
    try p.expectHeard(.{ @as(u8, 97), 51 });
    // Sent before the client knew.
    try p.say(.{ @as(u8, 94), 1, "late" });
    try expectEqual(null, try p.event());
    try p.say(.{ @as(u8, 97), 1 });
    try expectEqual(1, (try p.event()).?.channel.closed);
    try expectEqual(null, try p.heard());
}

test "bytes given back late, to a channel that has the number of another" {
    var p: Pair = undefined;
    try p.init(false);
    defer p.deinit();
    try p.toOpen();
    for (0..2) |_| {
        try p.say(.{ @as(u8, 90), "session", 50, 100, 100 });
        try expectEqual(0, (try p.event()).?.channel.opened);
        _ = try p.heard();
        try p.say(.{ @as(u8, 94), 0, "four" });
        _ = (try p.event()).?.channel.data;
        try p.s.channels.consumed(&p.s.t, 0, ssh.channels.window);
        try p.s.channels.consumed(&p.s.t, 0, ssh.channels.window);
        // The window has not grown by more than was received.
        try expectEqual(null, try p.heard());
        try expectEqual(ssh.channels.window, p.s.channels.list[0].receive_window + p.s.channels.list[0].consumed);
        try p.say(.{ @as(u8, 97), 0 });
        try expectEqual(0, (try p.event()).?.channel.closed);
        try p.expectHeard(.{ @as(u8, 97), 50 });
        try p.s.channels.consumed(&p.s.t, 0, 4);
    }
}

fn hostile(seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var p: Pair = undefined;
    try p.init(true);
    defer p.deinit();
    if (seed & 1 == 0) try p.toOpen();
    p.c.setAuthenticated();
    for (0..40) |_| {
        var buf: [300]u8 = undefined;
        var w: ssh.wire.Writer = .init(&buf);
        const small = random.uintLessThan(u32, 3);
        const names = [_][]const u8{ "pty-req", "env", "shell", "exec", "subsystem", "window-change", "signal", "session", "none", "publickey", "password", "" };
        const name = names[random.uintLessThan(usize, names.len)];
        if (seed & 1 == 0) {
            try w.byte(random.intRangeAtMost(u8, 80, 101));
            if (random.boolean()) try w.int(small);
            try w.string(name);
            try w.boolean(random.boolean());
        } else {
            try w.byte(50);
            try put(&w, .{ "me", "ssh-connection", name });
        }
        const rest = try w.space(random.uintLessThan(usize, 100));
        for (rest) |*b| b.* = if (random.uintLessThan(u8, 4) == 0) random.int(u8) else random.uintLessThan(u8, 3);
        p.c.send(w.written()) catch return;
        while (p.event() catch return) |e| switch (e) {
            .login => |l| {
                // No proof was given.
                try expect(l.how != .key);
                p.s.answer(false) catch return;
            },
            .open => return error.LetIn,
            .channel => |c| switch (c) {
                .request => |r| p.s.channels.reply(&p.s.t, r.id, true) catch return,
                .data => |d| p.s.channels.consumed(&p.s.t, d.id, d.bytes.len) catch return,
                .extended_data => |d| p.s.channels.consumed(&p.s.t, d.id, d.bytes.len) catch return,
                else => {},
            },
            .disconnect => return,
        };
    }
}

test "arbitrary messages" {
    for (0..3000) |seed| try hostile(seed);
}
