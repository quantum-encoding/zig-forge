//! Damaged input for every parser, for a number of seconds: fuzz SECONDS SEED
//! It starts from the test vectors, changes and joins them, and checks what must hold for
//! whatever is accepted. Built with safety checks, so an overflow or a bad index stops it.

const std = @import("std");
const pk = @import("zig_passkey");
const cbor = pk.cbor;

const now = 1811808000;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.Usage;
    const seconds = try std.fmt.parseInt(i64, args[1], 10);
    var prng: std.Random.DefaultPrng = .init(try std.fmt.parseInt(u64, args[2], 10));
    const random = prng.random();

    // Every run of 8 hexadecimal digits or more in the test files is a seed.
    var seeds: std.ArrayList([]const u8) = .empty;
    inline for (.{ "rfc8949-appendix-a.txt", "rfc8949-appendix-f.txt", "webauthn-level3-section-16.txt", "signatures.txt", "chains.txt" }) |file| {
        var words = std.mem.tokenizeAny(u8, @embedFile(file), " \t\r\n,'\"()=");
        while (words.next()) |w| {
            if (w.len < 4 or w.len % 2 != 0) continue;
            const out = try arena.alloc(u8, w.len / 2);
            try seeds.append(arena, std.fmt.hexToBytes(out, w) catch continue);
        }
    }
    try seeds.append(arena,
        \\{"id":"AQI","rawId":"AQI","type":"public-key","response":{"clientDataJSON":"e30","attestationObject":"AA","authenticatorData":"AA","signature":"AQID","userHandle":null}}
    );
    // What an authenticator sent, put together from its reports.
    inline for (.{ "canokey-session-1.txt", "canokey-session-2.txt" }) |file| {
        var lines = std.mem.tokenizeScalar(u8, @embedFile(file), '\n');
        const whole = try arena.alloc(u8, pk.authenticator.max_message);
        var channel: pk.ctaphid.Channel = .{ .buffer = whole };
        while (lines.next()) |line| {
            var report: [64]u8 = @splat(0);
            _ = try std.fmt.hexToBytes(&report, line[2..]);
            try seeds.append(arena, try arena.dupe(u8, &report));
            if (line[0] == '>') {
                if (report[4] != 0x90) continue;
                channel.id = std.mem.readInt(u32, report[0..4], .big);
                _ = try channel.start(.cbor, "");
            } else switch (try channel.receive(&report)) {
                .message => |m| if (m.len > 1) try seeds.append(arena, try arena.dupe(u8, m[1..])),
                else => {},
            }
        }
    }
    try seeds.append(arena, "\x06\xd0\xf1\x09\x01\xa1\x01\x09\x20\x15\x00\x26\xff\x00\x75\x08\x95\x40\x81\x02\x09\x21\x15\x00\x26\xff\x00\x75\x08\x95\x40\x91\x02\xc0");
    // Structures inside the seeds are seeds too.
    for (0..seeds.items.len) |i| {
        const item = cbor.parse(seeds.items[i], .{}) catch continue;
        try inner(arena, &seeds, item);
    }

    const buffer = try arena.alloc(u8, 32 * 1024);
    var counts: [targets.len][2]u64 = @splat(@splat(0));
    const start = clock();
    while (clock() - start < seconds) for (0..200) |_| {
        var gpa: std.heap.DebugAllocator(.{}) = .init;
        const input = damage(random, seeds.items, buffer);
        inline for (targets, 0..) |target, i| {
            counts[i][0] += 1;
            var scratch: std.heap.ArenaAllocator = .init(gpa.allocator());
            defer scratch.deinit();
            if (try target(scratch.allocator(), input)) counts[i][1] += 1;
        }
        if (gpa.deinit() != .ok) return error.Leak;
    };
    for (names, counts) |name, c| std.debug.print("{s}: {d} inputs, {d} accepted\n", .{ name, c[0], c[1] });
}

fn clock() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @intCast(ts.sec);
}

fn inner(arena: std.mem.Allocator, seeds: *std.ArrayList([]const u8), item: cbor.Item) !void {
    if (item.bytes()) |b| {
        if (b.len >= 4) try seeds.append(arena, b);
        // The key inside authenticator data, among others.
        if (pk.AuthenticatorData.parse(b)) |d| {
            if (d.attested) |a| try seeds.append(arena, a.public_key.raw);
        } else |_| {}
    }
    if (item.map()) |m| {
        var it = m;
        while (it.next()) |e| try inner(arena, seeds, e.value);
    }
    if (item.array()) |a| {
        var it = a;
        while (it.next()) |e| try inner(arena, seeds, e);
    }
}

