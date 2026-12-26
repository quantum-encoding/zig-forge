//! Attacks on the transport and the server, for as long as wanted, on every processor.
//!
//! zig-ssh-attack mitm|peer|login|served SECONDS [SEED]
//!
//! mitm: someone between two of our ends drops, repeats, swaps, makes up and damages packets.
//! What arrives must be the start of what was sent, and nothing may be missing unnoticed.
//! peer: an end with the right keys puts any message between those of an ordinary connection
//! that keeps changing its keys.
//! login: a client that sends login and channel messages in any order. Nobody comes in without
//! the caller's yes to a proof, and memory stays within bounds.
//! served: a server that sends the client such messages. What the client signs is a login of
//! this user in this session, data keeps to the window, and memory stays within bounds.

const std = @import("std");
const ssh = @import("zig_ssh");
const Transport = ssh.Transport;
const Message = ssh.transport.Message;

const Prng = struct {
    r: std.Random.DefaultPrng,

    fn entropy(p: *Prng) ssh.Entropy {
        return .{ .context = p, .fillFn = fill };
    }

    fn fill(context: ?*anyopaque, out: []u8) void {
        const p: *Prng = @ptrCast(@alignCast(context.?));
        p.r.random().bytes(out);
    }
};

/// Counts, and remembers the most there was.
const Counting = struct {
    child: std.mem.Allocator,
    now: usize = 0,
    most: usize = 0,

    fn allocator(c: *Counting) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(context: *anyopaque, n: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(context));
        const p = c.child.rawAlloc(n, a, ra) orelse return null;
        c.now += n;
        c.most = @max(c.most, c.now);
        return p;
    }

    fn free(context: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const c: *Counting = @ptrCast(@alignCast(context));
        c.now -= m.len;
        c.child.rawFree(m, a, ra);
    }
};

fn give(to: *Transport, bytes: []const u8) usize {
    const room = to.recvBuffer();
    const n = @min(room.len, bytes.len);
    @memcpy(room[0..n], bytes[0..n]);
    to.received(n);
    return n;
}

// ---- the one in the middle ----

/// Cuts what one end sends into its packets, with what only that end and we know.
const Cutter = struct {
    from: *Transport,
    state: ssh.cipher.State = .clear,
    sequence: u32 = 0,
    version: bool = false,

    fn next(c: *Cutter) ?[]const u8 {
        const out = c.from.pendingOutput();
        if (!c.version) {
            const end = std.mem.indexOfScalar(u8, out, '\n') orelse return null;
            c.version = true;
            return out[0 .. end + 1];
        }
        if (out.len < 4) return null;
        const whole = 4 + c.state.length(c.sequence, out[0..4].*) + c.state.tagLength();
        if (out.len < whole) return null;
        c.sequence +%= 1;
        if (c.state == .clear and out[5] == Message.newkeys) {
            c.state = c.from.tx.state;
            if (c.from.strict) c.sequence = 0;
        }
        return out[0..whole];
    }
};

const talk = 6;

/// Reads what came: it must be what the other end said, in order. False when the end gave up.
fn hear(t: *Transport, got: *u8) !bool {
    while (t.next() catch return false) |e| switch (e) {
        .host_key => t.acceptHostKey() catch return false,
        .ready => for (0..talk) |i| t.send(&.{ 80, @intCast(i) }) catch return false,
        .message => |m| {
            if (m.len != 2 or m[0] != 80 or m[1] != got.*) return error.WrongMessage;
            got.* += 1;
        },
        .disconnect => return false,
    };
    return true;
}

fn clearPacket(random: std.Random, buf: *[64]u8) []const u8 {
    const kinds = [_]u8{ 2, 3, 4, 7, 21, 192, 5, 30, 80, 20 };
    const kind = kinds[random.uintLessThan(usize, kinds.len)];
    const n: usize = switch (kind) {
        2, 3, 7, 192 => 5,
        4 => 10,
        21 => 1,
        else => random.intRangeAtMost(usize, 1, 24),
    };
    var padding = 8 - (5 + n) % 8;
    if (padding < 4) padding += 8;
    @memset(buf, 0);
    std.mem.writeInt(u32, buf[0..4], @intCast(1 + n + padding), .big);
    buf[4] = @intCast(padding);
    buf[5] = kind;
    return buf[0 .. 5 + n + padding];
}

