//! CTAP 2.1 messages, the platform's side: requests are written to a caller's buffer, and
//! responses are read as what a hostile authenticator may send. Nothing here does I/O;
//! `authenticator.zig` puts it together.

const std = @import("std");
const cbor = @import("cbor.zig");
const cose = @import("cose.zig");
const pin = @import("pin.zig");
const AuthenticatorData = @import("authenticator_data.zig").AuthenticatorData;

pub const Status = enum(u8) {
    ok = 0x00,
    invalid_command = 0x01,
    invalid_parameter = 0x02,
    invalid_length = 0x03,
    invalid_seq = 0x04,
    timeout = 0x05,
    channel_busy = 0x06,
    lock_required = 0x0a,
    invalid_channel = 0x0b,
    cbor_unexpected_type = 0x11,
    invalid_cbor = 0x12,
    missing_parameter = 0x14,
    limit_exceeded = 0x15,
    fp_database_full = 0x17,
    large_blob_storage_full = 0x18,
    credential_excluded = 0x19,
    processing = 0x21,
    invalid_credential = 0x22,
    user_action_pending = 0x23,
    operation_pending = 0x24,
    no_operations = 0x25,
    unsupported_algorithm = 0x26,
    operation_denied = 0x27,
    key_store_full = 0x28,
    unsupported_option = 0x2b,
    invalid_option = 0x2c,
    keepalive_cancel = 0x2d,
    no_credentials = 0x2e,
    user_action_timeout = 0x2f,
    not_allowed = 0x30,
    pin_invalid = 0x31,
    pin_blocked = 0x32,
    pin_auth_invalid = 0x33,
    pin_auth_blocked = 0x34,
    pin_not_set = 0x35,
    puat_required = 0x36,
    pin_policy_violation = 0x37,
    request_too_large = 0x39,
    action_timeout = 0x3a,
    up_required = 0x3b,
    uv_blocked = 0x3c,
    integrity_failure = 0x3d,
    invalid_subcommand = 0x3e,
    uv_invalid = 0x3f,
    unauthorized_permission = 0x40,
    other = 0x7f,
    _,
};

/// Requests without parameters, whole.
pub const get_info = "\x04";
pub const reset = "\x07";
pub const get_next_assertion = "\x08";
/// Asks the user to touch this authenticator, to choose it among several.
pub const selection = "\x0b";

pub const RequestError = cbor.Encoder.Error || error{
    /// A name that is not UTF-8, or extension inputs that are not in CTAP2's canonical form.
    BadRequest,
};

const Request = struct {
    buffer: []u8,
    e: cbor.Encoder,

    fn init(buffer: []u8, command: u8) RequestError!Request {
        if (buffer.len == 0) return error.NoSpaceLeft;
        buffer[0] = command;
        return .{ .buffer = buffer, .e = .init(buffer[1..]) };
    }

    fn done(r: *const Request) RequestError![]const u8 {
        const bytes = r.buffer[1..][0..r.e.end];
        _ = cbor.parse(bytes, .ctap2) catch return error.BadRequest;
        return r.buffer[0 .. 1 + bytes.len];
    }
};

/// The result of `authenticate(pinUvAuthToken, clientDataHash)`.
pub const Auth = struct { mac: pin.Mac, protocol: pin.Protocol };

pub const User = struct { id: []const u8, name: ?[]const u8 = null, display_name: ?[]const u8 = null };

