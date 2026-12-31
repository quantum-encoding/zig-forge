# How zig_passkey is tested

| Against | What | How |
|---|---|---|
| RFC 8949 appendix A | 81 items: value, diagnostic notation, whether deterministic, written again | `zig build test` |
| RFC 8949 appendix F.1 | 94 items that are not well-formed, all refused | `zig build test` |
| WebAuthn Level 3 section 16 | 12 registrations with their logins, through every format in the README; ES512, Ed448 and a 4484-bit RSA key refused | `zig build test` |
| The same, changed and signed again with the keys the specification publishes | each requirement on certificates, TPM structures, Android's key description, Apple's nonce | `zig build test` |
| OpenSSL 4.1.1, through pyca/cryptography | 28 signatures, every algorithm and RSA size; 24 certificate chains with OpenSSL's verdict | `zig build test`, made by `tools/make_vectors.py` |
| py_webauthn 3.1.0 (`79ff4533`) | every response in its tests, many from real authenticators, and damaged copies | `tools/compare_webauthn.py` |
| CanoKey's software authenticator (`e8a919b3`, Apache-2.0), over /dev/uhid and /dev/hidraw | a session with each PIN protocol: PIN set, wrong, changed; credentials with and without PIN, ES256 and Ed25519; assertions with and without IDs; refusals | recorded by `src/record.zig`; `zig build test` replays it and compares every byte sent |
| The same, and py_webauthn | 6 credentials made and used through `zpasskey`; both verifiers agree on each | `tools/check_client.py` |
| python-fido2 2.3.0 | shared secrets, encryption and MACs of both PIN protocols, 8 cases | `zig build test`, made by `tools/make_pin_vectors.py` |
| Its own tests | 125 checks broken, one at a time | `tools/mutate.py`, [MUTATIONS.md](../MUTATIONS.md) |

On five chains the answer differs from OpenSSL's on purpose: accepted when a second anchor has the same name; refused for certificates out of order, 1024-bit RSA, P-521, and SHA-1.

No physical authenticator has been tried, and no built-in verification of the user (`tokenFromUv`): the software one has none.

The comparison with py_webauthn, 25 December 2026, gives both sides the same root certificates. Of the responses in its tests, both accept 36 and both refuse 34; 16 have challenges shorter than 16 bytes and one test patches py_webauthn, and these are left out. Two differ: an Android certificate with an ML-DSA key (refused here, as `std.crypto` does not read it) and an unknown `tokenBinding` status (ignored here, as Level 3 says). Of damaged copies, 4,500 logins are refused by both. Of 11,700 registrations 11,322 get the same answer, and the others fall into these groups:

- 315 are refused here only: a public key that is not on its curve or not a key, a credential ID other than `rawId`, damage to CBOR, base64 or a certificate that py_webauthn reads over.
- 63 are accepted here only. In those reported as `trusted` the damage is in the copy of the root at the end of `x5c`, which the path does not need: it ends at the caller's own copy. The others are reported as not trusted: without anchors nobody checks the signature on a certificate. Some of them name an AAGUID in fido-u2f, which should be zero there and is returned as sent.

`zig build fuzz` builds a fuzzer for every parser, run as `zig-out/bin/fuzz SECONDS SEED`: 1,550,200 damaged inputs, each through fifteen parsers, without a failure (ReleaseSafe, four seeds).

## Sources

| File | From | sha256 of the source |
|---|---|---|
| `rfc8949-appendix-a.txt`, `rfc8949-appendix-f.txt` | https://www.rfc-editor.org/rfc/rfc8949.txt | `f1164a5b31a39350ad46abe29b83575eb933ca6c45366989c118b6b1058a214a` |
| the column "deterministic" | https://raw.githubusercontent.com/cbor/test-vectors/master/appendix_a.json | `80e78dc2f53cfdc9836094791d09e84c6818edf380f7cdd4be26a5c2dc4e9f3a` |
| nothing; CTAP was written from | https://fidoalliance.org/specs/fido-v2.1-ps-20210615/fido-client-to-authenticator-protocol-v2.1-ps-20210615.html | `92c19d07994049169282693d626f5d2c4dd689a185efe9e1b4e47c9a03f1c751` |
| `canokey-session-1.txt`, `canokey-session-2.txt` | https://github.com/canokeys/canokey-core, `virt-card/fido-hid-over-udp.c`, run behind `tools/uhid_bridge.py` | commit `e8a919b3ccc92316ea5bff0e29797d8593e7e032` |
| `webauthn-level3-section-16.txt` | https://www.w3.org/TR/2026/REC-webauthn-3-20260825/ | `157030c980d44a3ce4b1ec5bcfaa16790c7dfefac20709af6ed2b11c7120970b` |

`tools/extract_vectors.py` writes the files from the RFC, the CBOR vectors and the WebAuthn specification; the sessions are recordings.

    zig build test            # Zig 0.17.0 with the forge's patches
    zig build freestanding

The tests were run on x86_64 Linux and on macOS 27 (arm64).