fn damage(random: std.Random, seeds: []const []const u8, buffer: []u8) []const u8 {
    const seed = seeds[random.uintLessThan(usize, seeds.len)];
    var len = @min(seed.len, buffer.len);
    @memcpy(buffer[0..len], seed[0..len]);
    for (0..random.uintLessThan(usize, 5)) |_| {
        if (len == 0) break;
        const at = random.uintLessThan(usize, len);
        switch (random.uintLessThan(u8, 8)) {
            0 => buffer[at] = random.int(u8),
            1 => buffer[at] ^= @as(u8, 1) << random.int(u3),
            2 => buffer[at] +%= 1,
            3 => buffer[at] = ([_]u8{ 0, 0x7f, 0x80, 0xff, 0x1f, 0x9f, 0xbf, 0x5f })[random.int(u3)],
            4 => len = at,
            5 => { // a stretch taken out
                const n = random.uintAtMost(usize, @min(16, len - at));
                std.mem.copyForwards(u8, buffer[at .. len - n], buffer[at + n .. len]);
                len -= n;
            },
            6 => { // a stretch repeated
                const n = random.uintAtMost(usize, @min(@min(16, len - at), buffer.len - len));
                std.mem.copyBackwards(u8, buffer[at + n .. len + n], buffer[at..len]);
                len += n;
            },
            else => { // the start of another seed
                const other = seeds[random.uintLessThan(usize, seeds.len)];
                const n = @min(other.len, len - at);
                @memcpy(buffer[at..][0..n], other[0..n]);
            },
        }
    }
    return buffer[0..len];
}

const Target = fn (std.mem.Allocator, []const u8) anyerror!bool;
const targets = [_]Target{ fuzzCbor, fuzzKey, fuzzData, fuzzCertificate, fuzzPublic, fuzzCertify, fuzzRegistration, fuzzLogin, fuzzClientData, fuzzInfo, fuzzCreated, fuzzAssertion, fuzzPin, fuzzChannel, fuzzInterface };
const names = [_][]const u8{ "cbor", "cose key", "authenticator data", "certificate", "TPMT_PUBLIC", "TPMS_ATTEST", "RegistrationResponseJSON", "AuthenticationResponseJSON", "client data", "getInfo", "makeCredential", "getAssertion", "clientPIN", "CTAPHID", "HID descriptor" };

fn fuzzCbor(a: std.mem.Allocator, input: []const u8) !bool {
    const item = cbor.parse(input, .{}) catch {
        if (cbor.parse(input, .{ .deterministic = true })) |_| return error.OnlyStrictAccepts else |_| {}
        return false;
    };
    if (item.raw.ptr != input.ptr or item.raw.len != input.len) return error.WrongExtent;
    // The same item is found with other bytes after it.
    const longer = try std.mem.concat(a, u8, &.{ input, "\xff\x00" });
    if ((try cbor.parsePrefix(longer, .{})).raw.len != input.len) return error.WrongExtent;
    var out: std.Io.Writer.Allocating = .init(a);
    try pk.diagnostic.write(&out.writer, item);
    if (out.written().len == 0) return error.NoText;
    try walk(item);
    return true;
}

/// What the iterators give must be items themselves, and fill the item they are in.
fn walk(item: cbor.Item) !void {
    _ = item.integer();
    _ = item.float();
    _ = item.simple();
    if (item.map()) |m| {
        var it = m;
        var n: usize = 0;
        while (it.next()) |e| : (n += 1) {
            try walk(e.key);
            try walk(e.value);
        }
        if (n != m.count()) return error.WrongCount;
    }
    if (item.array()) |array| {
        var it = array;
        while (it.next()) |e| try walk(e);
    }
}

fn fuzzKey(_: std.mem.Allocator, input: []const u8) !bool {
    const item = cbor.parse(input, .ctap2) catch return false;
    const key = pk.cose.Key.parse(item) catch return false;
    var again: [4096]u8 = undefined;
    var e: cbor.Encoder = .init(&again);
    try key.encode(&e);
    const same = try pk.cose.Key.parse(try cbor.parse(try e.finish(), .ctap2));
    if (!same.public.eql(key.public)) return error.KeyChanged;
    if (key.verify(input[0..@min(input.len, 256)], &.{input})) |_| return error.Forged else |_| {}
    return true;
}

fn fuzzData(_: std.mem.Allocator, input: []const u8) !bool {
    const d = pk.AuthenticatorData.parse(input) catch return false;
    if (d.attested) |a| _ = pk.cose.Key.parse(a.public_key) catch {};
    return true;
}

