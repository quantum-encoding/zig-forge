//! zig_tls: the server side of TLS 1.3 (RFC 8446). See README.md for scope.
//!
//! - `Handshake`: the handshake alone, for QUIC or any other carrier of handshake bytes.
//! - `Connection`: the handshake plus the record layer, sans-I/O.
//! - `Stream`: a blocking wrapper for `Connection`.
//! - `Credential`: certificate chain and key, from PEM.
//! - `system`: randomness and a clock from the operating system.

pub const handshake = @import("handshake.zig");
pub const Handshake = handshake.Handshake;
pub const Config = handshake.Config;
pub const HandshakeOptions = handshake.Options;
pub const Extension = handshake.Extension;
pub const Event = handshake.Event;
pub const Level = handshake.Level;
pub const Side = handshake.Side;
pub const Entropy = handshake.Entropy;
pub const Clock = handshake.Clock;

pub const key_schedule = @import("key_schedule.zig");
pub const CipherSuite = key_schedule.CipherSuite;
pub const Hash = key_schedule.Hash;
pub const Secret = key_schedule.Secret;
pub const Transcript = key_schedule.Transcript;
pub const expandLabel = key_schedule.expandLabel;

pub const messages = @import("messages.zig");
pub const AlertDescription = messages.AlertDescription;
pub const NamedGroup = messages.NamedGroup;
pub const SignatureScheme = messages.SignatureScheme;
pub const Error = messages.Error;
pub const alertFor = messages.alertFor;

pub const credentials = @import("credentials.zig");
pub const Credential = credentials.Credential;
pub const PrivateKey = credentials.PrivateKey;

pub const tickets = @import("tickets.zig");

pub const record = @import("record.zig");
pub const connection = @import("connection.zig");
pub const Connection = connection.Connection;
pub const Stream = @import("stream.zig").Stream;

/// Not for freestanding targets, which bring their own `Entropy` and `Clock`.
pub const system = @import("system.zig");

test {
    _ = @import("wire.zig");
    _ = credentials;
}
