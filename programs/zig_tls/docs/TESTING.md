# How zig_tls is tested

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
| tlsfuzzer at `51aad6e9`, against `tools/server.zig` | 18 scripts pass in full; the others ask for features that the README lists as missing or for other alerts | see `AUDIT.md` |
| Mutation tests | 126 written by hand, all caught; each of the 163 lines `if (…) return error.X;` switched off in turn, all caught | `MUTATIONS.md` |

Notes on those:

- As the client, the RFC's ClientHello and private key stand in for ours, since the RFC's client offers extensions this one has no use for.
- The RFC's server has an RSA key. The replay supplies the recorded CertificateVerify signature through `PrivateKey.external`, after checking that the right bytes were given to be signed, and passes through the two informational extensions the RFC's server adds to EncryptedExtensions. Section 4 itself (accepted 0-RTT) and section 6 (client certificates) are out of scope.
- BoGo's "unimplemented" tests are DTLS, older versions, resuming clients and features that the README lists as missing. The tests turned off, each with its reason, are in `tools/bogo_config.json`; most are extensions this server ignores, and a few are places where BoringSSL picks another alert.
- Zig 0.17.0's `std.crypto.tls.Client` cannot verify Ed25519 server signatures (it offers the scheme, then refuses it), so those clients need the P-256 certificate. The suite pins that behaviour; OpenSSL, Go and BoGo cover Ed25519.
- A client and a server on a simulated network that cuts, alters, drops and repeats bytes, with random calls on both sides (`zig build soak`, then `zig-tls-soak <seed> <seconds>`): 393,589 runs, no failure.
- Hostile input: 40,000 mutated ClientHellos, 20,000 random connections, 3,000 authenticated clients sending nonsense, and 20,000 mutated server flights (none of which completes) on every `zig build test`, with safety checks on. With coverage guidance (`zig build test --fuzz=100K`): 202,705 runs over the two fuzz targets (messages to the server, messages to the client), no failure, 2,214 of 15,130 coverage points.

`zig build test` builds the tests as ReleaseSafe; `-Dtest-optimize=debug` compiles sooner and does a twentieth of the fuzzing.
