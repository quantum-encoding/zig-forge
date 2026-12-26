# zig_passkey

Passkeys, from both ends: verifies WebAuthn Level 3 registrations and logins for a relying party, speaks CTAP 2.1 to authenticators over HID as a client does, and reads and writes the CBOR (RFC 8949) and COSE keys (RFC 9052, 9053) under them. Pure Zig, no C, no packages. The core does no I/O and has no clock and no source of randomness: the caller passes those in, so it also builds for freestanding targets.

`zpasskey` is a small command line tool around it.

## What the caller must do

The library checks one response against what it is told to expect. It keeps nothing. The caller

- makes a **challenge** of at least 16 random bytes for each ceremony, stores it with the user's session, passes the stored one in, and **deletes it after one use**, good or bad. The library compares the challenge in the response with the one passed in; it cannot know that it was used before, or how old it is;
- refuses a **credential ID that is already registered** (section 7.1 step 26);
- finds the account and its credential record for a login, and stores the updated record afterwards;
- chooses **trust anchors** if it cares which authenticators its users have, and checks **revocation** and the FIDO metadata for them.

```zig
const pk = @import("zig_passkey");

const r = try pk.registration.verify(gpa, try pk.json.parseRegistration(arena, body), .{
    .client = .{ .challenge = session.challenge, .origins = &.{"https://example.org"} },
    .rp_id = "example.org",
    .user_verification = true,
    .trust = .any, // or .{ .anchors = &.{ root_der, … } }
    .now = now,
});
try store(user, r.credential()); // the slices point into the response: copy them

const login = try pk.authentication.verify(gpa, try pk.json.parseAuthentication(arena, body), .{
    .client = .{ .challenge = session.challenge, .origins = &.{"https://example.org"} },
    .rp_id = "example.org",
    .user_verification = true,
    .user = .{ .discovered = account.handle },
    .credential = record,
});
try update(login.credential);
```

## Talking to an authenticator

`Authenticator` does whole requests over a `Transport` of the caller's: functions that write a report, read one within a time, tell the time and give random bytes.

```zig
var a: pk.Authenticator = undefined; // about 18 KB, and it must not move
try a.open(transport, .{ .progress = tellUserToTouchIt });
defer a.close();
var token = try a.tokenFromPin(pin, .{ .make_credential = true }, "example.org");
defer token.erase();
const created = try a.makeCredential(.{
    .client_data_hash = &hash,
    .rp_id = "example.org",
    .user = .{ .id = handle, .name = "ada" },
    .algorithms = &.{.es256},
    .resident_key = true,
}, &token);
const object = try created.attestationObject(&buffer); // for registration.verify
```

On `error.Status` the authenticator's reason is in `a.status`, on `error.Refused` the transport's in `a.refusal`.

It waits in `readReport`. A caller that must not block, such as a kernel with `zig_usb`, takes the parts: `ctaphid.Channel` turns messages into reports and reports into messages, `ctap` writes requests and reads responses, `pin` has the two PIN/UV protocols. None of them does I/O. `zig_usb` itself gives raw reports of HID devices to nobody yet, so nothing connects the two so far.

The client of an authenticator has duties, too:

- It decides which **RP ID** a site may use. The library takes any; a browser allows a site's own domain and its registrable parents.
- **PINs** come as UTF-8 in Normalization Form C, and the caller erases its copy. A wrong one costs one of few attempts: never repeat one unasked.
- The authenticator is not believed. Responses are bounded and must answer the request: RP ID, algorithm, credential, and verification of the user where it was asked for. Keepalives do not make the wait longer. Its copies of shared secrets, PIN hashes and tokens are erased after use; what `std.crypto` leaves on the stack is not.

## Scope

- **Registration** (section 7.1, steps 5 to 27) and **login** (section 7.2, steps 5 to 24): type, challenge, origin, crossOrigin and topOrigin, RP ID, user presence and verification, backup flags, algorithm, attestation, signature, signature counter. Origins are compared as whole strings.
- **Attestation formats:** none, packed (self and with certificates), tpm, android-key, apple, fido-u2f, each with the certificate requirements of section 8. The statement is always verified. Whether its certificates are believed depends on `trust`: with `.any` they are not looked at and `trusted` is false; with `.anchors` a path must lead to one of the caller's certificates.
- **Credential algorithms:** ES256, ES384, ES256K, EdDSA with Ed25519, RS256/384/512 and PS256/384/512 with 2048, 3072 or 4096 bits, ML-DSA-44/65/87, and the names ESP256, ESP384 and Ed25519 of RFC 9864. All arithmetic is `std.crypto`'s. Offered by default: ES256, EdDSA, RS256.
- **CBOR:** a checked view of an item without allocation, bounded in depth, with repeated keys refused however they are spelled; an encoder for the deterministic form; diagnostic notation. `Options.deterministic` accepts only section 4.2.1's form; `Options.ctap2` is CTAP2's canonical form.

### Choices a caller should know of

- **A counter that does not go up is an error** (`CounterNotIncreased`). The specification leaves it to the relying party; `accept_stale_counter` reports it instead, and the record keeps the higher count.
- **Android keys must be described by secure hardware**; `android_hardware_only = false` also takes software's word.
- **SHA-1 is refused** in TPM statements and certificate signatures. Older Windows machines attest with it: `sha1 = true`.
- **fido-u2f signs neither the AAGUID, nor the flags, nor the counter.** Do not take the model from them.
- **A credential's public key is stored as it came**, so registration takes only what section 6.5.1 allows: CTAP2's canonical form, with the parameters its type needs and no others.
- `crossOrigin` without a `topOrigin` is accepted when `cross_origin` is set, whatever `top_origins` holds: browsers of before Level 3 do not send the latter.
- Extension outputs are returned, not interpreted.

