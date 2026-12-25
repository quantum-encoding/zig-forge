# zig_quic

`zig_quic` is QUIC version 1 (RFC 9000, 9001, 9002), client and server, and HTTP/3 (RFC 9114)
with QPACK (RFC 9204) on top of it, in Zig without C or outside packages.

The core does no I/O: datagrams and the time go in; datagrams, a deadline and events come out.
The caller supplies the allocator, the clock and the randomness, so it also compiles for
freestanding targets. `src/udp.zig` is a thin socket layer for Linux and macOS.

It uses two libraries of this repository: `zig_tls` (the TLS 1.3 handshake of both sides, and
the key schedule) and `zig_http2` (the Huffman code). A client is set up with a
`quic.tls.ClientConfig`, a server with a `quic.tls.Config`. Every cryptographic primitive is
`std.crypto`'s.

Audited on 25 Dec 2026: `AUDIT.md` says what was checked, what was not, and for which scope.

## Using it

```zig
// build.zig.zon: .zig_quic = .{ .path = "../zig_quic" }
const quic = @import("zig_quic");

const q = try quic.Connection.initClient(gpa, .{ .config = &config, .tls = &tls_config, .server = addr, .now = now() });
var h: quic.h3.Connection = .init(gpa, q, .{});
while (!q.isDone()) {
    while (socket.receive(&buf)) |d| q.receive(now(), d.from, d.bytes);
    q.onTimeout(now());
    while (q.nextEvent()) |ev| {
        h.onQuic(now(), ev);
        while (h.nextEvent()) |x| ...           // connected, headers, body, finished, closed
    }
    while (q.poll(now(), &buf)) |d| socket.send(d.to, d.bytes);
    socket.wait(q.deadline(now()));
}
```

A server puts `quic.Endpoint` in front: it owns the connections of one socket and has the same
four calls. `examples/h3_server.zig` and `examples/h3_client.zig` are complete programs;
`interop/echo.zig` uses QUIC streams without HTTP.

```sh
zig build                         # the example client and server, in zig-out/bin
zig build test                    # everything below under "Tests"
zig build test-codec              # only the parsers and vectors; quick to compile
zig build soak                    # the long-running fuzzer, zig-out/bin/soak
zig-out/bin/h3_server 4433 cert.pem key.pem
curl --http3-only --cacert ca.pem https://localhost:4433/bytes/1000000 -o /dev/null
```

Built and tested with the forge's Zig 0.17.0 (`scripts/zig-toolchain.sh`), on x86_64 Linux. The
macOS code paths compile only; nothing was run there.

## What is in it

- Handshake with AES-128-GCM, AES-256-GCM and ChaCha20-Poly1305; X25519, P-256 and
  P-384; HelloRetryRequest. The client always authenticates the server: ECDSA P-256 and P-384,
  Ed25519 and RSA-PSS (2048, 3072 and 4096 bits), chain, name, dates and key usage. There is no
  switch to turn that off; a program with rules of its own writes them as a `custom` policy.
- Retry with encrypted, address-bound, expiring tokens; the 3x anti-amplification limit;
  Version Negotiation; stateless reset, sent by servers and recognised by clients.
- Loss detection, probe timeouts, NewReno, persistent congestion, pacing.
- Streams with flow control, reset, STOP_SENDING, and stream limits.
- Connection ID issue and retirement; key update started by either side and forced before the
  AEAD's limits; a server that follows a client to a new address and validates it.
- HTTP/3 requests, responses, interim responses, trailers, GOAWAY, cancellation; every message
  checked for well-formedness in both directions. QPACK with the dynamic table both ways.
- TLS secrets in the NSS key log format, only when the program asks for it.

## What is not supported

- 0-RTT, session resumption, client certificates.
- QUIC version 2 and any version other than 1.
- Client-initiated migration and the server's preferred address (parsed, then ignored).
- Path MTU discovery: datagrams are 1200 bytes unless `Config.max_datagram` says otherwise.
- ECN: packets are not marked, and marks on received ones are not reported.
- NEW_TOKEN: a server sends none, a client ignores them. Address validation is by Retry.
- Datagrams (RFC 9221), server push, extended CONNECT, WebTransport, HTTP/3 priorities.
- 1-RTT packets that arrive before the handshake completes are dropped, not kept; the sender
  repeats them.
- `Endpoint` does not recognise a stateless reset from a client: it finds connections by their
  ID, which a reset does not carry. Such a connection ends by its idle timeout.
- Of several PATH_CHALLENGE frames that arrive between two calls of `poll`, the last is answered.
- On an apparent address change the server challenges the new address only, not the old one too
  (RFC 9000 section 9.3.3), and an attacker on the path can cause a detour until validation fails.
- QPACK never risks blocking a stream: our encoder uses an entry once it is acknowledged.
- `Endpoint` looks through all its connections to find the next deadline and event. That is fine
  for thousands of connections, not for hundreds of thousands.
- `std.crypto`'s certificate checks do not cover revocation, and refuse name constraints.

