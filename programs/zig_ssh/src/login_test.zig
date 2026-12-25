//! The client against a server that is written here, message by message, from RFC 4252, 4254 and
//! 4256: the server's side is raw payloads.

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
    c: ssh.Client,
    s: ssh.Transport,
    buf: [40000]u8 = undefined,

    fn init(p: *Pair) !void {
        p.random = .{ .seed = 1 };
        p.host = try .fromSeed(@splat(7));
        p.c = try .init(gpa, .{ .entropy = p.random.entropy(), .methods = &.{.curve25519_sha256} }, "me");
        errdefer p.c.deinit();
        p.s = try .init(gpa, .server, .{ .entropy = p.random.entropy(), .host_key = p.host.signer() });
    }

    fn deinit(p: *Pair) void {
        p.c.deinit();
        p.s.deinit();
    }

    fn event(p: *Pair) !?ssh.client.Event {
        while (true) {
            if (try p.c.next()) |e| return e;
            if (helpers.move(&p.s, &p.c.t, 1 << 20) == 0) return null;
        }
    }

    /// What the client said, without what the transport deals with.
    fn heard(p: *Pair) !?[]const u8 {
        while (true) {
            if (try p.s.next()) |e| switch (e) {
                .message => |m| return m,
                .disconnect => return error.Disconnected,
                else => continue,
            };
            if (helpers.move(&p.c.t, &p.s, 1 << 20) == 0) return null;
        }
    }

    fn say(p: *Pair, parts: anytype) !void {
        var w: ssh.wire.Writer = .init(&p.buf);
        try put(&w, parts);
        try p.s.send(w.written());
    }

    fn expectHeard(p: *Pair, parts: anytype) !void {
        var buf: [40000]u8 = undefined;
        var w: ssh.wire.Writer = .init(&buf);
        try put(&w, parts);
        try expectEqualSlices(u8, w.written(), (try p.heard()) orelse return error.Silence);
    }

    fn expectBroken(p: *Pair, parts: anytype) !void {
        try p.say(parts);
        try expectError(error.ProtocolError, p.event());
    }

    /// Up to the answer to "none".
    fn toLogin(p: *Pair) !void {
        for (0..6) |_| {
            _ = helpers.move(&p.c.t, &p.s, 1 << 20);
            while (try p.s.next()) |e| switch (e) {
                .message => |m| {
                    try expectEqualSlices(u8, "\x05\x00\x00\x00\x0cssh-userauth", m);
                    try p.say(.{ @as(u8, 6), "ssh-userauth" });
                    try expectEqual(null, try p.event());
                    return p.expectHeard(.{ @as(u8, 50), "me", "ssh-connection", "none" });
                },
                else => {},
            };
            _ = helpers.move(&p.s, &p.c.t, 1 << 20);
            while (try p.c.next()) |e| if (e == .host_key) try p.c.acceptHostKey();
        }
        return error.NoLogin;
    }

    fn toOpen(p: *Pair) !void {
        try p.toLogin();
        p.s.setAuthenticated();
        try p.say(.{@as(u8, 52)});
        try expectEqual(.open, (try p.event()).?);
    }

    /// The client's channel 0 is the server's 77.
    fn toSession(p: *Pair, window: u32, most: u32) !void {
        try p.toOpen();
        try expectEqual(0, try p.c.channels.openSession(&p.c.t));
        try p.expectHeard(.{ @as(u8, 90), "session", 0, ssh.channels.window, ssh.channels.max_data });
        try p.say(.{ @as(u8, 91), 0, 77, window, most });
        try expectEqual(0, (try p.event()).?.channel.opened);
    }
};

test "a key, asked first and then signed with" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.toLogin();
    try p.say(.{ @as(u8, 51), "publickey,password", false });
    const login = (try p.event()).?.login;
    try expect(login.methods.contains("publickey") and !login.partial);
    const key: ssh.keys.PrivateKey = try .fromSeed(@splat(3));
    const blob = key.publicKey().blob();
    try p.c.offerKey(key.publicKey());
    // One thing at a time.
    try expectError(error.ProtocolError, p.c.password("x"));
    try p.expectHeard(.{ @as(u8, 50), "me", "ssh-connection", "publickey", false, "ssh-ed25519", &blob });
    try p.say(.{ @as(u8, 60), "ssh-ed25519", &blob });
    const to_sign = (try p.event()).?.sign;
    // RFC 4252 section 7.
    var buf: [512]u8 = undefined;
    var w: ssh.wire.Writer = .init(&buf);
    try put(&w, .{ &p.s.session_id.?, @as(u8, 50), "me", "ssh-connection", "publickey", true, "ssh-ed25519", &blob });
    try expectEqualSlices(u8, w.written(), to_sign);
    const sig = try key.signer().sign(to_sign);
    try p.c.signature(sig);
    try expectError(error.ProtocolError, p.c.signature(sig));
    try p.expectHeard(.{ @as(u8, 50), "me", "ssh-connection", "publickey", true, "ssh-ed25519", &blob, &ssh.keys.signatureBlob(sig) });
    // Right, and not enough.
    try p.say(.{ @as(u8, 51), "password", true });
    try expect((try p.event()).?.login.partial);
    try p.c.password("secret");
    try p.expectHeard(.{ @as(u8, 50), "me", "ssh-connection", "password", false, "secret" });
    try p.say(.{@as(u8, 52)});
    try expectEqual(.open, (try p.event()).?);
}

