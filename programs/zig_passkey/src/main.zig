//! zpasskey: looks at CBOR and checks saved WebAuthn responses.

const std = @import("std");
const builtin = @import("builtin");
const pk = @import("zig_passkey");
const tls = @import("zig_tls");
const Io = std.Io;

const usage =
    \\usage: zpasskey cbor [--deterministic] HEX|-
    \\       zpasskey register OPTIONS FILE
    \\       zpasskey login OPTIONS --key B64 --count N [--backup-eligible] [--user B64] FILE
    \\       zpasskey info|set-pin|change-pin DEVICE
    \\       zpasskey create OPTIONS --user B64 [--user-name NAME] [--resident] [--pin] DEVICE
    \\       zpasskey get OPTIONS [--id B64]... [--pin] DEVICE
    \\
    \\cbor prints an item in diagnostic notation (RFC 8949); - reads bytes from standard input.
    \\register and login check what PublicKeyCredential.toJSON() gave, and print the result as JSON.
    \\  --challenge B64      the challenge that was sent (base64url)
    \\  --origin ORIGIN      an origin to accept; may be repeated
    \\  --rp-id ID           the relying party's ID
    \\  --user-verification  require it
    \\  --cross-origin       accept responses from a frame of another site
    \\  --top-origin ORIGIN  a page that may have framed it; may be repeated
    \\register:
    \\  --root FILE          require a certificate chain to one in FILE (PEM or DER); may be repeated
    \\  --algorithms LIST    COSE numbers, default -7,-8,-257
    \\  --time SECONDS       check certificates at this time, not now
    \\  --allow-sha1         accept SHA-1 in TPM statements and certificate signatures
    \\  --allow-software     accept Android keys without secure hardware
    \\login:
    \\  --key B64            the public key that register printed
    \\  --count N            the signature counter stored last
    \\  --backup-eligible    what register printed
    \\  --user B64           the account's user handle
    \\
    \\
    \\info, set-pin, change-pin, create and get talk to an authenticator, a DEVICE such as
    \\/dev/hidraw0 (Linux only). create and get take --challenge, --origin and --rp-id as above,
    \\and print what toJSON() gives in a browser, for register and login.
    \\PINs are read from standard input, one on each line: the current one first.
    \\  --user B64           the account's user handle
    \\  --user-name NAME     the account's name
    \\  --resident           a credential that is found without its ID
    \\  --id B64             a credential to use; may be repeated
    \\  --pin                have the user verified by PIN
    \\
    \\Exit status: 0 good, 1 refused, 2 usage or input error.
    \\
;

const Fail = error{ Usage, Refused, Input };

pub fn main(init: std.process.Init) u8 {
    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(init.io, &buf);
    run(init, &out.interface) catch |e| {
        out.interface.flush() catch {};
        switch (e) {
            error.Refused => return 1,
            error.Usage => std.debug.print("{s}", .{usage}),
            error.Input => {},
            else => std.debug.print("zpasskey: {t}\n", .{e}),
        }
        return 2;
    };
    out.interface.flush() catch return 2;
    return 0;
}

fn run(init: std.process.Init, out: *Io.Writer) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return error.Usage;
    if (std.mem.eql(u8, args[1], "cbor")) return showCbor(init, out, a, args[2..]);
    if (std.mem.eql(u8, args[1], "register")) return check(init, out, a, args[2..], .create);
    if (std.mem.eql(u8, args[1], "login")) return check(init, out, a, args[2..], .get);
    if (std.meta.stringToEnum(DeviceCommand, args[1])) |c| {
        if (comptime builtin.os.tag != .linux) {
            std.debug.print("zpasskey: {t} works on Linux only\n", .{c});
            return error.Input;
        } else return useDevice(init, out, a, c, args[2..]);
    }
    if (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "help")) return out.writeAll(usage);
    return error.Usage;
}

const max_input = 1024 * 1024;

fn readInput(init: std.process.Init, a: std.mem.Allocator, path: []const u8) ![]u8 {
    const file = if (std.mem.eql(u8, path, "-")) Io.File.stdin() else Io.Dir.cwd().openFile(init.io, path, .{}) catch |e| {
        std.debug.print("zpasskey: {s}: {t}\n", .{ path, e });
        return error.Input;
    };
    var buf: [4096]u8 = undefined;
    var r = file.readerStreaming(init.io, &buf);
    return r.interface.allocRemaining(a, .limited(max_input)) catch |e| {
        std.debug.print("zpasskey: {s}: {t}\n", .{ path, e });
        return error.Input;
    };
}