fn mitm(gpa: std.mem.Allocator, seed: u64) !bool {
    var ours: std.Random.DefaultPrng = .init(seed);
    const random = ours.random();
    var a: Prng = .{ .r = .init(~seed) };
    const host: ssh.keys.PrivateKey = try .fromSeed(@splat(7));
    const ciphers: []const ssh.cipher.Cipher = if (random.boolean()) &.{.chacha20_poly1305} else &.{.aes256_gcm};
    var client: Transport = try .init(gpa, .client, .{ .entropy = a.entropy(), .methods = &.{.curve25519_sha256}, .ciphers = ciphers });
    defer client.deinit();
    var server: Transport = try .init(gpa, .server, .{ .entropy = a.entropy(), .host_key = host.signer(), .ciphers = ciphers });
    defer server.deinit();
    const ends = [2]*Transport{ &client, &server };
    var cut = [2]Cutter{ .{ .from = &client }, .{ .from = &server } };
    var got = [2]u8{ 0, 0 };
    var alive = [2]bool{ true, true };
    var kept: [2]std.ArrayList(u8) = .{ .empty, .empty };
    defer for (&kept) |*k| k.deinit(gpa);
    // Which packets are touched, of about two dozen; up to three, so that one can hide another.
    var plan: u64 = 0;
    for (0..random.uintAtMost(usize, 3)) |_| plan |= @as(u64, 1) << random.uintLessThan(u6, 24);
    var edits: u32 = 0;
    var number: u6 = 0;
    for (0..40) |_| for (0..2) |i| {
        const to = 1 - i;
        while (cut[i].next()) |p| {
            var copy: [4096]u8 = undefined;
            const packet = copy[0..p.len];
            @memcpy(packet, p);
            ends[i].sent(p.len);
            const touch = plan >> number & 1 == 1;
            number +|= 1;
            if (touch) {
                var made: [64]u8 = undefined;
                edits += 1;
                switch (random.uintLessThan(u8, 6)) {
                    0 => continue,
                    1 => _ = give(ends[to], packet),
                    2 => {
                        try kept[i].appendSlice(gpa, packet);
                        continue;
                    },
                    3, 4 => _ = give(ends[to], clearPacket(random, &made)),
                    else => packet[random.uintLessThan(usize, packet.len)] ^= @as(u8, 1) << random.int(u3),
                }
            }
            _ = give(ends[to], packet);
            _ = give(ends[to], kept[i].items);
            kept[i].clearRetainingCapacity();
            if (alive[to]) alive[to] = try hear(ends[to], &got[to]);
        }
        if (alive[to]) alive[to] = try hear(ends[to], &got[to]);
    };
    if (edits == 0 and (got[0] != talk or got[1] != talk)) return error.DoesNotWork;
    // What an end takes proves that all before it came as it was sent, the server's extensions
    // among it.
    if (got[0] != 0 and client.server_takes_ed25519 == null) return error.ExtensionsCutOff;
    if (got[0] != 0 or got[1] != 0) {
        if (!client.strict or !server.strict) return error.NotStrict;
        if (!std.mem.eql(u8, &client.session_id.?, &server.session_id.?)) return error.TwoSessions;
    }
    return edits != 0 and got[0] + got[1] != 0;
}

// ---- a peer with the right keys ----

/// Sends a payload under the current keys, whatever our transport thinks of it.
fn force(t: *Transport, gpa: std.mem.Allocator, payload: []const u8) !void {
    const block = t.tx.state.blockLength();
    const tag = t.tx.state.tagLength();
    const counted = 1 + payload.len + @as(usize, if (tag == 0) 4 else 0);
    var padding = block - counted % block;
    if (padding < 4) padding += block;
    const length = 1 + payload.len + padding;
    const p = try t.out.addManyAsSlice(gpa, 4 + length + tag);
    std.mem.writeInt(u32, p[0..4], @intCast(length), .big);
    p[4] = @intCast(padding);
    @memcpy(p[5..][0..payload.len], payload);
    @memset(p[5 + payload.len ..][0..padding], 0);
    if (tag != 0) t.tx.state.seal(t.tx.sequence, p[0 .. 4 + length], p[4 + length ..][0..16]);
    t.tx.sequence +%= 1;
    t.tx.packets += 1;
}