/// authenticatorMakeCredential.
pub const MakeCredential = struct {
    client_data_hash: *const [32]u8,
    rp_id: []const u8,
    rp_name: ?[]const u8 = null,
    user: User,
    /// The most wanted first, none twice.
    algorithms: []const cose.Algorithm,
    exclude: []const []const u8 = &.{},
    /// A CBOR map of authenticator extension inputs, in CTAP2's canonical form.
    extensions: ?cbor.Item = null,
    /// A discoverable credential.
    resident_key: bool = false,
    /// Built-in verification asked for in the CTAP 2.0 way. Not together with `auth`.
    user_verification: bool = false,
    auth: ?Auth = null,

    pub fn encode(m: *const MakeCredential, buffer: []u8) RequestError![]const u8 {
        var r: Request = try .init(buffer, 0x01);
        const e = &r.e;
        const options = @as(u64, @intFromBool(m.resident_key)) + @intFromBool(m.user_verification);
        try e.map(4 + count(m.exclude.len > 0) + count(m.extensions != null) + count(options > 0) + 2 * count(m.auth != null));
        try e.unsigned(1);
        try e.bytes(m.client_data_hash);
        try e.unsigned(2);
        try e.map(1 + count(m.rp_name != null));
        try e.text("id");
        try e.text(m.rp_id);
        if (m.rp_name) |n| {
            try e.text("name");
            try e.text(n);
        }
        try e.unsigned(3);
        try e.map(1 + count(m.user.name != null) + count(m.user.display_name != null));
        try e.text("id");
        try e.bytes(m.user.id);
        if (m.user.name) |n| {
            try e.text("name");
            try e.text(n);
        }
        if (m.user.display_name) |n| {
            try e.text("displayName");
            try e.text(n);
        }
        try e.unsigned(4);
        try e.array(m.algorithms.len);
        for (m.algorithms) |a| {
            try e.map(2);
            try e.text("alg");
            try e.integer(@intFromEnum(a));
            try e.text("type");
            try e.text("public-key");
        }
        if (m.exclude.len > 0) {
            try e.unsigned(5);
            try descriptors(e, m.exclude);
        }
        if (m.extensions) |x| {
            try e.unsigned(6);
            try e.raw(x.raw);
        }
        if (options > 0) {
            try e.unsigned(7);
            try e.map(options);
            if (m.resident_key) try flag(e, "rk", true);
            if (m.user_verification) try flag(e, "uv", true);
        }
        if (m.auth) |*a| {
            try e.unsigned(8);
            try e.bytes(a.mac.slice());
            try e.unsigned(9);
            try e.unsigned(@intFromEnum(a.protocol));
        }
        return r.done();
    }
};

/// authenticatorGetAssertion.
pub const GetAssertion = struct {
    rp_id: []const u8,
    client_data_hash: *const [32]u8,
    /// Credential IDs. None: the authenticator looks for discoverable credentials.
    allow: []const []const u8 = &.{},
    /// A CBOR map of authenticator extension inputs, in CTAP2's canonical form.
    extensions: ?cbor.Item = null,
    /// False only to find out whether a credential is there, without bothering the user.
    user_presence: bool = true,
    /// Built-in verification asked for in the CTAP 2.0 way. Not together with `auth`.
    user_verification: bool = false,
    auth: ?Auth = null,

    pub fn encode(g: *const GetAssertion, buffer: []u8) RequestError![]const u8 {
        var r: Request = try .init(buffer, 0x02);
        const e = &r.e;
        const options = @as(u64, @intFromBool(!g.user_presence)) + @intFromBool(g.user_verification);
        try e.map(2 + count(g.allow.len > 0) + count(g.extensions != null) + count(options > 0) + 2 * count(g.auth != null));
        try e.unsigned(1);
        try e.text(g.rp_id);
        try e.unsigned(2);
        try e.bytes(g.client_data_hash);
        if (g.allow.len > 0) {
            try e.unsigned(3);
            try descriptors(e, g.allow);
        }
        if (g.extensions) |x| {
            try e.unsigned(4);
            try e.raw(x.raw);
        }
        if (options > 0) {
            try e.unsigned(5);
            try e.map(options);
            if (!g.user_presence) try flag(e, "up", false);
            if (g.user_verification) try flag(e, "uv", true);
        }
        if (g.auth) |*a| {
            try e.unsigned(6);
            try e.bytes(a.mac.slice());
            try e.unsigned(7);
            try e.unsigned(@intFromEnum(a.protocol));
        }
        return r.done();
    }
};

fn count(b: bool) u64 {
    return @intFromBool(b);
}

fn flag(e: *cbor.Encoder, name: []const u8, value: bool) RequestError!void {
    try e.text(name);
    try e.boolean(value);
}

fn descriptors(e: *cbor.Encoder, ids: []const []const u8) RequestError!void {
    try e.array(ids.len);
    for (ids) |id| {
        try e.map(2);
        try e.text("id");
        try e.bytes(id);
        try e.text("type");
        try e.text("public-key");
    }
}

