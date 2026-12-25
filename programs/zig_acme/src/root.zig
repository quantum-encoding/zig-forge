//! zig_acme: certificates from an ACME server (RFC 8555). See README.md for scope.
//!
//! - `Client`: account, order, challenges, certificate, renewal information. No I/O of its own.
//! - `renewal`: when to renew.
//! - `x509`, `jws`, `keys`: requests and keys, for those who need the parts.
//!
//! The parts that use an operating system are the module `zig_acme_os`.

pub const client = @import("client.zig");
pub const Client = client.Client;
pub const Options = client.Options;
pub const Env = client.Env;
pub const Request = client.Request;
pub const Response = client.Response;
pub const TransportError = client.TransportError;
pub const Error = client.Error;
pub const Problem = client.Problem;
pub const Solver = client.Solver;
pub const Challenge = client.Challenge;
pub const ChallengeType = client.ChallengeType;
pub const Issued = client.Issued;
pub const printable = client.printable;

pub const jws = @import("jws.zig");
pub const ExternalAccount = jws.ExternalAccount;
pub const KeyPair = jws.KeyPair;
pub const keys = @import("keys.zig");
pub const x509 = @import("x509.zig");
pub const names = @import("names.zig");
pub const renewal = @import("renewal.zig");
pub const time = @import("time.zig");
pub const der = @import("der.zig");
pub const limits = @import("limits.zig");

/// zig_tls, whose `Entropy`, `Clock` and `Credential` this library shares.
pub const tls = @import("zig_tls");

test {
    _ = client;
    _ = der;
    _ = names;
    _ = renewal;
    _ = time;
    _ = x509;
}
