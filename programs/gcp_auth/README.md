# gcp_auth

Pure-Zig Google Cloud OAuth2 authentication library: it acquires and refreshes the bearer token that every Google Cloud REST API expects in its `Authorization: Bearer <token>` header.

## What it does

`gcp_auth` obtains OAuth2 access tokens for GCP services through four strategies, exposed as the `TokenProvider` union and individual provider structs:

- **Service Account** (`ServiceAccountProvider`) — builds a signed JWT assertion (RS256, pure-Zig RSA-SHA256 via `std.crypto.ff`, zero libc) and exchanges it at Google's token endpoint.
- **Application Default Credentials** (`ADCProvider`) — exchanges a stored refresh token for an access token.
- **Metadata Server** (`MetadataProvider`) — reads the instance service-account token from the GCE/Cloud Run metadata server.
- **Static Token** (`StaticProvider`) — a caller-supplied token for testing or manual injection.

`autoDetect` picks a provider: the file that `GOOGLE_APPLICATION_CREDENTIALS` names (of a service account or a user; if it is missing or not usable that is an error, not a reason to look further), then the metadata server, then the Application Default Credentials. The helpers `apiGet` / `apiPost` / `apiPostStreaming` / `apiPut` / `apiPatch` / `apiDelete` attach the bearer header and issue the request. HTTP is performed through the in-tree `http_sentinel` client.

## Security notes

- The token endpoint host is validated against an exact-match allowlist (`oauth2.googleapis.com`, `accounts.google.com`) to prevent SSRF via an attacker-controlled `token_uri` in service-account JSON — see `isAllowedTokenUri`.
- The RSA private-key operation uses the constant-time (`cmov`) modular-exponentiation path; the source enforces at comptime that `std.options.side_channels_mitigations` is not `.none`.
- Every produced signature is self-verified (`sig^e mod n == EM`) before release — the Boneh–DeMillo–Lipton ("Bellcore") fault-attack countermeasure. A bit-flip during the private-key modexp becomes `error.SignatureVerificationFailed` instead of a key-leaking faulty signature; signing fails closed.
- JWT claims are emitted with `std.json.Stringify` (no hand-rolled escaper), so no claim value can break out of its JSON string.
- `sign()`'s correctness is anchored to an external OpenSSL-generated golden signature (`src/tests.zig`), not merely self-consistency roundtrips.
- Access tokens, the RSA key's DER, and the buffers in which credential files, assertions and token requests were, are zeroed before they are freed.
- Token and metadata requests follow no redirect, take at most 64 KiB, and end after 30 seconds (3 for the question whether there is a metadata server). An `Io` of a single thread has no deadlines, and with it they have none.
- An answer counts as the metadata server's only with `Metadata-Flavor: Google`. An access token has to be a string of visible ASCII characters and, if its type is given, a bearer token.
- A token is renewed a minute before its end. If that fails, the old one is given out until it ends.
- A provider is for one thread at a time: `getToken` frees the token that it replaces.

## Build

Zig 0.17.0 as `scripts/patch-zig-0.17.sh` installs it: `http_sentinel` needs its patches.

```sh
zig build        # build the `gcp-auth` module
zig build test   # run the test suite
```

The library is consumed as the `gcp-auth` module (`b.addModule` in `build.zig`) and depends on the in-tree `http_sentinel` module.