pub const Permissions = packed struct(u8) {
    make_credential: bool = false,
    get_assertion: bool = false,
    credential_management: bool = false,
    bio_enrollment: bool = false,
    large_blob_write: bool = false,
    authenticator_configuration: bool = false,
    reserved: u2 = 0,
};

/// authenticatorClientPIN. Those that take a `Secret` need a new one each time. Random IVs are
/// used by protocol two only.
pub const client_pin = struct {
    pub fn pinRetries(buffer: []u8) RequestError![]const u8 {
        return simple(buffer, null, 1);
    }

    pub fn uvRetries(buffer: []u8) RequestError![]const u8 {
        return simple(buffer, null, 7);
    }

    pub fn keyAgreement(buffer: []u8, protocol: pin.Protocol) RequestError![]const u8 {
        return simple(buffer, protocol, 2);
    }

    fn simple(buffer: []u8, protocol: ?pin.Protocol, subcommand: u64) RequestError![]const u8 {
        var r: Request = try .init(buffer, 0x06);
        try r.e.map(1 + count(protocol != null));
        if (protocol) |p| {
            try r.e.unsigned(1);
            try r.e.unsigned(@intFromEnum(p));
        }
        try r.e.unsigned(2);
        try r.e.unsigned(subcommand);
        return r.done();
    }

    fn begin(buffer: []u8, secret: *const pin.Secret, subcommand: u64, others: u64) RequestError!Request {
        var r: Request = try .init(buffer, 0x06);
        try r.e.map(3 + others);
        try r.e.unsigned(1);
        try r.e.unsigned(@intFromEnum(secret.protocol));
        try r.e.unsigned(2);
        try r.e.unsigned(subcommand);
        try r.e.unsigned(3);
        try secret.writeKey(&r.e);
        return r;
    }

    /// `new` is from `pin.padded`.
    pub fn setPin(buffer: []u8, secret: *const pin.Secret, new: *const [64]u8, iv: *const [16]u8) RequestError![]const u8 {
        var enc: [80]u8 = undefined;
        const new_enc = enc[0 .. 64 + secret.protocol.overhead()];
        secret.encrypt(new_enc, new, iv);
        var r = try begin(buffer, secret, 3, 2);
        try r.e.unsigned(4);
        try r.e.bytes(secret.authenticate(&.{new_enc}).slice());
        try r.e.unsigned(5);
        try r.e.bytes(new_enc);
        return r.done();
    }

    /// `new` is from `pin.padded`.
    pub fn changePin(buffer: []u8, secret: *const pin.Secret, current: []const u8, new: *const [64]u8, ivs: *const [2][16]u8) RequestError![]const u8 {
        var enc: [80]u8 = undefined;
        const new_enc = enc[0 .. 64 + secret.protocol.overhead()];
        secret.encrypt(new_enc, new, &ivs[0]);
        var hash_buffer: [32]u8 = undefined;
        const hash_enc = encryptedHash(&hash_buffer, secret, current, &ivs[1]);
        var r = try begin(buffer, secret, 4, 3);
        try r.e.unsigned(4);
        try r.e.bytes(secret.authenticate(&.{ new_enc, hash_enc }).slice());
        try r.e.unsigned(5);
        try r.e.bytes(new_enc);
        try r.e.unsigned(6);
        try r.e.bytes(hash_enc);
        return r.done();
    }

    fn encryptedHash(out: *[32]u8, secret: *const pin.Secret, text: []const u8, iv: *const [16]u8) []const u8 {
        var h = pin.hash(text);
        defer std.crypto.secureZero(u8, &h);
        const enc = out[0 .. 16 + secret.protocol.overhead()];
        secret.encrypt(enc, &h, iv);
        return enc;
    }

    /// getPinToken, for authenticators without the option pinUvAuthToken. The token may make
    /// credentials and assertions.
    pub fn pinToken(buffer: []u8, secret: *const pin.Secret, text: []const u8, iv: *const [16]u8) RequestError![]const u8 {
        var hash_buffer: [32]u8 = undefined;
        var r = try begin(buffer, secret, 5, 1);
        try r.e.unsigned(6);
        try r.e.bytes(encryptedHash(&hash_buffer, secret, text, iv));
        return r.done();
    }

    /// getPinUvAuthTokenUsingPinWithPermissions.
    pub fn tokenUsingPin(buffer: []u8, secret: *const pin.Secret, text: []const u8, iv: *const [16]u8, permissions: Permissions, rp_id: ?[]const u8) RequestError![]const u8 {
        var hash_buffer: [32]u8 = undefined;
        var r = try begin(buffer, secret, 9, 2 + count(rp_id != null));
        try r.e.unsigned(6);
        try r.e.bytes(encryptedHash(&hash_buffer, secret, text, iv));
        return permitted(&r, permissions, rp_id);
    }

    /// getPinUvAuthTokenUsingUvWithPermissions: the authenticator verifies the user itself.
    pub fn tokenUsingUv(buffer: []u8, secret: *const pin.Secret, permissions: Permissions, rp_id: ?[]const u8) RequestError![]const u8 {
        var r = try begin(buffer, secret, 6, 1 + count(rp_id != null));
        return permitted(&r, permissions, rp_id);
    }

    fn permitted(r: *Request, permissions: Permissions, rp_id: ?[]const u8) RequestError![]const u8 {
        try r.e.unsigned(9);
        try r.e.unsigned(@as(u8, @bitCast(permissions)));
        if (rp_id) |id| {
            try r.e.unsigned(10);
            try r.e.text(id);
        }
        return r.done();
    }
};

