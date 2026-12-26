# Audit of zig_passkey

26 Dec 2026, by an agent that did not write the code. Audited: commit ed7f6cc7. The mends are in
the commits before the one that adds this file; every result is for the code with them, unless it
says otherwise. Zig 0.17.0 with the forge's patches, x86_64 Linux.

**Verdict: sound.** No way was found to register or log in with a response that the specification
refuses. What was found are missing checks on what is stored, reported or waited for.

## Read

All of `src/` and `tools/`, against WebAuthn Level 3 sections 5.8, 6, 7.1, 7.2 and 8, CTAP 2.1
sections 6 and 11.2, RFC 8949, RFC 9052 and RFC 9053. README's first sentence agrees with the code.

## Run

| What | How | Result |
|---|---|---|
| go-webauthn v0.18.2, which the author had not used | a generator that signs its responses: 1,658,299 registrations and logins (none, packed with and without certificates, tpm, android-key, apple, fido-u2f; ES256, ES384, EdDSA, RSA), 507 kinds of damage, alone and together, made before signing | both accept 442,644, both refuse 1,004,082; the rest below. No crash, no leak |
| fxamacker/cbor v2 | 753 million items from a grammar, a quarter damaged | the same verdict on what is well-formed; below for what is valid |
| An authenticator that means harm | written for this: 19.9 million sessions of every request, answers from a grammar and from the recorded sessions, damaged, lost, late or for others | no crash; no request over 61 s of the client's clock with a limit of 60 s; none returned an assertion for another site, or without the user verified when that was asked for |
| py_webauthn 3.1.0 | `tools/compare_webauthn.py`, 200 rounds | the mended code gives the same verdict as the code before on every response, its own and damaged ones |
| Large input | sorted, reversed and shuffled maps, long and nested keys, depth, false lengths, up to 470 KB | at most 0.02 s for three parses |
| The library's own tests, fuzzer and mutations | | 33 of 33 tests; no failure in 10 minutes; 125 of 125 mutations caught |

Where the two differ from go-webauthn, on purpose or without harm: go-webauthn takes origins that
differ by a final slash or the default port, a backup state without eligibility, an AAGUID with bytes
after it, COSE keys with a wrong type or curve; it leaves the counter and the trust anchors to its
caller. It refuses a member of clientDataJSON whose name differs from `challenge` only by case, brings
its own roots for Apple and Android, and checks the dates of certificates that nobody trusts yet.
fxamacker/cbor checks the content of well-known tags (dates, big numbers), which are only marks here,
and takes two NaN keys for different ones.

## Mended

Shown by running it:

- Registration returned public keys "to be stored as they are" with any further parameters in them, in
  any encoding, up to the size of the response: an RSA key with the private `p`, for one. Now only the
  canonical form with the parameters of its type passes.
- With trust anchors, a public key was decoded for each anchor and certificate before their names were
  compared. A registration with 8 certificates against 300 unrelated anchors took 95 ms; now under 6 ms.
  There is no test for this, as only the time differs.

Read:

- With `accept_stale_counter`, a login put the lower counter into the record, so a cloned
  authenticator was reported once and then passed. The higher one stays.
- `makeCredential` and `getAssertion` checked that the user was verified only when a token was sent, not
  when the request itself asked for verification; `nextAssertion` did not check at all.

## Not looked at

- A physical authenticator, built-in verification of the user (`tokenFromUv`), a browser.
- ES256K, ML-DSA and the larger hashes of RSA with go-webauthn; the author's vectors from OpenSSL cover
  them.
- Constant time, and what the compiler leaves on the stack.
- `std.crypto` itself.