## Limits on a hostile peer

Everything a peer can make us remember has a bound:

| What | Bound |
|---|---|
| Received bytes not yet read | `receive_window` (4 MiB) per connection, `stream_receive_window` (1 MiB) per stream |
| Open streams from the peer | `max_streams_bidi`, `max_streams_uni` (100 each) |
| Separate pieces of one stream | 1024, then the connection is closed |
| CRYPTO data ahead of TLS | 64 KiB per level; one TLS message at most 64 KiB |
| Received packet number ranges | 64; older numbers count as received |
| Peer connection IDs / retirements owed | 4 / 32 |
| Sent packets remembered that nothing depends on | none once 1024 are waiting for an acknowledgment |
| Buffer kept by a stream whose bytes were all read | 16 KiB |
| Connections, and handshakes without Retry | 10 000 and 256 per `Endpoint` |
| Stateless resets | 200 per second, each smaller than its cause |
| One HTTP field section | 64 KiB decoded, counted as RFC 9114 section 4.2.2 does; its encoded form can take up to four times that while it arrives |
| QPACK dynamic table / blocked streams | 4096 bytes / 16 |

## Tests

`zig build test` runs 142 tests:

| Anchor | Source | Result |
|---|---|---|
| RFC 9001 Appendix A, all of it: keys, client and server Initial, Retry, ChaCha20 packet, key update | `testdata/rfc9001_appendix_a.txt`, cut from the RFC by `tools/extract_rfc9001.py` | byte for byte |
| RFC 9000 Appendix A.1 to A.3 examples | in `src/codec_test.zig` | all |
| RFC 9204 Appendix B, all five examples | `testdata/rfc9204_appendix_b.txt`, cut by `tools/extract_rfc9204.py` | all |
| QPACK by six other encoders (f5, ls-qpack, nghttp3, proxygen, qthingey, quinn) | `testdata/qifs`, from github.com/qpackers/qifs at da52cd9 (its licence and `SHA256SUMS` beside it) | 432 of 432 field sections |
| qifs `encoded/errors` | copied into `src/qpack_test.zig` | 10 of 12 refused; err9 and err10 were written for an older draft's static table and are valid in RFC 9204 |

The extracted files name the RFC's URL and the sha256 of the text they were cut from.

Zig's coverage-guided fuzzer ran 1,005,487 inputs through the packet, frame, transport
parameter, QPACK and message parsers without a finding (25 Dec 2026):

```sh
zig build test-codec --fuzz=1M -Dtest-filter="fuzz: every" -Doptimize=ReleaseSafe
```

On x86_64 Linux it needs an optimised build; the Debug backend adds no coverage points.

The rest are our own: whole connections on a virtual network with seeded loss, reordering,
duplication and corruption (`src/sim.zig`); a peer with valid keys that breaks one rule at a
time and must be answered with the RFC's error code (`src/hostile_test.zig`,
`src/h3_test.zig`); each byte of the server's TLS flight changed in turn; allocation failure at
every point; random bytes at every parser; one test for each rule nothing else would miss
(`src/rules_test.zig`), and what must stay bounded over time (`src/audit_test.zig`).
`MUTATIONS.md` lists the checks that were broken on purpose, and the tests that noticed.

`src/soak.zig` is a second fuzzer, aware of the protocol's structure: it seals frames, HTTP/3
and QPACK bytes with the real keys, near the edges of what the connection's state allows, or
lets allocations fail under honest traffic. It checks for leaks, memory, timers that stick and
the 3x limit. `AUDIT.md` has the length of the runs.

```sh
zig build soak && zig-out/bin/soak quic 1 60      # also h3 and oom: first seed, seconds
```

## Interop

`interop/run.py` runs these on loopback, 31 of 31 on 25 Dec 2026:

| Peer | Runs |
|---|---|
| aioquic 1.10.0 | client and server: large and many streams, Retry, key update, new connection ID, NAT rebind, HTTP/3 with dynamic QPACK (ls-qpack) |
| quic-go 0.67.0 | client and server: large and many streams, Retry, key update, HTTP/3 |
| curl 8.24.0 (ngtcp2 1.26.0, nghttp3 1.19.0) | client: GET, POST, HEAD, 200 parallel requests |
| TShark 4.0.17 | decrypts our packets, through a key update, with our key log |
| h3spec 0.1.15 | client that breaks one rule at a time: 85 of 85 cases answered as the RFCs say, 1 skipped (0-RTT) |

```sh
python3 -m venv v && v/bin/pip install aioquic==1.10.0
(cd interop/quicgo && go mod init quicgo && go get github.com/quic-go/quic-go@v0.67.0 && go mod tidy && go build)
zig build interop-peers -Doptimize=ReleaseSafe
python3 -I interop/run.py --python v/bin/python --quicgo interop/quicgo/quicgo
```

The certificates used there and in the tests are signed with keys that RFC 9500 and RFC 8410
publish for testing. They protect nothing.
