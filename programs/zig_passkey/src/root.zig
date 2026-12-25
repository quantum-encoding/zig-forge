//! zig_passkey: passkeys for a relying party (WebAuthn Level 3), a client for authenticators
//! (CTAP 2.1 over HID), and the CBOR and COSE keys under them. No I/O, no clock, no
//! randomness: the caller brings those. See README.md.

pub const cbor = @import("cbor.zig");
pub const diagnostic = @import("diagnostic.zig");
pub const cose = @import("cose.zig");
pub const der = @import("der.zig");
pub const x509 = @import("x509.zig");
pub const tpm = @import("tpm.zig");
pub const AuthenticatorData = @import("authenticator_data.zig").AuthenticatorData;
pub const attestation = @import("attestation.zig");
pub const client_data = @import("client_data.zig");
pub const registration = @import("registration.zig");
pub const authentication = @import("authentication.zig");
pub const json = @import("json.zig");
pub const ctaphid = @import("ctaphid.zig");
pub const ctap = @import("ctap.zig");
pub const pin = @import("pin.zig");
pub const authenticator = @import("authenticator.zig");
pub const Authenticator = authenticator.Authenticator;

pub const Credential = authentication.Credential;