test "questions" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.toLogin();
    try p.say(.{ @as(u8, 53), "banner", "" });
    try expectEqualStrings("banner", (try p.event()).?.banner);
    try p.say(.{ @as(u8, 51), "keyboard-interactive", false });
    _ = try p.event();
    try p.c.interactive();
    try p.expectHeard(.{ @as(u8, 50), "me", "ssh-connection", "keyboard-interactive", "", "" });
    try p.say(.{ @as(u8, 60), "name", "instruction", "", 2, "One: ", true, "Two: ", false });
    var q = (try p.event()).?.questions;
    try expectEqual(2, q.count);
    const first = q.next().?;
    try expectEqualStrings("One: ", first.text);
    try expect(first.echo);
    try expect(!q.next().?.echo);
    try expectEqual(null, q.next());
    try expectError(error.ProtocolError, p.c.answer(&.{"1"}));
    try p.c.answer(&.{ "1", "2" });
    try p.expectHeard(.{ @as(u8, 61), 2, "1", "2" });
    try p.say(.{ @as(u8, 60), "", "", "", 0 });
    try expectEqual(0, (try p.event()).?.questions.count);
    try p.c.answer(&.{});
    try p.expectHeard(.{ @as(u8, 61), 0 });
    try p.say(.{@as(u8, 52)});
    try expectEqual(.open, (try p.event()).?);
}

const Before = enum { none, login, offer, sign, password, questions, answers };

fn brokenLogin(before: Before, parts: anytype) !void {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.toLogin();
    const key: ssh.keys.PrivateKey = try .fromSeed(@splat(3));
    if (before != .none) {
        try p.say(.{ @as(u8, 51), "publickey", false });
        _ = try p.event();
    }
    switch (before) {
        .none, .login => {},
        .offer, .sign => try p.c.offerKey(key.publicKey()),
        .password => try p.c.password("x"),
        .questions, .answers => try p.c.interactive(),
    }
    if (before == .sign) {
        try p.say(.{ @as(u8, 60), "ssh-ed25519", &key.publicKey().blob() });
        try expect((try p.event()).? == .sign);
    }
    if (before == .answers) {
        try p.say(.{ @as(u8, 60), "", "", "", 1, "x", true });
        try expect((try p.event()).? == .questions);
    }
    try p.expectBroken(parts);
}

test "a server out of step" {
    const other: ssh.keys.PrivateKey = try .fromSeed(@splat(4));
    // Success when nothing has been asked for, or while it is our turn.
    try brokenLogin(.login, .{@as(u8, 52)});
    try brokenLogin(.sign, .{@as(u8, 52)});
    try brokenLogin(.answers, .{@as(u8, 52)});
    try brokenLogin(.login, .{ @as(u8, 51), "password", false });
    // It wants a signature with a key that was not offered.
    try brokenLogin(.offer, .{ @as(u8, 60), "ssh-ed25519", &other.publicKey().blob() });
    try brokenLogin(.offer, .{ @as(u8, 60), "ssh-rsa", &(try ssh.keys.PrivateKey.fromSeed(@splat(3))).publicKey().blob() });
    // 60 means nothing after "none".
    try brokenLogin(.none, .{ @as(u8, 60), "ssh-ed25519", &other.publicKey().blob() });
    // Channels before the login is done.
    try brokenLogin(.none, .{ @as(u8, 90), "session", 0, 0, 0 });
    try brokenLogin(.none, .{ @as(u8, 80), "x", false });
    try brokenLogin(.questions, .{ @as(u8, 60), "", "", "", 33 });
}

test "a password that is too old" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.toLogin();
    try p.say(.{ @as(u8, 51), "password", false });
    _ = try p.event();
    try p.c.password("x");
    try p.say(.{ @as(u8, 60), "too old", "" });
    try expectEqualStrings("too old", (try p.event()).?.password_expired);
}

