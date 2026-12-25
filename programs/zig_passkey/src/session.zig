//! A session with an authenticator that has just been reset, from its first PIN to its last
//! assertion. record.zig runs it against a real one and keeps the reports; the tests run
//! it against those. Everything the authenticator makes is checked as a relying party would.

const std = @import("std");
const pk = @import("zig_passkey");
const Authenticator = pk.Authenticator;
const Permissions = pk.ctap.Permissions;

/// Randomness that is the same every time, so that a recording can be answered: the hash of a
/// seed and a counter. For nothing but this.
pub const Repeatable = struct {
    seed: u8,
    n: u64 = 0,

    pub fn fill(r: *Repeatable, buffer: []u8) void {
        var rest = buffer;
        while (rest.len > 0) {
            var input: [9]u8 = undefined;
            input[0] = r.seed;
            std.mem.writeInt(u64, input[1..], r.n, .big);
            r.n += 1;
            var out: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(&input, &out, .{});
            const n = @min(rest.len, 32);
            @memcpy(rest[0..n], out[0..n]);
            rest = rest[n..];
        }
    }
};

const rp_id = "example.org";
const origin = "https://example.org";
const challenge: [32]u8 = @splat(0xa5);

fn clientData(comptime ceremony: []const u8) []const u8 {
    const encoded = comptime blk: {
        var buf: [43]u8 = undefined;
        break :blk std.base64.url_safe_no_pad.Encoder.encode(&buf, &challenge)[0..43].*;
    };
    return "{\"type\":\"webauthn." ++ ceremony ++ "\",\"challenge\":\"" ++ encoded ++ "\",\"origin\":\"" ++ origin ++ "\",\"crossOrigin\":false}";
}

