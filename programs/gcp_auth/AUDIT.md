# Audit of gcp_auth

26 December 2026, by a session that did not write the code, from commit `49ec5694`. Zig 0.17.0 with the
forge's patches, x86_64 Linux.

## Read

All of `src/`, asking what a token endpoint or a metadata server can do that is broken or not the real one, what
can be in a credentials file, and what is left in memory.

## Found and mended

- **Redirects.** A 307 from the token endpoint took the signed assertion, or the refresh token, to where it pointed.
- **No limit of time or size.** A server that did not answer held `getToken` and `autoDetect` for good. Now 30
  seconds (3 to detect the metadata server) and 64 KiB.
- **The form of a refresh** was not URL-encoded: `+`, `&` and `%` in a secret or token changed it.
- **`GOOGLE_APPLICATION_CREDENTIALS`** naming a file that was missing, broken or a user's: the next source was
  taken without a word, and so perhaps another identity. A user's file works, the others are errors.
- **Any 200 was a metadata server.** It has to say `Metadata-Flavor: Google`.
- **Tokens** could be empty, have line ends in them, be an array of numbers, or not be bearer tokens.
- A renewal that failed threw away a token that was still good.
- Credential files, private keys, assertions and request bodies were freed without being zeroed, and
  allocations that failed leaked.
- Exponents longer than the modulus made an RSA signature slower without a limit.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache | 60 of 60. Not with Zig 0.16.0, which `http_sentinel` refuses |
| A server that plays Google's, with its own certificate authority: 17 kinds of answers | as above, before and after |
| RSA keys of 2048, 2056, 3072 and 4096 bits, e = 3 and 65537, against `cryptography` | the same signatures; 1024 and 4104 bits refused |
| Damaged PKCS#8, ReleaseSafe | before: 44,519 keys. After: 2,742,037. No crash, no leak |
| 24 changes to the code, one at a time | a test fails for each |
| `zig-lens --strict` | clean |
| `quantum_curl`, `zig_ai_server` | the same 18 and 244 tests pass before and after |

## Not looked at

Google's own servers: no real account was used. Whether the wiping is complete: `http_sentinel`'s buffers and the
JSON parser's are not wiped. Timing of the RSA operation was read, not measured. A provider is still not
safe to share between threads.