fn showCbor(init: std.process.Init, out: *Io.Writer, a: std.mem.Allocator, args: []const [:0]const u8) !void {
    var options: pk.cbor.Options = .{};
    var source: ?[]const u8 = null;
    for (args) |arg| if (std.mem.eql(u8, arg, "--deterministic")) {
        options.deterministic = true;
    } else if (source == null) {
        source = arg;
    } else return error.Usage;
    const text = source orelse return error.Usage;
    const bytes = if (std.mem.eql(u8, text, "-")) try readInput(init, a, "-") else hex: {
        const b = try a.alloc(u8, text.len / 2);
        break :hex std.fmt.hexToBytes(b, text) catch return error.Usage;
    };
    const item = pk.cbor.parse(bytes, options) catch |e| return refuse(e);
    try pk.diagnostic.write(out, item);
    try out.writeByte('\n');
}

fn refuse(e: anyerror) Fail {
    std.debug.print("zpasskey: refused: {t}\n", .{e});
    return error.Refused;
}

fn base64(a: std.mem.Allocator, text: []const u8) ![]u8 {
    const d = std.base64.url_safe_no_pad.Decoder;
    const out = try a.alloc(u8, d.calcSizeForSlice(text) catch return error.Usage);
    d.decode(out, text) catch return error.Usage;
    return out;
}

fn check(init: std.process.Init, out: *Io.Writer, a: std.mem.Allocator, args: []const [:0]const u8, ceremony: pk.client_data.Ceremony) !void {
    var client: pk.client_data.Expected = .{ .challenge = "", .origins = &.{} };
    var origins: std.ArrayList([]const u8) = .empty;
    var tops: std.ArrayList([]const u8) = .empty;
    var roots: std.ArrayList([]const u8) = .empty;
    var algorithms: std.ArrayList(pk.cose.Algorithm) = .empty;
    var rp_id: []const u8 = "";
    var verification = false;
    var statement: pk.attestation.Options = .{};
    var now: i64 = Io.Clock.real.now(init.io).toSeconds();
    var key: ?[]const u8 = null;
    var count: ?u32 = null;
    var eligible = false;
    var user: []const u8 = "";
    var file: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const Flag = enum { @"--user-verification", @"--cross-origin", @"--allow-sha1", @"--allow-software", @"--backup-eligible" };
        if (std.meta.stringToEnum(Flag, arg)) |f| {
            switch (f) {
                .@"--user-verification" => verification = true,
                .@"--cross-origin" => client.cross_origin = true,
                .@"--allow-sha1" => statement.sha1 = true,
                .@"--allow-software" => statement.android_hardware_only = false,
                .@"--backup-eligible" => eligible = true,
            }
            continue;
        }
        const Option = enum { @"--challenge", @"--origin", @"--rp-id", @"--top-origin", @"--root", @"--algorithms", @"--time", @"--key", @"--count", @"--user" };
        const option = std.meta.stringToEnum(Option, arg) orelse {
            if (file != null or (arg.len > 1 and arg[0] == '-')) return error.Usage;
            file = arg;
            continue;
        };
        i += 1;
        if (i == args.len) return error.Usage;
        const v = args[i];
        switch (option) {
            .@"--challenge" => client.challenge = try base64(a, v),
            .@"--origin" => try origins.append(a, v),
            .@"--rp-id" => rp_id = v,
            .@"--top-origin" => try tops.append(a, v),
            .@"--root" => try addRoots(a, &roots, try readInput(init, a, v)),
            .@"--algorithms" => try addAlgorithms(a, &algorithms, v),
            .@"--time" => now = std.fmt.parseInt(i64, v, 10) catch return error.Usage,
            .@"--key" => key = try base64(a, v),
            .@"--count" => count = std.fmt.parseInt(u32, v, 10) catch return error.Usage,
            .@"--user" => user = try base64(a, v),
        }
    }
    client.origins = origins.items;
    client.top_origins = tops.items;
    if (client.challenge.len == 0 or origins.items.len == 0 or rp_id.len == 0) return error.Usage;
    const text = try readInput(init, a, file orelse return error.Usage);
    var s: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
    const encoder = std.base64.url_safe_no_pad.Encoder;

    if (ceremony == .create) {
        const response = pk.json.parseRegistration(a, text) catch |e| return refuse(e);
        const r = pk.registration.verify(a, response, .{
            .client = client,
            .rp_id = rp_id,
            .user_verification = verification,
            .algorithms = if (algorithms.items.len > 0) algorithms.items else &pk.registration.default_algorithms,
            .trust = if (roots.items.len > 0) .{ .anchors = roots.items } else .any,
            .now = now,
            .attestation = statement,
        }) catch |e| return refuse(e);
        try s.write(.{
            .credentialId = encoder.encode(try a.alloc(u8, encoder.calcSize(r.credential_id.len)), r.credential_id),
            .publicKey = encoder.encode(try a.alloc(u8, encoder.calcSize(r.public_key.len)), r.public_key),
            .algorithm = @intFromEnum(r.algorithm),
            .signCount = r.sign_count,
            .aaguid = &std.fmt.bytesToHex(r.aaguid, .lower),
            .userVerified = r.user_verified,
            .backupEligible = r.backup_eligible,
            .backedUp = r.backed_up,
            .format = if (r.format == .packed_) "packed" else @tagName(r.format),
            .attestation = @tagName(r.attestation_type),
            .trusted = r.trusted,
        });
    } else {
        const response = pk.json.parseAuthentication(a, text) catch |e| return refuse(e);
        const l = pk.authentication.verify(a, response, .{
            .client = client,
            .rp_id = rp_id,
            .user_verification = verification,
            .user = .{ .known = if (user.len > 0) user else response.user_handle orelse "" },
            .credential = .{
                // The caller picked the key, so it says which credential this is.
                .id = response.credential_id,
                .public_key = key orelse return error.Usage,
                .sign_count = count orelse return error.Usage,
                .backup_eligible = eligible,
                .backed_up = false,
                .uv_initialized = false,
            },
        }) catch |e| return refuse(e);
        try s.write(.{ .signCount = l.credential.sign_count, .counter = @tagName(l.counter), .userVerified = l.user_verified, .backedUp = l.credential.backed_up });
    }
    try out.writeByte('\n');
}