### Not supported

- ES512 (P-521) and Ed448, because `std.crypto` has neither, and RSA keys of other sizes. Attestation certificates with secp256k1, ML-DSA or RSA-PSS keys.
- The formats android-safetynet (deprecated) and compound.
- Revocation (CRL, OCSP), the FIDO Metadata Service, name constraints (a critical one is refused, one that is not critical is ignored), and certificates out of order in `x5c`.
- The `appid` extension, token binding (gone since Level 3), and making the options for `navigator.credentials`.
- `clientDataJSON` that is not valid UTF-8 or has a known member twice is refused, where a browser's parser would go on.
- Of CTAP: U2F-only authenticators, NFC and Bluetooth, credential management, fingerprint enrolment, large blobs, authenticatorConfig and enterprise attestation. Extension inputs are sent and outputs returned as CBOR; the encryption of `hmac-secret` is left to the caller, with `pin.Secret`.

`zig_tls` checks TLS servers and refuses certificates made for other purposes, as attestation certificates are, so the path check here is its own, on the same `std.crypto.Certificate`.

## Command line

    zpasskey cbor a2616101616202
    zpasskey register --challenge … --origin https://example.org --rp-id example.org --root ca.pem response.json
    zpasskey login --challenge … --origin https://example.org --rp-id example.org --key … --count 7 response.json

On Linux, `zpasskey` also talks to an authenticator, and prints what `register` and `login` read. PINs come from standard input:

    zpasskey info /dev/hidraw0
    zpasskey create --challenge … --origin https://example.org --rp-id example.org --user … --pin /dev/hidraw0
    zpasskey get --challenge … --origin https://example.org --rp-id example.org --id … /dev/hidraw0

`zpasskey --help` lists the options. It reads what `PublicKeyCredential.toJSON()` gives in a browser.

## Evidence

| Against | What | How |
|---|---|---|
| RFC 8949 appendix A | 81 items: value, diagnostic notation, whether deterministic, written again | `zig build test` |
| RFC 8949 appendix F.1 | 94 items that are not well-formed, all refused | `zig build test` |
| WebAuthn Level 3 section 16 | 12 registrations with their logins, through every format above; ES512, Ed448 and a 4484-bit RSA key refused | `zig build test` |
| The same, changed and signed again with the keys the specification publishes | each requirement on certificates, TPM structures, Android's key description, Apple's nonce | `zig build test` |
| OpenSSL 4.1.1, through pyca/cryptography | 28 signatures, every algorithm and RSA size; 24 certificate chains with OpenSSL's verdict | `zig build test`, made by `tools/make_vectors.py` |
| py_webauthn 3.1.0 (`79ff4533`) | every response in its tests, many from real authenticators, and damaged copies | `tools/compare_webauthn.py` |
| CanoKey's software authenticator (`e8a919b3`, Apache-2.0), over /dev/uhid and /dev/hidraw | a session with each PIN protocol: PIN set, wrong, changed; credentials with and without PIN, ES256 and Ed25519; assertions with and without IDs; refusals | recorded by `src/record.zig`; `zig build test` replays it and compares every byte sent |
| The same, and py_webauthn | 6 credentials made and used through `zpasskey`; both verifiers agree on each | `tools/check_client.py` |
| python-fido2 2.3.0 | shared secrets, encryption and MACs of both PIN protocols, 8 cases | `zig build test`, made by `tools/make_pin_vectors.py` |
| Its own tests | 125 checks broken, one at a time | `tools/mutate.py`, [MUTATIONS.md](MUTATIONS.md) |

On five chains the answer differs from OpenSSL's on purpose: accepted when a second anchor has the same name; refused for certificates out of order, 1024-bit RSA, P-521, and SHA-1.

No physical authenticator has been tried, and no built-in verification of the user (`tokenFromUv`): the software one has none.

The comparison with py_webauthn, 25 December 2026, gives both sides the same root certificates. Of the responses in its tests, both accept 36 and both refuse 34; 16 have challenges shorter than 16 bytes and one test patches py_webauthn, and these are left out. Two differ: an Android certificate with an ML-DSA key (refused here, as `std.crypto` does not read it) and an unknown `tokenBinding` status (ignored here, as Level 3 says). Of damaged copies, 4,500 logins are refused by both. Of 11,700 registrations 11,322 get the same answer, and the others fall into these groups:

- 315 are refused here only: a public key that is not on its curve or not a key, a credential ID other than `rawId`, damage to CBOR, base64 or a certificate that py_webauthn reads over.
- 63 are accepted here only. In those reported as `trusted` the damage is in the copy of the root at the end of `x5c`, which the path does not need: it ends at the caller's own copy. The others are reported as not trusted: without anchors nobody checks the signature on a certificate. Some of them name an AAGUID in fido-u2f, which should be zero there and is returned as sent.

`zig build fuzz` builds a fuzzer for every parser, run as `zig-out/bin/fuzz SECONDS SEED`: 1,550,200 damaged inputs, each through fifteen parsers, without a failure (ReleaseSafe, four seeds).

### Sources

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
