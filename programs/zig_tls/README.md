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

## The handshake core, for QUIC and other carriers

`Handshake` takes the client's handshake bytes per encryption level and returns ordered events. It does no I/O, and it takes its allocator, randomness and clock from the caller.

```zig
const tls = @import("zig_tls");

var hs = tls.Handshake.init(gpa, &config, .{ .transport = .{ .quic = .{} } });
defer hs.deinit(); // wipes every secret

// `bytes`: the next in-order piece of that level's CRYPTO stream, cut anywhere.
hs.feed(level, bytes) catch return closeConnection(0x0100 + @as(u16, @intFromEnum(hs.alert().?)));
while (hs.nextEvent()) |event| switch (event) {
    .peer_transport_parameters => |blob| {},   // the client's 0x39 extension; valid until deinit
    .need_transport_parameters => {            // paused before ServerHello
        try hs.setTransportParameters(ours);   // then keep draining events
    },
    .write => |w| {},                          // w.bytes into w.level's CRYPTO stream
    .secret => |s| {},                         // s.level, s.side, s.suite, s.secret.slice()
    .complete => {},                           // the client's Finished checked out
};
```

| Name | What it is |
|---|---|
| `Handshake.init(gpa, *const Config, HandshakeOptions)` | One connection. `Config` is shared and read-only. |
| `feed(Level, []const u8) Error!void` | Client bytes in. Bounded by `Config.max_message_len`. Drain events before the next call. |
| `nextEvent() ?Event` | Events in the order they must be acted on. |
| `setTransportParameters([]const u8) Error!void` | Answers `need_transport_parameters`. Or set `.quic.transport_parameters` up front and the pause never happens. |
| `alert() ?AlertDescription` | After an error: the TLS alert code (`enum(u8)`). |
| `alpn()`, `serverName()`, `suite`, `resumed` | What was negotiated; valid from the first `secret` event. |
| `exportKeyingMaterial(label, context, out)` | RFC 8446 section 7.5, once complete. |
| `updateKeys(ask_peer)` | TLS KeyUpdate; an error in QUIC mode. |
| `Level` | `initial`, `handshake`, `application` |
| `Side` | `client`, `server`: whose sending the secret protects |
| `Secret` | 32 or 48 bytes, `slice()` |
| `expandLabel(Hash, secret, label, context, out)` | HKDF-Expand-Label, for `"quic key"`, `"quic iv"`, `"quic hp"`, `"quic ku"`. `suite.hash()` gives the `Hash`. |

Event order for a full handshake: `write initial` (ServerHello), `secret handshake server`, `secret handshake client`, `write handshake` (EncryptedExtensions to Finished), `secret application server`; then after the client's Finished `secret application client`, `complete`, and, with ticket keys configured, `write application` (NewSessionTicket). A HelloRetryRequest is one more `write initial` before all that.

QUIC mode (`.transport = .quic`) follows RFC 9001: a non-empty `legacy_session_id` is refused (`illegal_parameter`), a missing `quic_transport_parameters` is `missing_extension`, no ALPN overlap or no ALPN at all is `no_application_protocol`, a TLS KeyUpdate is `unexpected_message`, and tickets never carry `max_early_data_size`. ChangeCipherSpec belongs to the record layer, so it does not exist here.

`ClientHandshake` has the same shape. `init(gpa, *const ClientConfig, ClientOptions)`, then `start()` queues the ClientHello; `.transport = .{ .quic = our_transport_parameters }`. Its events: `write initial`; after the ServerHello `secret handshake server` and `client`; then, once the server's certificate and Finished check out, `peer_transport_parameters`, `write handshake`, `secret application server` and `client`, `complete`.

Rules for the caller: act on events in order; copy or use a `secret` before the next call; do not move the `Handshake` while events are pending.

## Evidence

Run on Linux x86_64 with Zig 0.17.0 (`~/.local/zig-0.17.0-p2`), 25 Dec 2026.