test "the length of a password does not show" {
    var sizes: [3]usize = undefined;
    for ([_][]const u8{ "a", "fifteen letters", "a rather longer passphrase" }, &sizes) |text, *size| {
        var p: Pair = undefined;
        try p.init();
        defer p.deinit();
        try p.toLogin();
        try p.say(.{ @as(u8, 51), "password", false });
        _ = try p.event();
        try p.c.password(text);
        size.* = p.c.t.pendingOutput().len;
    }
    try expectEqual(sizes[0], sizes[1]);
    try expectEqual(sizes[0], sizes[2]);
}

test "a session" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.toSession(10, 4);
    const ch = &p.c.channels;
    const t = &p.c.t;
    // RFC 4254 section 6.2 to 6.7, with the peer's number for the channel.
    try ch.send(t, 0, .{ .pty = .{ .term = "vt100", .columns = 80, .rows = 24, .width = 640, .height = 480, .modes = "\x00" } });
    try p.expectHeard(.{ @as(u8, 98), 77, "pty-req", true, "vt100", 80, 24, 640, 480, "\x00" });
    try ch.send(t, 0, .{ .env = .{ .name = "LANG", .value = "C" } });
    try p.expectHeard(.{ @as(u8, 98), 77, "env", true, "LANG", "C" });
    try ch.send(t, 0, .{ .exec = "ls" });
    try p.expectHeard(.{ @as(u8, 98), 77, "exec", true, "ls" });
    try ch.send(t, 0, .{ .window_change = .{ .columns = 81, .rows = 25, .width = 0, .height = 0 } });
    try p.expectHeard(.{ @as(u8, 98), 77, "window-change", false, 81, 25, 0, 0 });
    // Answers come in the order of the questions.
    try p.say(.{ @as(u8, 99), 0 });
    try p.say(.{ @as(u8, 100), 0 });
    try p.say(.{ @as(u8, 99), 0 });
    for ([_]ssh.channels.Asked{ .pty, .env, .exec }, [_]bool{ true, false, true }) |asked, ok| {
        const r = (try p.event()).?.channel.reply;
        try expectEqual(asked, r.asked);
        try expectEqual(ok, r.ok);
    }
    // No more than the window, and no more than a packet may hold.
    try expectEqual(10, try ch.write(t, 0, "0123456789abcdef"));
    try expectEqual(0, try ch.write(t, 0, "abcdef"));
    for ([_][]const u8{ "0123", "4567", "89" }) |text| try p.expectHeard(.{ @as(u8, 94), 77, text });
    try p.say(.{ @as(u8, 93), 0, 3 });
    try expectEqual(null, try p.event());
    try expectEqual(3, try ch.write(t, 0, "abcdef"));
    try p.expectHeard(.{ @as(u8, 94), 77, "abc" });

    try p.say(.{ @as(u8, 94), 0, "out" });
    try expectEqualStrings("out", (try p.event()).?.channel.data.bytes);
    try p.say(.{ @as(u8, 95), 0, 1, "err" });
    try expectEqual(1, (try p.event()).?.channel.extended_data.kind);
    try p.say(.{ @as(u8, 98), 0, "exit-status", false, 7 });
    try expectEqual(7, (try p.event()).?.channel.request.request.exit_status);
    // Unknown requests are refused if they want an answer.
    try p.say(.{ @as(u8, 98), 0, "x@example.com", true });
    try p.say(.{ @as(u8, 80), "hostkeys-00@openssh.com", true });
    try expectEqual(null, try p.event());
    try p.expectHeard(.{ @as(u8, 100), 77 });
    try p.expectHeard(.{@as(u8, 82)});
    // A client opens nothing for its server.
    try p.say(.{ @as(u8, 90), "forwarded-tcpip", 5, 100, 100 });
    try expectEqual(null, try p.event());
    try p.expectHeard(.{ @as(u8, 92), 5, 1, "not allowed", "" });

    try ch.sendEof(t, 0);
    try p.expectHeard(.{ @as(u8, 96), 77 });
    try expectError(error.NoChannel, ch.write(t, 0, "x"));
    try p.say(.{ @as(u8, 96), 0 });
    try expectEqual(0, (try p.event()).?.channel.eof);
    try p.say(.{ @as(u8, 97), 0 });
    try expectEqual(0, (try p.event()).?.channel.closed);
    try p.expectHeard(.{ @as(u8, 97), 77 });
    try expectError(error.NoChannel, ch.sendEof(t, 0));
}

test "the window opens as data is dealt with" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.toSession(0, 100);
    const block: [ssh.channels.max_data]u8 = @splat('x');
    const all = ssh.channels.window / block.len;
    for (0..all) |_| {
        try p.say(.{ @as(u8, 94), 0, &block });
        _ = (try p.event()).?.channel.data;
    }
    try expectEqual(null, try p.heard());
    // Half of the window: now it is worth a message.
    try p.c.channels.consumed(&p.c.t, 0, ssh.channels.window / 2 - 1);
    try expectEqual(null, try p.heard());
    try p.c.channels.consumed(&p.c.t, 0, 1);
    try p.expectHeard(.{ @as(u8, 93), 77, ssh.channels.window / 2 });
    for (0..all / 2) |_| {
        try p.say(.{ @as(u8, 94), 0, &block });
        _ = (try p.event()).?.channel.data;
    }
    try p.expectBroken(.{ @as(u8, 94), 0, "x" });
}