fn anyMessage(random: std.Random, buf: []u8) []u8 {
    const kinds = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 20, 21, 30, 31, 34, 50, 51, 52, 60, 80, 90, 94, 100, 128, 192, 193, 255, 0 };
    const n = random.intRangeAtMost(usize, 1, if (random.uintLessThan(u8, 20) == 0) buf.len else 80);
    for (buf[0..n]) |*b| b.* = if (random.uintLessThan(u8, 4) == 0) random.int(u8) else 0;
    buf[0] = kinds[random.uintLessThan(usize, kinds.len)];
    if (n >= 5 and random.uintLessThan(u8, 3) != 0) std.mem.writeInt(u32, buf[1..5], @intCast(n - 5), .big);
    return buf[0..n];
}

fn peer(gpa: std.mem.Allocator, seed: u64) !bool {
    var ours: std.Random.DefaultPrng = .init(seed);
    const random = ours.random();
    var a: Prng = .{ .r = .init(~seed) };
    const host: ssh.keys.PrivateKey = try .fromSeed(@splat(7));
    const bad = random.uintLessThan(usize, 2);
    const limit = 256 << 10;
    var client: Transport = try .init(gpa, .client, .{ .entropy = a.entropy(), .methods = &.{.curve25519_sha256}, .rekey_packets = random.intRangeAtMost(u32, 2, 30), .max_output = limit });
    defer client.deinit();
    var server: Transport = try .init(gpa, .server, .{ .entropy = a.entropy(), .host_key = host.signer(), .rekey_packets = 40, .max_output = limit });
    defer server.deinit();
    const ends = [2]*Transport{ &client, &server };
    const victim = ends[1 - bad];
    const known = random.boolean();
    var said: [2]u32 = .{ 0, 0 };
    var heard: [2]u32 = .{ 0, 0 };
    var id: ?[32]u8 = null;
    var renewed = false;
    var buf: [33000]u8 = undefined;
    for (0..200) |round| {
        const i = round & 1;
        const t = ends[i];
        const to = ends[1 - i];
        if (t.open) for (0..random.uintLessThan(usize, 4)) |_| {
            var m: [6]u8 = .{ 99, @intCast(i), 0, 0, 0, 0 };
            std.mem.writeInt(u32, m[2..6], said[i], .big);
            t.send(&m) catch return renewed;
            said[i] += 1;
        };
        if (i == bad and random.uintLessThan(u8, 30) == 0) try force(t, gpa, anyMessage(random, &buf));
        const out = t.pendingOutput();
        t.sent(give(to, out[0..random.intRangeAtMost(usize, out.len / 2, out.len)]));
        while (to.next() catch return renewed) |e| switch (e) {
            .host_key => to.acceptHostKey() catch return renewed,
            .ready => if (known) to.setAuthenticated(),
            .message => |m| if (m.len == 6 and m[0] == 99 and m[1] == i) {
                if (std.mem.readInt(u32, m[2..6], .big) != heard[1 - i]) return error.OutOfOrder;
                heard[1 - i] += 1;
            },
            .disconnect => return renewed,
        };
        if (heard[0] > 40 and heard[1] > 40) renewed = true;
        if (victim.session_id) |now| {
            if (id) |before| if (!std.mem.eql(u8, &before, &now)) return error.SessionChanged;
            id = now;
        }
        if (victim.pendingOutput().len > limit + 40_000 or victim.held.items.len > limit) return error.TooMuchOutput;
    }
    return renewed;
}

// ---- a client of the server ----

const users = [_][]const u8{ "me", "root", "", "m\x00e", "\x1b[2J" };
const requests = [_][]const u8{ "pty-req", "env", "shell", "exec", "subsystem", "window-change", "signal", "exit-status" };