pub const ResponseError = error{
    /// Not a response to the request, or not in the form the specification gives.
    BadResponse,
};

/// The status of a response, and the CBOR after it.
pub fn split(message: []const u8) ResponseError!struct { Status, []const u8 } {
    if (message.len == 0) return error.BadResponse;
    return .{ @enumFromInt(message[0]), message[1..] };
}

/// Authenticators should send the canonical form. What some send is not quite, and is read all
/// the same: only repeated keys and tags are refused.
fn body(bytes: []const u8) ResponseError!cbor.Map {
    const item = cbor.parse(bytes, .{ .tags = false, .max_depth = 8 }) catch return error.BadResponse;
    return item.map() orelse error.BadResponse;
}

fn required(m: cbor.Map, label: i64) ResponseError!cbor.Item {
    return m.getInt(label) orelse error.BadResponse;
}

fn bytesOf(m: cbor.Map, label: i64) ResponseError![]const u8 {
    return (try required(m, label)).bytes() orelse error.BadResponse;
}

fn numberOf(m: cbor.Map, label: i64) ResponseError!?u64 {
    const item = m.getInt(label) orelse return null;
    return item.unsigned() orelse error.BadResponse;
}

fn flagOf(m: cbor.Map, label: i64) ResponseError!bool {
    const item = m.getInt(label) orelse return false;
    return item.boolean() orelse error.BadResponse;
}

