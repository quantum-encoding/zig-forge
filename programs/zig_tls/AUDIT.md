# Audit of zig_tls

25 Dec 2026, starting from commit `27b3283e`; the reserved credentials that zig_acme added
(`b21f209d`) are included. The auditor did not write the library.

**Verdict: promote**, for exactly this scope: TLS 1.3 (RFC 8446) as a server and as a client,
over a byte stream (`Connection`, `ClientConnection`, `Stream`, `ClientStream`) or as the
handshake of QUIC (`Handshake`, `ClientHandshake`, RFC 9001), with server certificates checked by
`trust` against roots and a time the caller gives. Not part of the scope: what the README lists
as not supported, `tools/`, and what `PrivateKey.external` or `Policy.custom` do.

A user should know: there is no revocation check; the time and the roots are the caller's; a
network server needs the deadlines of `Stream.handshake` or its own; and nobody has measured
whether the primitives of `std.crypto` run in constant time.

## The four rules

1. **Anchors from outside.** Fetched again: RFC 8448, 8410 and 9500 (sha256 as cited).
   `tools/extract_rfc8448.py` writes the same `testdata/rfc8448.txt` byte for byte, and
   the keys in `src/test_keys.zig` are the RFCs' own, two of them wrapped in PKCS#8.
   Without the tests in which this library talks to itself, both roles are still covered by the
   RFC 8448 traces, by hand-written messages and by the other implementations below.
2. **Name.** TLS, both roles. The README's first sentences say 1.3 only.
3. **build.zig** exposes the module `zig_tls` and has `test`.
4. **README** agrees with the source after the changes below; its numbers were run again,
   except the line about chronyd.

## Checked

All on Linux x86_64 with the forge's Zig 0.17.0.

- All of `src/` read against RFC 8446, 5280 §4.2 and §6, 9525, 7301, 8449 and 9001 §4 and §8;
  `tools/` read too.
- 79 tests from fresh caches in Debug, ReleaseSafe and ReleaseSmall, and the freestanding builds.
- x509-limbo with BetterTLS, 9,772 chains: 9,718 as expected, 54 listed exceptions
  (`tools/limbo_exceptions.txt`), no other difference.
- 217,065 random chains, signed and judged by Go 1.27.5's `crypto/x509`: 416 differences, all
  explained. 363 we accept and Go does not: Go counts self-issued CAs towards a path length and
  holds them to name constraints, which RFC 5280 §6.1 does not. A third check, written for this
  over pyca/cryptography, finds a valid path in each of them. 53 have a constraint on mail
  addresses, which is refused here by design.
- BoGo: 473 passed, 0 failed, 7,526 unimplemented. The list of disabled tests and the
  shim were read. With the shim's exit for older versions taken out, four TLS 1.3 tests come to
  light: three are about TLS 1.2 after all, and in the fourth a garbage record version is
  refused, as BoGo wants.
- tlsfuzzer `51aad6e9` with tlslite-ng 0.9.0b2, every `test-tls13-*` script against
  `tools/server.zig`: 18 scripts pass in full, among them `lengths` (1,002), `finished` (42),
  `keyupdate` (62), `hrr`, `ccs`, `record-padding`, `zero-length-data`. Every failure in the
  others was traced to a feature the README lists as missing (CCM, FFDHE, X448, brainpool, TLS 1.2,
  external PSKs, client certificates), to a bound, to the number of tickets a script expects, or
  to the choice of alert. The scripts were patched to accept an ECDSA certificate. In some runs of `finished` its 128 KiB case gets the
  right alert at a moment the script does not expect it.
- rustls 0.23.49 as client and as server: 96 of 96 over suites, groups, kinds of certificate,
  retry, resumption, ALPN and exported keys.
- `tools/interop.py` 35 of 35, `tools/interop_client.py` 32 of 32.
- `tools/soak.zig`, written for this audit: both ends on a simulated network with random calls,
  half of the runs with damaged bytes. 393,589 runs, 31 GB, no failure.
- `zig build test --fuzz=100K`: 202,705 runs, no failure.
- Mutations: all 126 written by hand are caught, the author's and this audit's. Then each of the
  164 lines `if (…) return error.X;` was switched off in turn: 137 were caught, one was redundant
  and is gone, and 26 now have a test (`MUTATIONS.md`).
- Secret erasure, by searching the freed heap and the structures for every secret of 40 closed,
  40 broken and 14 abandoned connections, in ReleaseSafe and ReleaseFast: none left after `deinit`.
- Consumers on this version: zerve 36, zig_quic 142, zntp 72, zig_dns_server 28, zig_acme 36
  tests pass, and zig_http2's TLS example builds. How each calls the API was read.

## Changed

- `trust` finds a path through certificates in any order, reads extensions strictly, enforces
  name constraints on host names and addresses, and checks the root's dates and path length.
  Names come from subjectAltName only. Signatures in a chain need SHA-256 and RSA keys 2048 bits.
- A host name with the root's dot is sent and matched without it.
- Nothing is queued after `close_notify`, and a side that keeps writing still answers requests
  for a key update.
- `Stream.handshake` returns the connection's own error.
- A ClientHello with `legacy_version` 0x0300 or less gets `protocol_version`; an alert without
  content gets `unexpected_message`.
- A test for every check that had none; `tools/limbo.zig`, `tools/soak.zig`; `tools/mutate.py`
  can switch off each check in turn and first makes sure that the unchanged suite is green.

## Not checked

- Timing. Comparisons of secrets use `std.crypto.timing_safe`; nothing was measured.
- Copies of secrets in registers and on the stack.
- Running on macOS, on big-endian or 32-bit machines, or without AES instructions.
- After a failure in the record layer the keys stay in memory until `deinit`; this was seen, and
  is documented in the README.