const DeviceCommand = enum { info, @"set-pin", @"change-pin", create, get };

fn waiting(_: *anyopaque, state: pk.ctaphid.KeepAlive) bool {
    const once = struct {
        var said = false;
    };
    if (state == .user_presence_needed and !once.said) {
        once.said = true;
        std.debug.print("zpasskey: touch the authenticator\n", .{});
    }
    return true;
}

fn useDevice(init: std.process.Init, out: *Io.Writer, a: std.mem.Allocator, what: DeviceCommand, args: []const [:0]const u8) !void {
    const hidraw = @import("hidraw.zig");
    var challenge: []const u8 = "";
    var origin: []const u8 = "";
    var rp_id: []const u8 = "";
    var user: pk.ctap.User = .{ .id = "" };
    var ids: std.ArrayList([]const u8) = .empty;
    var algorithms: std.ArrayList(pk.cose.Algorithm) = .empty;
    var resident = false;
    var with_pin = false;
    var path: ?[:0]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const ceremony = what == .create or what == .get;
        if (ceremony and std.mem.eql(u8, arg, "--pin")) {
            with_pin = true;
            continue;
        }
        if (what == .create and std.mem.eql(u8, arg, "--resident")) {
            resident = true;
            continue;
        }
        const Option = enum { @"--challenge", @"--origin", @"--rp-id", @"--user", @"--user-name", @"--id", @"--algorithms" };
        const option = std.meta.stringToEnum(Option, arg) orelse {
            if (path != null or (arg.len > 0 and arg[0] == '-')) return error.Usage;
            path = arg;
            continue;
        };
        i += 1;
        if (!ceremony or i == args.len) return error.Usage;
        const v = args[i];
        switch (option) {
            .@"--challenge" => challenge = try base64(a, v),
            .@"--origin" => origin = v,
            .@"--rp-id" => rp_id = v,
            .@"--user" => user.id = try base64(a, v),
            .@"--user-name" => user.name = v,
            .@"--id" => try ids.append(a, try base64(a, v)),
            .@"--algorithms" => try addAlgorithms(a, &algorithms, v),
        }
    }
    const device_path = path orelse return error.Usage;
    if (what == .create and user.id.len == 0) return error.Usage;
    if ((what == .create or what == .get) and (challenge.len == 0 or origin.len == 0 or rp_id.len == 0)) return error.Usage;

    // Standard input is read, and complained of, before the user has to touch anything.
    var secrets: []u8 = "";
    if (with_pin or what == .@"set-pin" or what == .@"change-pin") secrets = try readInput(init, a, "-");
    defer std.crypto.secureZero(u8, secrets);
    var pins = std.mem.splitScalar(u8, secrets, '\n');

    var device = hidraw.Device.open(device_path) catch |e| {
        std.debug.print("zpasskey: {s}: {t}\n", .{ device_path, e });
        return error.Input;
    };
    defer device.close();
    const authenticator = try a.create(pk.Authenticator);
    authenticator.open(device.transport(), .{ .progress = waiting }) catch |e| return complain(authenticator, e);
    defer authenticator.close();
    switch (what) {
        .info => {
            // As it was sent; section 6.4 of CTAP 2.1 has the meaning of the numbers.
            try pk.diagnostic.write(out, authenticator.info.item);
            try out.writeByte('\n');
        },
        .@"set-pin" => authenticator.setPin(pins.first()) catch |e| return complain(authenticator, e),
        .@"change-pin" => {
            const current = pins.first();
            authenticator.changePin(current, pins.next() orelse return error.Usage) catch |e| return complain(authenticator, e);
        },
        .create, .get => {
            const json = try clientData(a, if (what == .create) "webauthn.create" else "webauthn.get", challenge, origin);
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(json, &hash, .{});
            var token: ?pk.pin.Token = null;
            defer if (token) |*t| t.erase();
            if (with_pin) token = authenticator.tokenFromPin(pins.first(), .{ .make_credential = what == .create, .get_assertion = what == .get }, rp_id) catch |e| return complain(authenticator, e);
            const with = if (token) |*t| t else null;
            const E = std.base64.url_safe_no_pad.Encoder;
            var s: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
            if (what == .create) {
                const c = authenticator.makeCredential(.{
                    .client_data_hash = &hash,
                    .rp_id = rp_id,
                    .user = user,
                    .algorithms = if (algorithms.items.len > 0) algorithms.items else &pk.registration.default_algorithms,
                    .exclude = ids.items,
                    .resident_key = resident,
                }, with) catch |e| return complain(authenticator, e);
                const id = try encode(a, E, c.data.attested.?.credential_id);
                const object = try c.attestationObject(try a.alloc(u8, pk.authenticator.max_message + 64));
                try s.write(.{ .id = id, .rawId = id, .type = "public-key", .clientExtensionResults = .{}, .response = .{
                    .clientDataJSON = try encode(a, E, json),
                    .attestationObject = try encode(a, E, object),
                } });
            } else {
                const g = authenticator.getAssertion(.{ .rp_id = rp_id, .client_data_hash = &hash, .allow = ids.items }, with) catch |e| return complain(authenticator, e);
                const id = try encode(a, E, g.credential_id);
                try s.write(.{ .id = id, .rawId = id, .type = "public-key", .clientExtensionResults = .{}, .response = .{
                    .clientDataJSON = try encode(a, E, json),
                    .authenticatorData = try encode(a, E, g.data.raw),
                    .signature = try encode(a, E, g.signature),
                    .userHandle = if (g.user_handle) |h| try encode(a, E, h) else null,
                } });
            }
            try out.writeByte('\n');
        },
    }
}

