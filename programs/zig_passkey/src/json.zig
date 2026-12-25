//! What `PublicKeyCredential.toJSON()` gives in a browser: RegistrationResponseJSON and
//! AuthenticationResponseJSON (WebAuthn Level 3 section 5.1.8), binary fields in base64url.

const std = @import("std");
const Allocator = std.mem.Allocator;
const registration = @import("registration.zig");
const authentication = @import("authentication.zig");

pub const Error = error{ OutOfMemory, BadResponse };

pub const max_size = 512 * 1024;

fn Credential(comptime Body: type) type {
    return struct {
        id: []const u8,
        rawId: []const u8,
        type: []const u8,
        response: Body,
    };
}

/// Allocates from `arena`, which the result lives in.
pub fn parseRegistration(arena: Allocator, text: []const u8) Error!registration.Response {
    const c = try parse(arena, text, struct { clientDataJSON: []const u8, attestationObject: []const u8 });
    return .{
        .credential_id = try id(arena, c.id, c.rawId),
        .client_data_json = try decode(arena, c.response.clientDataJSON),
        .attestation_object = try decode(arena, c.response.attestationObject),
    };
}

/// Allocates from `arena`, which the result lives in.
pub fn parseAuthentication(arena: Allocator, text: []const u8) Error!authentication.Response {
    const c = try parse(arena, text, struct {
        clientDataJSON: []const u8,
        authenticatorData: []const u8,
        signature: []const u8,
        userHandle: ?[]const u8 = null,
    });
    return .{
        .credential_id = try id(arena, c.id, c.rawId),
        .client_data_json = try decode(arena, c.response.clientDataJSON),
        .authenticator_data = try decode(arena, c.response.authenticatorData),
        .signature = try decode(arena, c.response.signature),
        .user_handle = if (c.response.userHandle) |h| try decode(arena, h) else null,
    };
}

fn parse(arena: Allocator, text: []const u8, comptime Body: type) Error!Credential(Body) {
    if (text.len > max_size) return error.BadResponse;
    const c = std.json.parseFromSliceLeaky(Credential(Body), arena, text, .{ .ignore_unknown_fields = true }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadResponse,
    };
    if (!std.mem.eql(u8, c.type, "public-key")) return error.BadResponse;
    return c;
}

fn id(arena: Allocator, id_text: []const u8, raw: []const u8) Error![]const u8 {
    if (!std.mem.eql(u8, id_text, raw)) return error.BadResponse;
    return decode(arena, raw);
}

fn decode(arena: Allocator, text: []const u8) Error![]const u8 {
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const out = try arena.alloc(u8, decoder.calcSizeForSlice(text) catch return error.BadResponse);
    decoder.decode(out, text) catch return error.BadResponse;
    return out;
}