fn sha256(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

const expected: pk.client_data.Expected = .{ .challenge = &challenge, .origins = &.{origin} };

fn expect(ok: bool) error{Unexpected}!void {
    if (!ok) return error.Unexpected;
}

/// The call must fail with this status.
fn refused(a: *Authenticator, result: anytype, status: pk.ctap.Status) !void {
    if (result) |_| return error.Unexpected else |e| if (e != error.Status) return e;
    if (a.status != status) {
        std.debug.print("status {any}, not {any}\n", .{ a.status, status });
        return error.Unexpected;
    }
}

const Stored = struct {
    arena: std.mem.Allocator,
    list: std.ArrayList(pk.Credential) = .empty,

    fn register(s: *Stored, a: *Authenticator, user: pk.ctap.User, algorithm: pk.cose.Algorithm, resident: bool, token: ?*const pk.pin.Token) !void {
        const json = clientData("create");
        const created = try a.makeCredential(.{
            .client_data_hash = &sha256(json),
            .rp_id = rp_id,
            .rp_name = "Example",
            .user = user,
            .algorithms = &.{algorithm},
            .resident_key = resident,
        }, token);
        const object = try created.attestationObject(try s.arena.alloc(u8, 4096));
        const r = try pk.registration.verify(s.arena, .{ .client_data_json = json, .attestation_object = object, .credential_id = created.data.attested.?.credential_id }, .{
            .client = expected,
            .rp_id = rp_id,
            .user_verification = token != null,
            .algorithms = &.{algorithm},
            .trust = .any,
            .now = 1767225600,
        });
        try s.list.append(s.arena, r.credential());
    }

    /// Verifies the signature with the key that was stored for the credential.
    fn login(s: *Stored, assertion: pk.ctap.Assertion, verified: bool) !usize {
        for (s.list.items, 0..) |*c, i| if (std.mem.eql(u8, c.id, assertion.credential_id)) {
            const l = try pk.authentication.verify(s.arena, .{
                .credential_id = assertion.credential_id,
                .client_data_json = clientData("get"),
                .authenticator_data = assertion.data.raw,
                .signature = assertion.signature,
                .user_handle = assertion.user_handle,
            }, .{ .client = expected, .rp_id = rp_id, .user_verification = verified, .user = .{ .known = assertion.user_handle orelse "" }, .credential = c.* });
            c.* = l.credential;
            return i;
        };
        return error.Unexpected;
    }
};

pub fn run(arena: std.mem.Allocator, a: *Authenticator, protocol: pk.pin.Protocol) !void {
    const mc: Permissions = .{ .make_credential = true };
    const ga: Permissions = .{ .get_assertion = true };
    const hash = sha256(clientData("get"));
    var stored: Stored = .{ .arena = arena };

    try a.ping("");
    try a.ping(&@as([57]u8, @splat(1)));
    try a.ping(&@as([58]u8, @splat(2)));
    try a.ping(&@as([300]u8, @splat(3)));
    if (a.channel.capabilities.wink) try a.wink();

    try expect(a.info.client_pin == false);
    a.info.protocol = protocol;
    try expect(if (a.setPin("123")) |_| false else |e| e == error.PinTooShort);
    try a.setPin("12345");
    try expect(a.info.client_pin == true);
    a.info.protocol = protocol;
    try refused(a, a.setPin("12345"), .pin_auth_invalid);
    const tries = (try a.pinRetries()).count;
    try refused(a, a.tokenFromPin("54321", mc, rp_id), .pin_invalid);
    try expect((try a.pinRetries()).count == tries - 1);
    try refused(a, a.changePin("54321", "p\u{e4}ssw\u{f6}rt"), .pin_invalid);
    try a.changePin("12345", "p\u{e4}ssw\u{f6}rt");
    a.info.protocol = protocol;
    try expect((try a.pinRetries()).count == tries);

    // Two credentials that can be found without their IDs, and one that cannot.
    const pin = "p\u{e4}ssw\u{f6}rt";
    const users = [_]pk.ctap.User{ .{ .id = "\x01", .name = "ada", .display_name = "Ada" }, .{ .id = "\x02", .name = "bob", .display_name = "Bob" } };
    for (users, [_]pk.cose.Algorithm{ .es256, .eddsa }) |user, algorithm| {
        var token = try a.tokenFromPin(pin, mc, rp_id);
        defer token.erase();
        try stored.register(a, user, algorithm, true, &token);
    }
    try stored.register(a, .{ .id = "\x03" }, .es256, false, null);

    // A token for one relying party is none for another.
    {
        var token = try a.tokenFromPin(pin, ga, "example.com");
        defer token.erase();
        try refused(a, a.getAssertion(.{ .rp_id = rp_id, .client_data_hash = &hash }, &token), .pin_auth_invalid);
    }
    {
        var token = try a.tokenFromPin(pin, mc, rp_id);
        defer token.erase();
        const again: pk.ctap.MakeCredential = .{
            .client_data_hash = &hash,
            .rp_id = rp_id,
            .user = users[0],
            .algorithms = &.{.es256},
            .exclude = &.{stored.list.items[0].id},
        };
        try refused(a, a.makeCredential(again, &token), .credential_excluded);
    }

    // Without IDs, and with the user verified: both, the newest first.
    {
        var token = try a.tokenFromPin(pin, ga, rp_id);
        defer token.erase();
        const request: pk.ctap.GetAssertion = .{ .rp_id = rp_id, .client_data_hash = &hash };
        const first = try a.getAssertion(request, &token);
        try expect(first.credentials == 2);
        try expect(try stored.login(first, true) == 1);
        const second = try a.nextAssertion(request);
        try expect(std.mem.eql(u8, second.user_name.?, "ada"));
        try expect(try stored.login(second, true) == 0);
        try refused(a, a.nextAssertion(request), .not_allowed);
    }

    // With IDs. First whether it has them, which needs no touch, then with one.
    const known = stored.list.items[2].id;
    var other = try arena.dupe(u8, known);
    other[0] ^= 1;
    var request: pk.ctap.GetAssertion = .{ .rp_id = rp_id, .client_data_hash = &hash, .allow = &.{ other, known }, .user_presence = false };
    const quiet = try a.getAssertion(request, null);
    try expect(std.mem.eql(u8, quiet.credential_id, known) and !quiet.data.flags.user_present);
    request.user_presence = true;
    try expect(try stored.login(try a.getAssertion(request, null), false) == 2);
    request.allow = &.{other};
    try refused(a, a.getAssertion(request, null), .no_credentials);
    request.allow = &.{known};
    request.rp_id = "example.com";
    try refused(a, a.getAssertion(request, null), .no_credentials);
    if (a.info.fido_2_1) try a.select();
}