/// The response to authenticatorGetInfo. The slices point into it.
pub const Info = struct {
    /// All of the response, a map.
    item: cbor.Item,
    fido_2_0: bool = false,
    fido_2_1: bool = false,
    u2f_v2: bool = false,
    aaguid: [16]u8,
    versions: cbor.Array,
    extensions: ?cbor.Array = null,
    /// Null where the authenticator does not name the option.
    resident_key: ?bool = null,
    client_pin: ?bool = null,
    user_verification: ?bool = null,
    pin_uv_auth_token: ?bool = null,
    /// A token got with a PIN cannot make credentials or assertions.
    no_mc_ga_with_pin: ?bool = null,
    make_credential_without_uv: ?bool = null,
    always_uv: ?bool = null,
    /// All of them.
    options: ?cbor.Map = null,
    max_message: u64 = 1024,
    /// The protocol to use: the first in the authenticator's list that is known here.
    protocol: ?pin.Protocol = null,
    max_credentials_in_list: ?u64 = null,
    max_credential_id: ?u64 = null,
    algorithms: ?cbor.Array = null,
    force_pin_change: bool = false,
    min_pin_length: u64 = 4,
    firmware_version: ?u64 = null,
    remaining_credentials: ?u64 = null,

    pub fn parse(bytes: []const u8) ResponseError!Info {
        const m = try body(bytes);
        const aaguid = try bytesOf(m, 3);
        if (aaguid.len != 16) return error.BadResponse;
        const versions = (try required(m, 1)).array() orelse return error.BadResponse;
        var info: Info = .{ .item = .{ .raw = bytes }, .aaguid = aaguid[0..16].*, .versions = versions };
        var it = versions;
        while (it.next()) |v| {
            const name = v.text() orelse return error.BadResponse;
            if (std.mem.eql(u8, name, "FIDO_2_0")) info.fido_2_0 = true;
            // Later versions keep what is used here.
            if (std.mem.eql(u8, name, "FIDO_2_1")) info.fido_2_1 = true;
            if (std.mem.eql(u8, name, "U2F_V2")) info.u2f_v2 = true;
        }
        info.extensions = try arrayOf(m, 2);
        if (m.getInt(4)) |o| {
            const options = o.map() orelse return error.BadResponse;
            info.options = options;
            inline for (.{
                .{ "rk", "resident_key" },
                .{ "clientPin", "client_pin" },
                .{ "uv", "user_verification" },
                .{ "pinUvAuthToken", "pin_uv_auth_token" },
                .{ "noMcGaPermissionsWithClientPin", "no_mc_ga_with_pin" },
                .{ "makeCredUvNotRqd", "make_credential_without_uv" },
                .{ "alwaysUv", "always_uv" },
            }) |x| if (options.get(x[0])) |v| {
                @field(info, x[1]) = v.boolean() orelse return error.BadResponse;
            };
        }
        if (try numberOf(m, 5)) |n| info.max_message = n;
        if (try arrayOf(m, 6)) |list| {
            var protocols = list;
            while (protocols.next()) |p| switch (p.unsigned() orelse return error.BadResponse) {
                1, 2 => |n| if (info.protocol == null) {
                    info.protocol = @enumFromInt(n);
                },
                else => {},
            };
        } else if (info.client_pin != null) {
            // CTAP 2.0 authenticators may leave the list out.
            info.protocol = .one;
        }
        info.max_credentials_in_list = try numberOf(m, 7);
        info.max_credential_id = try numberOf(m, 8);
        info.algorithms = try arrayOf(m, 10);
        info.force_pin_change = try flagOf(m, 12);
        if (try numberOf(m, 13)) |n| info.min_pin_length = n;
        info.firmware_version = try numberOf(m, 14);
        info.remaining_credentials = try numberOf(m, 20);
        return info;
    }

    fn arrayOf(m: cbor.Map, label: i64) ResponseError!?cbor.Array {
        const item = m.getInt(label) orelse return null;
        return item.array() orelse error.BadResponse;
    }
};

/// The response to authenticatorClientPIN. Which members there are depends on the request.
pub const PinResponse = struct {
    key_agreement: ?cbor.Item = null,
    /// Encrypted.
    token: ?[]const u8 = null,
    pin_retries: ?u64 = null,
    /// It wants to be unplugged before the next PIN.
    power_cycle: bool = false,
    uv_retries: ?u64 = null,

    pub fn parse(bytes: []const u8) ResponseError!PinResponse {
        const m = try body(bytes);
        return .{
            .key_agreement = m.getInt(1),
            .token = if (m.getInt(2) != null) try bytesOf(m, 2) else null,
            .pin_retries = try numberOf(m, 3),
            .power_cycle = try flagOf(m, 4),
            .uv_retries = try numberOf(m, 5),
        };
    }
};

fn rpIs(data: *const AuthenticatorData, rp_id: []const u8) bool {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(rp_id, &hash, .{});
    return std.mem.eql(u8, &hash, data.rp_id_hash);
}