fn fuzzCertificate(_: std.mem.Allocator, input: []const u8) !bool {
    const c = pk.x509.Certificate.parse(input) catch return false;
    _ = c.publicKey() catch {};
    _ = c.saysCa();
    _ = c.subjectAttribute("\x55\x04\x03");
    _ = c.extension("\x55\x1d\x13");
    pk.x509.verifyPath(&.{ c, c }, &.{input[0 .. input.len - 1]}, .{ .now = now }) catch {};
    pk.x509.verifyPath(&.{c}, &.{input}, .{ .now = now }) catch {};
    return true;
}

fn fuzzPublic(_: std.mem.Allocator, input: []const u8) !bool {
    const p = pk.tpm.Public.parse(input) catch return false;
    _ = p.hasName(input, true);
    return true;
}

fn fuzzCertify(_: std.mem.Allocator, input: []const u8) !bool {
    _ = pk.tpm.Certify.parse(input) catch return false;
    return true;
}

fn fuzzRegistration(a: std.mem.Allocator, input: []const u8) !bool {
    // As the text, and as the attestation object of a response that is otherwise good.
    _ = pk.json.parseRegistration(a, input) catch {};
    const challenge: [16]u8 = @splat(7);
    const r = pk.registration.verify(a, .{
        .client_data_json = "{\"type\":\"webauthn.create\",\"challenge\":\"BwcHBwcHBwcHBwcHBwcHBw\",\"origin\":\"https://example.org\"}",
        .attestation_object = input,
    }, .{ .client = .{ .challenge = &challenge, .origins = &.{"https://example.org"} }, .rp_id = "example.org", .user_verification = false, .trust = .any, .now = now }) catch return false;
    // "none" is not signed; every other format covers the challenge, which is not the seeds'.
    return if (r.format == .none) true else error.ForgedRegistration;
}

fn fuzzLogin(a: std.mem.Allocator, input: []const u8) !bool {
    _ = pk.json.parseAuthentication(a, input) catch return false;
    return true;
}

fn fuzzClientData(a: std.mem.Allocator, input: []const u8) !bool {
    const challenge: [16]u8 = @splat(7);
    _ = pk.client_data.verify(a, input, .create, .{ .challenge = &challenge, .origins = &.{"https://example.org"} }) catch return false;
    return error.ForgedChallenge;
}

const hash: [32]u8 = @splat(7);

fn fuzzInfo(_: std.mem.Allocator, input: []const u8) !bool {
    _ = pk.ctap.Info.parse(input) catch return false;
    return true;
}

fn fuzzCreated(_: std.mem.Allocator, input: []const u8) !bool {
    const c = pk.ctap.Created.parse(input, &.{ .client_data_hash = &hash, .rp_id = "example.org", .user = .{ .id = "x" }, .algorithms = &.{ .es256, .eddsa } }) catch return false;
    var buffer: [33 * 1024]u8 = undefined;
    const object = try c.attestationObject(&buffer);
    if ((try cbor.parse(object, .{ .tags = false })).map() == null) return error.NotAnObject;
    return true;
}

fn fuzzAssertion(_: std.mem.Allocator, input: []const u8) !bool {
    _ = pk.ctap.Assertion.parse(input, &.{ .client_data_hash = &hash, .rp_id = "example.org" }) catch return false;
    return true;
}

fn fuzzPin(_: std.mem.Allocator, input: []const u8) !bool {
    const r = pk.ctap.PinResponse.parse(input) catch return false;
    for ([_]pk.pin.Protocol{ .one, .two }) |protocol| {
        var secret = pk.pin.Secret.agree(protocol, r.key_agreement orelse continue, &hash) catch continue;
        defer secret.erase();
        var token = secret.openToken(r.token orelse input) catch continue;
        token.erase();
    }
    return true;
}

/// The input is cut into reports, for a channel that waits for an answer.
fn fuzzChannel(_: std.mem.Allocator, input: []const u8) !bool {
    if (input.len < 6) return false;
    var small: [100]u8 = undefined;
    var c: pk.ctaphid.Channel = .{ .buffer = &small, .report_size = 8 + input[5] % 57, .id = std.mem.readInt(u32, input[0..4], .big) };
    if (input[4] & 1 == 0) _ = c.open(@splat(1)) else _ = c.start(.cbor, "") catch return false;
    var rest = input;
    var any = false;
    while (rest.len > 0) {
        const n = @min(rest.len, c.report_size);
        any = (c.receive(rest[0..n]) catch return any) != .nothing or any;
        if (c.waiting != null and c.received > small.len) return error.TooMuch;
        rest = rest[n..];
    }
    return any;
}

fn fuzzInterface(_: std.mem.Allocator, input: []const u8) !bool {
    return pk.ctaphid.interface(input) != null;
}
