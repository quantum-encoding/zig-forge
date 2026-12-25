//! zpasskey: looks at CBOR and checks saved WebAuthn responses.

const std = @import("std");
const pk = @import("zig_passkey");
const tls = @import("zig_tls");
const Io = std.Io;

const usage =
    \\usage: zpasskey cbor [--deterministic] HEX|-
    \\       zpasskey register OPTIONS FILE
    \\       zpasskey login OPTIONS --key B64 --count N [--backup-eligible] [--user B64] FILE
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
            .@"--algorithms" => {
                var it = std.mem.splitScalar(u8, v, ',');
                while (it.next()) |n| try algorithms.append(a, @enumFromInt(std.fmt.parseInt(i32, n, 10) catch return error.Usage));
            },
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

fn addRoots(a: std.mem.Allocator, roots: *std.ArrayList([]const u8), bytes: []const u8) !void {
    if (bytes.len > 0 and bytes[0] == 0x30) return roots.append(a, bytes);
    const before = roots.items.len;
    var blocks = tls.credentials.PemIterator.init(bytes) catch return error.Usage;
    while (blocks.next() catch return error.Usage) |b| {
        if (std.mem.eql(u8, b.label, "CERTIFICATE")) try roots.append(a, b.decode(a) catch return error.Usage);
    }
    if (roots.items.len == before) return error.Usage;
}