| Anchor | Result | How |
|---|---|---|
| RFC 8448 traces, sections 3 (1-RTT), 5 (HelloRetryRequest, P-256) and 7 (compatibility mode), as the server and as the client: every byte sent and all secrets; section 4's PSK and binder | all match | `zig build test` |
| RFC 8410 and RFC 9500 published keys | load, with the right public keys | `zig build test` |
| 14 bad chains in the manner of badssl.com (expired, wrong name, untrusted, missing intermediate, …), made with OpenSSL, which agrees on which are bad; 24 more cases for names, constraints, algorithms and path building | each accepted, or refused for its own reason | `zig build test`, `tools/make_chains.sh` |
| x509-limbo at `815c1fbd` (with BetterTLS): 9,772 chains judged by `trust` | 9,718 as x509-limbo expects; 54 otherwise on purpose, each listed with its reason; 38 more ask for something it has no input for | `tools/limbo.sh <work-dir>` |
| `std.crypto.tls.Client` against our server, every suite and group, P-256 certificate | 6 of 6 | `zig build test` |
| BoringSSL's BoGo runner at `9ad24e37`, server and client tests, exact errors and alerts | 473 passed, 0 failed; 7,526 "unimplemented" | `tools/bogo.sh <work-dir>` |
| OpenSSL 4.1.1 `s_client`, curl 8.24.0, Go 1.27.5, Python 3.14 (OpenSSL 3.5.10) as clients | 35 of 35 | `tools/interop.py <work-dir>` |
| OpenSSL `s_server`, Go and Python as servers, exported keys compared | 32 of 32 | `tools/interop_client.py <work-dir>` |
| chronyd 4.9 (GnuTLS) as an NTS server derives the same exported keys | yes | `../zntp/tools/chrony_nts_query.py` |
| rustls 0.23.49, both ways: suites, groups, retry, resumption, ALPN, exported keys | 96 of 96 | see `AUDIT.md` |
| tlsfuzzer at `51aad6e9`, against `tools/server.zig` | 18 scripts pass in full; the others ask for features listed above or for other alerts | see `AUDIT.md` |
| Mutation tests | 126 written by hand, all caught; each of the 163 lines `if (…) return error.X;` switched off in turn, all caught | `MUTATIONS.md` |

Notes on those:

- As the client, the RFC's ClientHello and private key stand in for ours, since the RFC's client offers extensions this one has no use for.
- The RFC's server has an RSA key. The replay supplies the recorded CertificateVerify signature through `PrivateKey.external`, after checking that the right bytes were given to be signed, and passes through the two informational extensions the RFC's server adds to EncryptedExtensions. Section 4 itself (accepted 0-RTT) and section 6 (client certificates) are out of scope.
- BoGo's "unimplemented" tests are DTLS, older versions, resuming clients and features listed above. The tests turned off, each with its reason, are in `tools/bogo_config.json`; most are extensions this server ignores, and a few are places where BoringSSL picks another alert.
- Zig 0.17.0's `std.crypto.tls.Client` cannot verify Ed25519 server signatures (it offers the scheme, then refuses it), so those clients need the P-256 certificate. The suite pins that behaviour; OpenSSL, Go and BoGo cover Ed25519.
- A client and a server on a simulated network that cuts, alters, drops and repeats bytes, with random calls on both sides (`zig build soak`, then `zig-tls-soak <seed> <seconds>`): 393,589 runs, no failure.
- Hostile input: 40,000 mutated ClientHellos, 20,000 random connections, 3,000 authenticated clients sending nonsense, and 20,000 mutated server flights (none of which completes) on every `zig build test`, with safety checks on. With coverage guidance (`zig build test --fuzz=100K`): 202,705 runs over the two fuzz targets (messages to the server, messages to the client), no failure, 2,214 of 15,130 coverage points.

`zig build test` builds the tests as ReleaseSafe; `-Dtest-optimize=debug` compiles sooner and does a twentieth of the fuzzing.