fn clientMessage(random: std.Random, w: *ssh.wire.Writer, session: *const [32]u8, good: *const ssh.keys.PrivateKey, other: *const ssh.keys.PrivateKey) !void {
    const filler: [32768]u8 = @splat(0);
    const user = users[if (random.uintLessThan(u8, 8) == 0) random.uintLessThan(usize, users.len) else 0];
    const channel = if (random.uintLessThan(u8, 6) == 0) random.int(u32) else random.uintLessThan(u32, 3);
    switch (random.uintLessThan(u8, 20)) {
        0 => {
            try w.byte(5);
            try w.string("ssh-userauth");
        },
        1 => {
            var buf: [3000]u8 = undefined;
            try w.bytes(anyMessage(random, &buf));
        },
        2, 3 => {
            try w.byte(50);
            try w.string(user);
            try w.string("ssh-connection");
            try w.string(if (random.boolean()) "none" else "password");
            if (random.boolean()) {
                try w.boolean(random.uintLessThan(u8, 4) == 0);
                try w.string("guess");
            }
        },
        4, 5, 6 => {
            const key = if (random.uintLessThan(u8, 6) == 0) good else other;
            const signs = if (random.uintLessThan(u8, 4) == 0) good else key;
            const proof = random.boolean();
            const from = w.pos;
            try w.byte(50);
            try w.string(user);
            try w.string("ssh-connection");
            try w.string("publickey");
            try w.boolean(proof);
            try w.string("ssh-ed25519");
            try w.string(&key.publicKey().blob());
            if (proof) {
                var buf: [512]u8 = undefined;
                var s: ssh.wire.Writer = .init(&buf);
                try s.string(session);
                if (random.uintLessThan(u8, 4) == 0) buf[10] ^= 1;
                try s.bytes(w.buf[from..w.pos]);
                try w.string(&ssh.keys.signatureBlob(try signs.signer().sign(s.written())));
            }
        },
        7, 8 => {
            try w.byte(90);
            try w.string(if (random.uintLessThan(u8, 5) == 0) "direct-tcpip" else "session");
            for (0..3) |_| try w.int(if (random.boolean()) random.int(u32) else 50_000);
        },
        9, 10, 11 => {
            const stderr = random.boolean();
            try w.byte(if (stderr) 95 else 94);
            try w.int(channel);
            if (stderr) try w.int(1);
            try w.string(filler[0..random.uintLessThan(usize, filler.len)]);
        },
        12, 13, 14 => {
            try w.byte(98);
            try w.int(channel);
            const kind = random.uintLessThan(usize, requests.len);
            try w.string(requests[kind]);
            try w.boolean(random.boolean());
            // As the request has them, or not.
            const like: usize = if (random.uintLessThan(u8, 5) == 0) random.uintLessThan(usize, requests.len) else kind;
            const strings = [_]u8{ 1, 2, 0, 1, 1, 0, 1, 0 };
            const numbers = [_]u8{ 4, 0, 0, 0, 0, 4, 0, 1 };
            for (0..strings[like]) |_| try w.string("x");
            for (0..numbers[like]) |_| try w.int(random.uintLessThan(u32, 300));
            if (like == 0) try w.string("");
        },
        15 => {
            try w.byte(93);
            try w.int(channel);
            try w.int(random.int(u32) >> random.int(u5));
        },
        16, 17 => {
            try w.byte(random.intRangeAtMost(u8, 96, 100));
            try w.int(channel);
        },
        else => {
            try w.byte(192);
            try w.string(filler[0..random.uintLessThan(usize, 30_000)]);
        },
    }
}

fn rightProof(w: *ssh.wire.Writer, session: *const [32]u8, key: *const ssh.keys.PrivateKey) !void {
    try w.string(session);
    try w.byte(50);
    for ([_][]const u8{ "me", "ssh-connection", "publickey" }) |text| try w.string(text);
    try w.boolean(true);
    try w.string("ssh-ed25519");
    try w.string(&key.publicKey().blob());
    try w.string(&ssh.keys.signatureBlob(try key.signer().sign(w.written())));
    // The session id is signed and not sent.
    std.mem.copyForwards(u8, w.buf, w.written()[36..]);
    w.pos -= 36;
}