test "signs of life" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.toOpen();
    for (0..3) |_| try expect(try p.c.channels.keepalive(&p.c.t));
    try expect(!try p.c.channels.keepalive(&p.c.t));
    try p.expectHeard(.{ @as(u8, 80), "keepalive@openssh.com", true });
    try p.say(.{@as(u8, 82)});
    try expectEqual(.alive, (try p.event()).?.channel);
    try expect(try p.c.channels.keepalive(&p.c.t));
}

fn brokenSession(parts: anytype) !void {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.toSession(100, 100);
    try p.expectBroken(parts);
}

test "a server that breaks the rules of channels" {
    // No such channel.
    try brokenSession(.{ @as(u8, 94), 1, "x" });
    try brokenSession(.{ @as(u8, 97), 0xffff_ffff });
    // Opened twice.
    try brokenSession(.{ @as(u8, 91), 0, 78, 1, 1 });
    try brokenSession(.{ @as(u8, 92), 0, 1, "", "" });
    // Answers to nothing.
    try brokenSession(.{ @as(u8, 99), 0 });
    try brokenSession(.{ @as(u8, 100), 0 });
    try brokenSession(.{@as(u8, 81)});
    try brokenSession(.{@as(u8, 82)});
    // More window than there are numbers for.
    try brokenSession(.{ @as(u8, 93), 0, 0xffff_ffff });
    // More than one message may hold.
    try brokenSession(.{ @as(u8, 94), 0, &@as([ssh.channels.max_data + 1]u8, @splat('x')) });
    // Logging in again.
    try brokenSession(.{@as(u8, 52)});

    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.toSession(100, 100);
    try p.say(.{ @as(u8, 96), 0 });
    _ = try p.event();
    try p.expectBroken(.{ @as(u8, 94), 0, "x" });
}

test "a session that is refused" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.toOpen();
    _ = try p.c.channels.openSession(&p.c.t);
    // Before it is open there is nothing to write to.
    try expectError(error.NoChannel, p.c.channels.write(&p.c.t, 0, "x"));
    try p.say(.{ @as(u8, 92), 0, 4, "no more", "" });
    const refused = (try p.event()).?.channel.open_failed;
    try expectEqual(4, refused.reason);
    try expectEqualStrings("no more", refused.text);
    for (0..10) |i| try expectEqual(i, try p.c.channels.openSession(&p.c.t));
    try expectError(error.TooMany, p.c.channels.openSession(&p.c.t));
}

/// Any bytes in messages of any number, in each state.
fn hostile(seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    switch (seed % 3) {
        0 => try p.toLogin(),
        1 => try p.toOpen(),
        else => try p.toSession(1000, 1000),
    }
    p.s.setAuthenticated();
    for (0..40) |_| {
        var buf: [300]u8 = undefined;
        const n = random.intRangeAtMost(usize, 1, buf.len);
        // Small numbers, so that lengths often fit.
        for (buf[0..n]) |*b| b.* = if (random.uintLessThan(u8, 4) == 0) random.int(u8) else random.uintLessThan(u8, 3);
        buf[0] = if (seed % 3 == 0) random.intRangeAtMost(u8, 50, 62) else random.intRangeAtMost(u8, 80, 101);
        const names = [_][]const u8{ "exit-status", "exit-signal", "signal", "pty-req" };
        if (n > 40 and random.boolean()) {
            const name = names[random.uintLessThan(usize, names.len)];
            buf[1..5].* = @splat(0);
            std.mem.writeInt(u32, buf[5..9], @intCast(name.len), .big);
            @memcpy(buf[9..][0..name.len], name);
        }
        p.s.send(buf[0..n]) catch return;
        while (p.event() catch return) |e| switch (e) {
            .channel => |c| switch (c) {
                .request => |r| p.c.channels.reply(&p.c.t, r.id, true) catch return,
                .data => |d| p.c.channels.consumed(&p.c.t, d.id, d.bytes.len) catch return,
                else => {},
            },
            .login => p.c.interactive() catch return,
            .questions => |questions| {
                var q = questions;
                var count: u32 = 0;
                while (q.next()) |_| count += 1;
                try expectEqual(q.count, count);
                p.c.answer((&@as([32][]const u8, @splat("x")))[0..count]) catch return;
            },
            else => {},
        };
    }
}

test "arbitrary messages" {
    for (0..3000) |seed| try hostile(seed);
}