fn complain(a: *const pk.Authenticator, e: anyerror) Fail {
    switch (e) {
        error.Status => if (std.enums.tagName(pk.ctap.Status, a.status)) |name|
            std.debug.print("zpasskey: refused by the authenticator: {s}\n", .{name})
        else
            std.debug.print("zpasskey: refused by the authenticator: 0x{x:0>2}\n", .{@intFromEnum(a.status)}),
        error.Refused => std.debug.print("zpasskey: refused by the transport: 0x{x:0>2}\n", .{@intFromEnum(a.refusal)}),
        else => return refuse(e),
    }
    return error.Refused;
}

fn encode(a: std.mem.Allocator, e: std.base64.Base64Encoder, bytes: []const u8) ![]const u8 {
    return e.encode(try a.alloc(u8, e.calcSize(bytes.len)), bytes);
}

/// WebAuthn Level 3 section 5.8.1.1: the members in this order, without spaces.
fn clientData(a: std.mem.Allocator, kind: []const u8, challenge: []const u8, origin: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{
        .type = kind,
        .challenge = try encode(a, std.base64.url_safe_no_pad.Encoder, challenge),
        .origin = origin,
        .crossOrigin = false,
    }, .{});
}

fn addAlgorithms(a: std.mem.Allocator, list: *std.ArrayList(pk.cose.Algorithm), text: []const u8) !void {
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |n| try list.append(a, @enumFromInt(std.fmt.parseInt(i32, n, 10) catch return error.Usage));
}

fn addRoots(a: std.mem.Allocator, roots: *std.ArrayList([]const u8), bytes: []const u8) !void {
    if (bytes.len > 0 and bytes[0] == 0x30) return roots.append(a, bytes);
    const before = roots.items.len;
    var blocks = tls.credentials.PemIterator.init(bytes) catch return error.Usage;
    while (blocks.next() catch return error.Usage) |b| {
        if (std.mem.eql(u8, b.label, "CERTIFICATE")) try roots.append(a, b.decode(a) catch return error.Usage);
    }
    if (roots.items.len == before) return error.Usage;
}