fn login(child: std.mem.Allocator, seed: u64) !bool {
    var ours: std.Random.DefaultPrng = .init(seed);
    const random = ours.random();
    var counting: Counting = .{ .child = child };
    var a: Prng = .{ .r = .init(~seed) };
    const host: ssh.keys.PrivateKey = try .fromSeed(@splat(7));
    const good: ssh.keys.PrivateKey = try .fromSeed(@splat(3));
    const other: ssh.keys.PrivateKey = try .fromSeed(@splat(4));
    var c: Transport = try .init(child, .client, .{ .entropy = a.entropy(), .methods = &.{.curve25519_sha256}, .max_output = 64 << 20 });
    defer c.deinit();
    var s: ssh.Server = try .init(counting.allocator(), .{ .transport = .{ .entropy = a.entropy(), .host_key = host.signer(), .max_output = 1 << 20 }, .passwords = random.boolean() });
    defer s.deinit();
    const reads = random.uintLessThan(u8, 4) != 0;
    // Straight in, for what comes after.
    const straight = random.boolean();
    var proved = false;
    var open = false;
    var sessions: u32 = 0;
    var buf: [40_000]u8 = undefined;
    for (0..400) |round| {
        if (c.open) {
            var w: ssh.wire.Writer = .init(&buf);
            if (s.stage == .transport and random.uintLessThan(u8, 10) != 0) {
                try w.byte(5);
                try w.string("ssh-userauth");
            } else if (straight and s.stage == .login) {
                try rightProof(&w, &c.session_id.?, &good);
            } else try clientMessage(random, &w, &c.session_id.?, &good, &other);
            if (open and random.uintLessThan(u8, 40) == 0) {
                c.setAuthenticated();
                c.rekey() catch {};
            }
            if (random.uintLessThan(u8, 60) == 0) try force(&c, child, w.written()) else c.send(w.written()) catch return open;
        }
        while (c.pendingOutput().len != 0) {
            const n = give(&s.t, c.pendingOutput());
            c.sent(n);
            while (s.next() catch return open) |e| switch (e) {
                .login => |l| {
                    if (open) return error.LoginAfterLogin;
                    const yes = switch (l.how) {
                        .key_offer => true,
                        .key => |k| k.eql(good.publicKey()) and std.mem.eql(u8, l.user, "me"),
                        .password => false,
                    };
                    proved = proved or (yes and l.how == .key);
                    s.answer(yes) catch return open;
                },
                .open => {
                    if (!proved or open) return error.LetIn;
                    if (!std.mem.eql(u8, s.user(), "me")) return error.WrongUser;
                    open = true;
                },
                .channel => |x| {
                    if (!open) return error.ChannelBeforeLogin;
                    switch (x) {
                        .opened => |id| {
                            sessions += 1;
                            if (sessions > 10) return error.TooManySessions;
                            _ = s.channels.write(&s.t, id, buf[0..random.uintLessThan(usize, buf.len)]) catch return open;
                        },
                        .closed => sessions -= 1,
                        .request => |r| s.channels.reply(&s.t, r.id, random.boolean()) catch return open,
                        .data => |d| if (random.boolean()) s.channels.consumed(&s.t, d.id, d.bytes.len) catch return open,
                        .extended_data => |d| s.channels.consumed(&s.t, d.id, d.bytes.len) catch return open,
                        else => {},
                    }
                },
                .disconnect => return open,
            };
            if (counting.most > 5 << 20) return error.TooMuchMemory;
            if (n == 0) break;
        }
        if (reads or !c.open or round < 10) {
            s.t.sent(give(&c, s.t.pendingOutput()));
            while (c.next() catch return open) |e| switch (e) {
                .host_key => c.acceptHostKey() catch return open,
                .disconnect => return open,
                else => {},
            };
        }
    }
    return open;
}

// ---- a server of the client ----

