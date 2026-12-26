//! Registering a new credential: WebAuthn Level 3 section 7.1, from step 5 on. The comments
//! give the step numbers.

const std = @import("std");
const attestation = @import("attestation.zig");
const cbor = @import("cbor.zig");
const client_data = @import("client_data.zig");
const cose = @import("cose.zig");
const x509 = @import("x509.zig");
const AuthenticatorData = @import("authenticator_data.zig").AuthenticatorData;
const Credential = @import("authentication.zig").Credential;

pub const Error = client_data.Error || attestation.Error || x509.PathError || cose.Error || error{
    BadAttestationObject,
    BadAuthenticatorData,
    RpIdMismatch,
    UserNotPresent,
    UserNotVerified,
    /// Backed up, yet not eligible for backup.
    BadBackupState,
    /// Not one of the algorithms that were offered.
    AlgorithmNotOffered,
    UnsupportedAttestationFormat,
    /// The caller's policy wants a better attestation than this one.
    AttestationNotAccepted,
    CredentialIdMismatch,
};

pub const max_attestation_object = 128 * 1024;

pub const default_algorithms = [_]cose.Algorithm{ .es256, .eddsa, .rs256 };

/// Step 24. Every statement is verified, whatever is chosen here.
pub const Trust = union(enum) {
    /// For sites that do not care which authenticator it is. `Registration.trusted` is false.
    any,
    /// Only certificates that lead to one of these (DER), chosen by the caller for the
    /// authenticators it accepts, for example from the FIDO Metadata Service.
    anchors: []const []const u8,
};

pub const Options = struct {
    client: client_data.Expected,
    rp_id: []const u8,
    /// Whether the user must have been verified, by a PIN or a biometric.
    user_verification: bool,
    /// Made with `mediation: "conditional"`: the user need not have been present.
    conditional: bool = false,
    /// What was offered in pubKeyCredParams.
    algorithms: []const cose.Algorithm = &default_algorithms,
    trust: Trust,
    /// Seconds since 1970; looked at only with `Trust.anchors`.
    now: i64,
    attestation: attestation.Options = .{},
};

pub const Response = struct {
    client_data_json: []const u8,
    attestation_object: []const u8,
    /// `rawId`. Null if the caller has not got it; the one in the authenticator data counts.
    credential_id: ?[]const u8 = null,
};

/// The slices point into the response.
pub const Registration = struct {
    credential_id: []const u8,
    /// The COSE_Key, to be stored as it is.
    public_key: []const u8,
    algorithm: cose.Algorithm,
    sign_count: u32,
    /// The authenticator's model, as it says. Vouched for only when `trusted`, and not at all with
    /// "fido-u2f", whose signature leaves out the AAGUID, the flags and the counter.
    aaguid: [16]u8,
    user_present: bool,
    user_verified: bool,
    backup_eligible: bool,
    backed_up: bool,
    format: attestation.Format,
    attestation_type: attestation.Type,
    /// The certificates lead to one of the caller's anchors.
    trusted: bool,
    path: attestation.TrustPath,
    /// A CBOR map from the authenticator.
    extensions: ?cbor.Item,

    /// What to store with the user's account (step 27).
    pub fn credential(r: *const Registration) Credential {
        return .{
            .id = r.credential_id,
            .public_key = r.public_key,
            .sign_count = r.sign_count,
            .backup_eligible = r.backup_eligible,
            .backed_up = r.backed_up,
            .uv_initialized = r.user_verified,
        };
    }
};

/// The caller still has to refuse a credential ID that is registered already (step 26).
pub fn verify(gpa: std.mem.Allocator, response: Response, options: Options) Error!Registration {
    // 5 to 12.
    const hash = try client_data.verify(gpa, response.client_data_json, .create, options.client);
    // 13.
    if (response.attestation_object.len > max_attestation_object) return error.BadAttestationObject;
    const object = cbor.parse(response.attestation_object, .{ .tags = false, .max_depth = 8 }) catch return error.BadAttestationObject;
    const fields = object.map() orelse return error.BadAttestationObject;
    const format_name = (fields.get("fmt") orelse return error.BadAttestationObject).text() orelse return error.BadAttestationObject;
    const statement = fields.get("attStmt") orelse return error.BadAttestationObject;
    const data_bytes = (fields.get("authData") orelse return error.BadAttestationObject).bytes() orelse return error.BadAttestationObject;
    const data = try AuthenticatorData.parse(data_bytes);
    const attested = data.attested orelse return error.BadAuthenticatorData;
    // 14 to 17.
    try checkData(&data, options.rp_id, !options.conditional, options.user_verification);
    // 20.
    const key = try cose.Key.parseNew(attested.public_key);
    if (std.mem.findScalar(cose.Algorithm, options.algorithms, key.algorithm) == null) return error.AlgorithmNotOffered;
    // 21, 22.
    const format = attestation.Format.from(format_name) orelse return error.UnsupportedAttestationFormat;
    var result: Registration = .{
        .credential_id = attested.credential_id,
        .public_key = attested.public_key.raw,
        .algorithm = key.algorithm,
        .sign_count = data.sign_count,
        .aaguid = attested.aaguid,
        .user_present = data.flags.user_present,
        .user_verified = data.flags.user_verified,
        .backup_eligible = data.flags.backup_eligible,
        .backed_up = data.flags.backed_up,
        .format = format,
        .attestation_type = undefined,
        .trusted = false,
        .path = .{},
        .extensions = data.extensions,
    };
    result.attestation_type = try attestation.verify(format, .{
        .statement = statement.map() orelse return error.BadAttestationStatement,
        .data = &data,
        .key = &key,
        .client_data_hash = &hash,
        .options = options.attestation,
    }, &result.path);
    // 23, 24.
    switch (options.trust) {
        .any => {},
        .anchors => |anchors| {
            if (result.path.len == 0) return error.AttestationNotAccepted;
            try x509.verifyPath(result.path.certificates(), anchors, .{ .now = options.now, .sha1 = options.attestation.sha1 });
            result.trusted = true;
        },
    }
    // 25: the parser takes none longer than 1023 bytes. An empty one identifies nothing.
    if (attested.credential_id.len == 0) return error.BadAuthenticatorData;
    if (response.credential_id) |id| if (!std.mem.eql(u8, id, attested.credential_id)) return error.CredentialIdMismatch;
    return result;
}

pub const DataError = error{ RpIdMismatch, UserNotPresent, UserNotVerified, BadBackupState };

pub fn checkData(data: *const AuthenticatorData, rp_id: []const u8, presence: bool, verification: bool) DataError!void {
    var rp_id_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(rp_id, &rp_id_hash, .{});
    if (!std.mem.eql(u8, &rp_id_hash, data.rp_id_hash)) return error.RpIdMismatch;
    if (presence and !data.flags.user_present) return error.UserNotPresent;
    if (verification and !data.flags.user_verified) return error.UserNotVerified;
    if (data.flags.backed_up and !data.flags.backup_eligible) return error.BadBackupState;
}