/// The response to authenticatorMakeCredential. The slices point into it.
pub const Created = struct {
    format: []const u8,
    data: AuthenticatorData,
    statement: cbor.Item,
    enterprise_attestation: bool,
    large_blob_key: ?[]const u8,

    /// Checks that it answers `request`. The attestation is for the relying party to verify.
    pub fn parse(bytes: []const u8, request: *const MakeCredential) ResponseError!Created {
        const m = try body(bytes);
        const data = AuthenticatorData.parse(try bytesOf(m, 2)) catch return error.BadResponse;
        const attested = data.attested orelse return error.BadResponse;
        if (attested.credential_id.len == 0 or !rpIs(&data, request.rp_id)) return error.BadResponse;
        const key = (attested.public_key.map() orelse return error.BadResponse).getInt(3) orelse return error.BadResponse;
        const algorithm = cose.Algorithm.from(key) orelse return error.BadResponse;
        if (std.mem.findScalar(cose.Algorithm, request.algorithms, algorithm) == null) return error.BadResponse;
        const statement = try required(m, 3);
        if (statement.kind() != .map) return error.BadResponse;
        return .{
            .format = (try required(m, 1)).text() orelse return error.BadResponse,
            .data = data,
            .statement = statement,
            .enterprise_attestation = try flagOf(m, 4),
            .large_blob_key = if (m.getInt(5) != null) try bytesOf(m, 5) else null,
        };
    }

    /// The attestation object of WebAuthn (section 6.5), as `registration.verify` takes it.
    pub fn attestationObject(c: *const Created, buffer: []u8) RequestError![]const u8 {
        var e: cbor.Encoder = .init(buffer);
        try e.map(3);
        try e.text("fmt");
        try e.text(c.format);
        try e.text("attStmt");
        try e.raw(c.statement.raw);
        try e.text("authData");
        try e.bytes(c.data.raw);
        return buffer[0..e.end];
    }
};

/// The response to authenticatorGetAssertion or authenticatorGetNextAssertion. The slices
/// point into it, or into the request.
pub const Assertion = struct {
    credential_id: []const u8,
    data: AuthenticatorData,
    signature: []const u8,
    user_handle: ?[]const u8,
    user_name: ?[]const u8,
    user_display_name: ?[]const u8,
    /// How many credentials there are; the others come with authenticatorGetNextAssertion.
    /// The authenticator's word: bound what is done with it.
    credentials: u64,
    user_selected: bool,
    large_blob_key: ?[]const u8,

    /// Checks that it answers `request`. The signature is for the relying party to verify.
    pub fn parse(bytes: []const u8, request: *const GetAssertion) ResponseError!Assertion {
        const m = try body(bytes);
        const data = AuthenticatorData.parse(try bytesOf(m, 2)) catch return error.BadResponse;
        if (!rpIs(&data, request.rp_id)) return error.BadResponse;
        // Without a user there must be no assertion that says there was one.
        if (!request.user_presence and data.flags.user_present) return error.BadResponse;
        const id = if (m.getInt(1)) |c| id: {
            const descriptor = c.map() orelse return error.BadResponse;
            break :id (descriptor.get("id") orelse return error.BadResponse).bytes() orelse return error.BadResponse;
        } else if (request.allow.len == 1)
            // CTAP 2.0 lets it be left out then.
            request.allow[0]
        else
            return error.BadResponse;
        if (request.allow.len > 0) {
            for (request.allow) |a| {
                if (std.mem.eql(u8, a, id)) break;
            } else return error.BadResponse;
        }
        var a: Assertion = .{
            .credential_id = id,
            .data = data,
            .signature = try bytesOf(m, 3),
            .user_handle = null,
            .user_name = null,
            .user_display_name = null,
            .credentials = try numberOf(m, 5) orelse 1,
            .user_selected = try flagOf(m, 6),
            .large_blob_key = if (m.getInt(7) != null) try bytesOf(m, 7) else null,
        };
        if (m.getInt(4)) |u| {
            const user = u.map() orelse return error.BadResponse;
            a.user_handle = (user.get("id") orelse return error.BadResponse).bytes() orelse return error.BadResponse;
            if (user.get("name")) |n| a.user_name = n.text() orelse return error.BadResponse;
            if (user.get("displayName")) |n| a.user_display_name = n.text() orelse return error.BadResponse;
        } else if (request.allow.len == 0) return error.BadResponse; // needed for discoverable credentials
        return a;
    }
};