fn serverMessage(random: std.Random, w: *ssh.wire.Writer, stage: usize, offered: ?ssh.keys.PublicKey) !void {
    const filler: [32768]u8 = @splat('a');
    const channel = if (random.uintLessThan(u8, 8) == 0) random.int(u32) else random.uintLessThan(u32, 2);
    // Mostly what fits the stage.
    const kind = if (random.uintLessThan(u8, 12) == 0) random.uintLessThan(u8, 14) else if (stage < 2) 0 else if (stage == 2) random.uintLessThan(u8, 5) else 5 + random.uintLessThan(u8, 9);
    switch (kind) {
        0 => {
            try w.byte(6);
            try w.string("ssh-userauth");
        },
        1 => {
            try w.byte(51);
            try w.string("publickey,password,keyboard-interactive");
            try w.boolean(random.uintLessThan(u8, 5) == 0);
        },
        2 => try w.byte(if (random.uintLessThan(u8, 3) == 0) 52 else 51),
        3 => {
            try w.byte(60);
            switch (random.uintLessThan(u8, 3)) {
                0 => if (offered) |k| {
                    try w.string("ssh-ed25519");
                    var blob = k.blob();
                    if (random.uintLessThan(u8, 5) == 0) blob[30] ^= 1;
                    try w.string(&blob);
                },
                1 => {
                    try w.string("too old");
                    try w.string("");
                },
                else => {
                    const n = random.uintLessThan(u32, 40);
                    for (0..3) |_| try w.string("\x1b[2J");
                    try w.int(if (random.uintLessThan(u8, 5) == 0) random.int(u32) else n);
                    for (0..n) |_| {
                        try w.string("Passphrase: ");
                        try w.boolean(random.boolean());
                    }
                },
            }
        },
        4 => {
            try w.byte(53);
            try w.string(filler[0..random.uintLessThan(usize, 5000)]);
            try w.string("");
        },
        5 => {
            try w.byte(91);
            try w.int(channel);
            try w.int(random.int(u32));
            try w.int(random.int(u32) >> random.int(u5));
            try w.int(random.int(u32) >> random.int(u5));
        },
        6 => {
            try w.byte(90);
            try w.string(if (random.boolean()) "session" else "forwarded-tcpip");
            for (0..3) |_| try w.int(random.int(u32));
        },
        7, 8, 9 => {
            const stderr = random.boolean();
            try w.byte(if (stderr) 95 else 94);
            try w.int(channel);
            if (stderr) try w.int(if (random.uintLessThan(u8, 6) == 0) random.int(u32) else 1);
            try w.string(filler[0..random.uintAtMost(usize, filler.len)]);
        },
        10 => {
            try w.byte(93);
            try w.int(channel);
            try w.int(random.int(u32) >> random.int(u5));
        },
        11 => {
            try w.byte(98);
            try w.int(channel);
            const status = random.boolean();
            try w.string(if (status) "exit-status" else "exit-signal");
            try w.boolean(random.uintLessThan(u8, 4) == 0);
            if (status) try w.int(random.int(u32)) else {
                try w.string("KILL");
                try w.boolean(true);
                try w.string("\x07");
                try w.string("");
            }
        },
        12 => {
            try w.byte(random.intRangeAtMost(u8, 96, 100));
            try w.int(channel);
        },
        else => {
            var buf: [3000]u8 = undefined;
            try w.bytes(anyMessage(random, &buf));
        },
    }
}

