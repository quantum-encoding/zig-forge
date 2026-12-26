//! Bounds on everything a server, a file or a caller can make this library hold.

/// JSON responses: directory, account, order, authorization, renewal information, problems.
pub const max_json = 256 * 1024;
/// A PEM certificate chain.
pub const max_chain_pem = 256 * 1024;
pub const max_chain_len = 10;
pub const max_url = 2048;
pub const max_nonce = 256;
/// RFC 8555 section 8.1 wants at least 128 bits, 22 characters; servers use 43.
pub const max_token = 256;
/// `token "." thumbprint`.
pub const max_key_authorization = max_token + 1 + 43;
/// Names in one certificate.
pub const max_names = 100;
/// RFC 1035 section 2.3.4, without the final dot.
pub const max_name = 253;
/// All bodies of one client together, which stay in its arena.
pub const max_received = 8 * 1024 * 1024;
/// Longest wait taken from a Retry-After header while polling.
pub const max_retry_after_s = 60;
/// Times one request is sent again because of its nonce or a failed connection.
pub const max_resends = 4;
