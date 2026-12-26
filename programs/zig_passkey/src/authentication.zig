//! Verifying a login: WebAuthn Level 3 section 7.2, from step 5 on. The comments give the step
//! numbers.

const std = @import("std");
const cbor = @import("cbor.zig");
const client_data = @import("client_data.zig");
const cose = @import("cose.zig");
const registration = @import("registration.zig");
const AuthenticatorData = @import("authenticator_data.zig").AuthenticatorData;

pub const Error = client_data.Error || cose.Error || registration.DataError || error{
    /// Not one of the credentials that were asked for.
    CredentialNotAllowed,
    /// The response is for another credential than the record given.
    CredentialIdMismatch,
    UserHandleMissing,
    UserHandleMismatch,
    BadAuthenticatorData,
    /// Eligibility for backup never changes, but here it has.
    BackupEligibilityChanged,
    BadSignature,
    /// The counter did not go up: the authenticator may have been copied.
    CounterNotIncreased,
};

/// What the caller stores for each credential.
pub const Credential = struct {
    id: []const u8,
    /// A COSE_Key.
    public_key: []const u8,
    sign_count: u32,
    backup_eligible: bool,
    backed_up: bool,
    uv_initialized: bool,
};

pub const Response = struct {
    credential_id: []const u8,
    client_data_json: []const u8,
    authenticator_data: []const u8,
    signature: []const u8,
    user_handle: ?[]const u8 = null,
};

/// Step 6: how the caller found the account that `credential` belongs to.
pub const User = union(enum) {
    /// Known before the ceremony; this is the account's user handle.
    known: []const u8,
    /// Looked up by the response's user handle; this is the user handle of the account found.
    discovered: []const u8,
};

pub const Options = struct {
    client: client_data.Expected,
    rp_id: []const u8,
    user_verification: bool,
    user: User,
    credential: Credential,
    /// The IDs in allowCredentials; empty when any would do.
    allowed: []const []const u8 = &.{},
    /// Step 22 leaves this to the relying party. When true, a counter that does not go up is
    /// reported in `Login.counter`, and the record keeps the higher one.
    accept_stale_counter: bool = false,
};

pub const Counter = enum {
    /// Always zero: the authenticator does not count.
    unused,
    increased,
    not_increased,
};

pub const Login = struct {
    /// The record to store in place of the old one (step 24). `uv_initialized` is unchanged:
    /// setting it takes another factor, which is the caller's to ask for.
    credential: Credential,
    user_verified: bool,
    counter: Counter,
    /// A CBOR map from the authenticator.
    extensions: ?cbor.Item,
};

pub fn verify(gpa: std.mem.Allocator, response: Response, options: Options) Error!Login {
    const record = options.credential;
    // 5.
    if (options.allowed.len > 0) {
        for (options.allowed) |id| {
            if (std.mem.eql(u8, id, response.credential_id)) break;
        } else return error.CredentialNotAllowed;
    }
    // 6.
    if (record.id.len == 0 or !std.mem.eql(u8, record.id, response.credential_id)) return error.CredentialIdMismatch;
    switch (options.user) {
        .known => |handle| if (response.user_handle) |h| if (!client_data.equalSecret(h, handle)) return error.UserHandleMismatch,
        .discovered => |handle| if (!client_data.equalSecret(response.user_handle orelse return error.UserHandleMissing, handle)) return error.UserHandleMismatch,
    }
    // 7 to 14, and 20.
    const hash = try client_data.verify(gpa, response.client_data_json, .get, options.client);
    // 15 to 18.
    const data = try AuthenticatorData.parse(response.authenticator_data);
    try registration.checkData(&data, options.rp_id, true, options.user_verification);
    // 19.
    if (data.flags.backup_eligible != record.backup_eligible) return error.BackupEligibilityChanged;
    // 21.
    const item = cbor.parse(record.public_key, .{ .tags = false, .max_depth = 4 }) catch return error.BadKey;
    const key = try cose.Key.parse(item);
    try key.verify(response.signature, &.{ response.authenticator_data, &hash });
    // 22.
    const counter: Counter = if (data.sign_count == 0 and record.sign_count == 0)
        .unused
    else if (data.sign_count > record.sign_count)
        .increased
    else
        .not_increased;
    if (counter == .not_increased and !options.accept_stale_counter) return error.CounterNotIncreased;
    // 24.
    var updated = record;
    updated.sign_count = @max(data.sign_count, record.sign_count);
    updated.backed_up = data.flags.backed_up;
    return .{
        .credential = updated,
        .user_verified = data.flags.user_verified,
        .counter = counter,
        .extensions = data.extensions,
    };
}