fn served(child: std.mem.Allocator, seed: u64) !bool {
    var ours: std.Random.DefaultPrng = .init(seed);
    const random = ours.random();
    var counting: Counting = .{ .child = child };
    var a: Prng = .{ .r = .init(~seed) };
    const host: ssh.keys.PrivateKey = try .fromSeed(@splat(7));
    const mine: ssh.keys.PrivateKey = try .fromSeed(@splat(3));
    var s: Transport = try .init(child, .server, .{ .entropy = a.entropy(), .host_key = host.signer(), .max_output = 64 << 20 });
    defer s.deinit();
    var c: ssh.Client = try .init(counting.allocator(), .{ .entropy = a.entropy(), .methods = &.{.curve25519_sha256}, .max_output = 1 << 20 }, "me");
    defer c.deinit();
    var offered: ?ssh.keys.PublicKey = null;
    var open = false;
    var session: ?ssh.channels.Id = null;
    var got: usize = 0;
    var given: usize = 0;
    var buf: [40_000]u8 = undefined;
    for (0..400) |_| {
        if (s.open) {
            var w: ssh.wire.Writer = .init(&buf);
            try serverMessage(random, &w, @backingInt(c.stage), offered);
            if (w.pos != 0) {
                if (random.uintLessThan(u8, 80) == 0) try force(&s, child, w.written()) else s.send(w.written()) catch return open;
            }
        }
        while (s.pendingOutput().len != 0) {
            const n = give(&c.t, s.pendingOutput());
            s.sent(n);
            while (c.next() catch return open) |e| switch (e) {
                .host_key => |k| {
                    if (!k.eql(host.publicKey())) return error.WrongHostKey;
                    c.acceptHostKey() catch return open;
                },
                .login => switch (random.uintLessThan(u8, 3)) {
                    0 => {
                        offered = mine.publicKey();
                        c.offerKey(offered.?) catch return open;
                    },
                    1 => c.password("secret") catch return open,
                    else => c.interactive() catch return open,
                },
                .sign => |bytes| {
                    var want: [200]u8 = undefined;
                    var w: ssh.wire.Writer = .init(&want);
                    try w.string(&s.session_id.?);
                    try w.byte(50);
                    for ([_][]const u8{ "me", "ssh-connection", "publickey" }) |text| try w.string(text);
                    try w.boolean(true);
                    try w.string("ssh-ed25519");
                    try w.string(&mine.publicKey().blob());
                    if (!std.mem.eql(u8, bytes, w.written())) return error.SignsSomethingElse;
                    c.signature(try mine.signer().sign(bytes)) catch return open;
                },
                .questions => |asked| {
                    var q = asked;
                    var n_asked: usize = 0;
                    while (q.next()) |_| n_asked += 1;
                    if (n_asked != q.count) return error.QuestionsLost;
                    const answers: [40][]const u8 = @splat("no");
                    c.answer(answers[0..n_asked]) catch return open;
                },
                .password_expired, .banner => {},
                .open => {
                    if (open) return error.OpenTwice;
                    open = true;
                    session = c.channels.openSession(&c.t) catch return open;
                    given = ssh.channels.window;
                },
                .channel => |x| {
                    if (!open) return error.ChannelBeforeLogin;
                    switch (x) {
                        .opened => |id| {
                            if (id != session.?) return error.OpenedByTheServer;
                            c.channels.send(&c.t, id, .{ .exec = "ls" }) catch return open;
                            _ = c.channels.write(&c.t, id, buf[0..random.uintLessThan(usize, buf.len)]) catch return open;
                        },
                        inline .data, .extended_data => |d| {
                            got += d.bytes.len;
                            if (got > given) return error.MoreThanTheWindow;
                            if (random.boolean()) {
                                c.channels.consumed(&c.t, d.id, d.bytes.len) catch return open;
                                given += d.bytes.len;
                            }
                        },
                        .request => |r| if (random.boolean()) c.channels.reply(&c.t, r.id, true) catch return open,
                        else => {},
                    }
                },
                .disconnect => return open,
            };
            if (counting.most > 5 << 20) return error.TooMuchMemory;
            if (n == 0) break;
        }
        c.t.sent(give(&s, c.t.pendingOutput()));
        while (s.next() catch return open) |e| if (e == .disconnect) return open;
        if (open and !s.authenticated) s.setAuthenticated();
        if (open and random.uintLessThan(u8, 60) == 0) s.rekey() catch {};
    }
    return open;
}

const Mode = enum { mitm, peer, login, served };
var next_seed: std.atomic.Value(u64) = .init(0);
var runs: std.atomic.Value(u64) = .init(0);
var deep: std.atomic.Value(u64) = .init(0);

fn work(mode: Mode, until: u64) void {
    const gpa = std.heap.smp_allocator;
    while (ssh.system.milliseconds() < until) {
        const seed = next_seed.fetchAdd(1, .monotonic);
        const result = switch (mode) {
            .mitm => mitm(gpa, seed),
            .peer => peer(gpa, seed),
            .login => login(gpa, seed),
            .served => served(gpa, seed),
        } catch |e| {
            std.debug.print("FOUND {t}: seed {d}: {t}\n", .{ mode, seed, e });
            std.process.exit(1);
        };
        _ = runs.fetchAdd(1, .monotonic);
        if (result) _ = deep.fetchAdd(1, .monotonic);
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.Usage;
    const mode = std.meta.stringToEnum(Mode, args[1]) orelse return error.Usage;
    if (args.len > 3) next_seed.raw = try std.fmt.parseInt(u64, args[3], 10);
    const until = ssh.system.milliseconds() + try std.fmt.parseInt(u64, args[2], 10) * 1000;
    var threads: [64]std.Thread = undefined;
    const n = @min(threads.len, try std.Thread.getCpuCount());
    for (threads[0..n]) |*t| t.* = try .spawn(.{}, work, .{ mode, until });
    for (threads[0..n]) |t| t.join();
    // Deep: mitm: something arrived in spite of the changes; peer: the keys were renewed;
    // login, served: the client got in.
    std.debug.print("{t}: {d} runs, {d} deep, next seed {d}, nothing found\n", .{ mode, runs.raw, deep.raw, next_seed.raw });
}
