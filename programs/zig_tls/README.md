# zig_tls

TLS 1.3 (RFC 8446), server and client, in pure Zig: transport-agnostic handshake cores, a record layer on top of them, and blocking stream wrappers, using only primitives from `std.crypto`.

There is no TLS 1.2 and no 0-RTT, and the client does not resume sessions.

## What it does

Both sides:

- **Cipher suites:** AES-128-GCM, AES-256-GCM, ChaCha20-Poly1305. **Key exchange:** X25519, P-256 and P-384 (a server takes P-384 only if `Config.groups` lists it), with HelloRetryRequest when the client guessed wrong.
- **ALPN**, key updates in both directions (automatic before the AES-GCM record limit), `close_notify`, keying material exporters.
- **QUIC** carriage of the handshake (RFC 9001), without records.

The client:

- **Always authenticates the server:** a chain to roots the caller gives, for the name asked for, valid at the time the caller gives, not barred from signing or from being a TLS server. Then the signature that proves the server has the key. A caller with other rules (a pinned key) writes them as `trust.Policy.custom`; there is no switch to accept anything.
- **Names** (RFC 9525) come from subjectAltName alone: a host name matches a dNSName, `*` standing for one whole first label (also right above a top-level domain: there is no list of public suffixes), and an IP address matches an iPAddress. The common name is not looked at.
- **Chains** (RFC 5280): certificates in any order, extra ones passed over, the root's own dates and limits included. Name constraints on host names and addresses are enforced at every CA. Signatures in the chain: ECDSA, Ed25519, or RSA from 2048 bits, with SHA-256 or better.
- Server keys: Ed25519, ECDSA P-256 and P-384, RSA from 2048 bits (PSS).
- When ALPN is offered, an answer is required unless `require_alpn` is off.

The server:

- **Certificates:** Ed25519 and ECDSA P-256, chosen by SNI and by what the client can verify. Chains from PEM; keys from PKCS#8 or SEC1 PEM. A key held elsewhere (an HSM, an agent) plugs in as `PrivateKey.external`.
- **A certificate for one protocol:** a `Credential` with `alpn` set is used only for a client that offers that protocol alone, by a name the credential answers for. That is what `tls-alpn-01` (RFC 8737) needs. `hs.usesReserved()` says that a connection got one. No session tickets, and never over QUIC.
- **Session tickets:** stateless, sealed with XChaCha20-Poly1305 under a key you rotate, always with a fresh key exchange (`psk_dhe_ke`), bound to the server name.

The core does no I/O, reads no clock and makes no randomness; the caller passes an allocator, `Entropy` and `Clock`. `zig build test` compiles it for freestanding x86_64 and aarch64.

## Tests and details

`zig build test` runs the tests.

- [The handshake core](docs/HANDSHAKE_CORE.md)
- [How it is tested, and against what](docs/TESTING.md)
- [What the audit covered](AUDIT.md)

## What it does not do

- **No DTLS.**
- **No TLS 1.2 or older.** Such peers get a `protocol_version` alert.
- **The client does not resume sessions** (tickets are read past), and has no client certificate: a server that asks gets an empty one.
- **No revocation checks** (OCSP, CRLs), no Certificate Transparency, no certificate policies. A chain with a critical extension this library does not know is refused.
- **Name constraints on anything but host names and addresses** (directory names, mail addresses, URIs) are not compared: a chain that has them and a name of that kind is refused.
- **Bounds on a chain:** 10 certificates, 32 signature checks. `Config.max_message_len` (32 KiB) bounds a ClientHello, so one with thousands of extensions is refused. Of two roots with the same subject name, `std.crypto.Certificate.Bundle` keeps the first.
- **No 0-RTT.** Tickets never invite it. If a client sends early data anyway it is skipped, up to 16 KiB, and never delivered.
- **No RSA keys in a server.** `std.crypto.ff` has constant-time modular exponentiation, but `std.crypto` has no RSA private-key operation, and this library does not write its own. RSA certificates work only through `PrivateKey.external`, with RSA-PSS-SHA256.
- **A server does not ask for client certificates.** No post-quantum key exchange, no OCSP stapling, SCTs, certificate compression, raw public keys, ECH, GREASE or `record_size_limit`. Unknown extensions are ignored, as RFC 8446 requires.
- Every `Connection` holds a 16 KiB record buffer.
- **Constant time** is inherited from `std.crypto` (X25519, P-256, ECDSA, AEADs, base64) and has not been measured here. On CPUs without AES instructions `std.crypto` uses table lookups with software mitigations; put `chacha20_poly1305_sha256` first in `Config.cipher_suites` there. `deinit` wipes every secret from the structures that hold them, and a handshake that fails wipes its own at once; after a failure in the record layer the keys stay until `deinit`. Copies the compiler leaves in registers or on the stack are not wiped.

## Use

Blocking, over a socket:

```zig
const tls = @import("zig_tls");

var cred = try tls.Credential.fromPem(gpa, chain_pem, key_pem);
defer cred.deinit(gpa); // wipes the key
var ring: tls.tickets.Keyring = .{ .current = .generate(tls.system.entropy) };
const config: tls.Config = .{
    .entropy = tls.system.entropy,
    .clock = tls.system.clock,
    .credentials = &.{cred},
    .alpn = &.{"http/1.1"},
    .ticket_keys = &ring, // leave out for no tickets
};

// per connection
var socket: tls.system.Socket = .{ .fd = fd }; // set SO_RCVTIMEO and SO_SNDTIMEO on it
var conn = try tls.Connection.init(gpa, &config, .{});
defer conn.deinit();
const s = tls.Stream(tls.system.Socket).init(&conn, &socket);
try s.handshake(.{ .clock = tls.system.clock, .at_ms = tls.system.clock.now() + 10_000 });
const n = try s.read(&buf); // 0: closed properly; error.Truncated: cut off
try s.writeAll("hello");
try s.close();
```

A client, the same way:

```zig
var roots: tls.trust.Bundle = .empty; // std.crypto.Certificate.Bundle
defer roots.deinit(gpa);
try roots.rescan(gpa, io, now); // the system's, or tls.trust.addRootsFromPem(gpa, &roots, pem, seconds)
const config: tls.ClientConfig = .{
    .entropy = tls.system.entropy,
    .server_name = "example.com", // or an IP address
    .trust = .{ .roots = &roots },
    .now = seconds, // Unix time, for certificate validity
    .alpn = &.{"h2"},
};
var conn = try tls.ClientConnection.init(gpa, &config, .{});
defer conn.deinit();
const s = tls.ClientStream(tls.system.Socket).init(&conn, &socket);
try s.handshake(deadline); // error.UnknownCa, .CertificateExpired, .CertificateNameMismatch, …
try conn.hs.exportKeyingMaterial("EXPORTER-my-label", context, &key);
```

In an event loop, use `Connection` or `ClientConnection` directly:

| Call | When |
|---|---|
| `recvBuffer()` then `received(n)` | the socket is readable; an empty buffer means `read` first |
| `read(out)` | after `received`; 0 means nothing yet, or the end if `peerClosed()` |
| `write(data)` | returns how much was taken: 0 before the handshake completes or while `max_pending_output` waits |
| `pendingOutput()` then `outputSent(n)` | the socket is writable; also after an error, to send the alert |
| `transportClosed()` | end of stream; `error.Truncated` without a `close_notify` |
| `close()` | queues `close_notify` |

`tools/server.zig` and `tools/client.zig` are complete small programs.
