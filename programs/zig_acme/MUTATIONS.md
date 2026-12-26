# Mutation tests

Each mutation breaks one rule in a private copy of the source and runs the suite there (zerve's
for a file of zerve's); the table says which tests turned red. A suite that hangs for four
minutes counts as red. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <new work dir> 7      # from programs/zig_acme
```

Recorded 25 Dec 2026 with the forge's patched Zig 0.17.0: 69 mutations, 69 red, over two runs.
The first, of all 69, caught 61. Five showed rules without a test: `rate-limit`,
`chain-only-certificates`, `chain-current`, `chain-bound` and `serial-bound`; each has one since.
Three did not compile and were written differently. The second run was of these eight. Between the
runs, besides tests, the code that writes certificate times, PEM and file names was changed so as
to have no unreachable error paths.

<<<<<<< origin/main
26 Dec 2026: all of them again, with the six that end the table: 75 mutations, 75 red. Two of the
six did not compile at first and were written differently.
=======
26 Dec 2026: all of them again, with the last seven of the table: 76 mutations, 76 red. Two of the
seven did not compile at first and were written differently; `directory-owner` ran by itself.
>>>>>>> 9684a672

`src/os/http.zig`, `src/os/manager.zig` and the programs have no mutations; `tools/pebble.py` is
what tests them.

| mutation | file | result | tests red |
|---|---|---|---|
| `url-scheme`: plain HTTP addresses are used | `zig_acme/src/client.zig` | red | client.test.addresses; client_test.test.answers a server must not give |
| `url-user`: an address may hold a user name | `zig_acme/src/client.zig` | red | client.test.addresses |
| `url-bytes`: an address may hold any byte | `zig_acme/src/client.zig` | red | client.test.addresses |
| `body-bound`: a response may be of any length | `zig_acme/src/client.zig` | red | client_test.test.answers a server must not give |
| `nonce-form`: any text is taken as a nonce | `zig_acme/src/client.zig` | red | client_test.test.answers a server must not give |
| `nonce-reuse`: a nonce is used twice | `zig_acme/src/client.zig` | red | client_test.test.a nonce refused, a connection lost |
| `nonce-retry`: a refused nonce ends it all | `zig_acme/src/client.zig` | red | client_test.test.a nonce refused, a connection lost |
| `resend-bound`: a request is sent again without end | `zig_acme/src/client.zig` | red | client_test.test.a nonce refused, a connection lost |
| `status`: an error status passes for success | `zig_acme/src/client.zig` | red | client_test.test.a nonce refused, a connection lost; client_test.test.a predecessor the server does not accept; client_test.test.an order from start to end; client_test.test.answers a server must not give; client_test.test.limits are not run into twice; client_test.test.refusals; client_test.test.waiting ends |
| `rate-limit`: rateLimited is an error like any other | `zig_acme/src/client.zig` | red | client_test.test.limits are not run into twice |
| `rate-limit-bare`: 429 and 503 without a problem document are not limits | `zig_acme/src/client.zig` | red | client_test.test.limits are not run into twice |
| `retry-after`: how long to stay away is forgotten | `zig_acme/src/client.zig` | red | client_test.test.limits are not run into twice |
| `terms`: terms are agreed to unasked | `zig_acme/src/client.zig` | red | client_test.test.refusals |
| `account-status`: a revoked account is used | `zig_acme/src/client.zig` | red | client_test.test.refusals |
| `names-checked`: names are not checked | `zig_acme/src/client.zig` | red | client_test.test.names are checked before anything is sent |
| `names-bound`: any number of names | `zig_acme/src/client.zig` | red | client_test.test.names are checked before anything is sent |
| `authorization-count`: more authorizations than names are worked on | `zig_acme/src/client.zig` | red | client_test.test.answers a server must not give |
| `foreign-name`: an authorization for another name is proved | `zig_acme/src/client.zig` | red | client_test.test.answers a server must not give |
| `token-alphabet`: a token may hold slashes and dots | `zig_acme/src/client.zig` | red | client_test.test.answers a server must not give |
| `token-bound`: a token may have any length | `zig_acme/src/client.zig` | red | client_test.test.answers a server must not give |
| `answer-stays`: the answer to a challenge is not taken away | `zig_acme/src/client.zig` | red | client_test.test.a nonce refused, a connection lost; client_test.test.an order from start to end; client_test.test.answers a server must not give; client_test.test.refusals |
| `challenge-verdict`: a failed challenge is not noticed | `zig_acme/src/client.zig` | red | client_test.test.refusals |
| `order-invalid`: an invalid order is not noticed | `zig_acme/src/client.zig` | red | client_test.test.refusals |
| `finalize-lost`: a finalize whose answer was lost fails the order | `zig_acme/src/client.zig` | red | client_test.test.a nonce refused, a connection lost |
| `replaces-refused`: a refused predecessor stops the renewal | `zig_acme/src/client.zig` | red | client_test.test.a predecessor the server does not accept |
| `wait-bound`: waiting never ends | `zig_acme/src/client.zig` | red | client_test.test.waiting ends |
| `wait-clamp`: Retry-After is followed whatever it says | `zig_acme/src/client.zig` | red | the suite hung |
| `certificate-type`: a certificate of any media type | `zig_acme/src/client.zig` | red | client_test.test.answers a server must not give |
| `printable`: control characters are printed | `zig_acme/src/client.zig` | red | client.decltest.printable |
| `thumbprint`: the thumbprint's members are in another order | `zig_acme/src/jws.zig` | red | anchor_test.test.thumbprint of RFC 9449's key |
| `jws-input`: the protected header is not signed | `zig_acme/src/jws.zig` | red | client_test.test.a nonce refused, a connection lost; client_test.test.a predecessor the server does not accept; client_test.test.an order from start to end; client_test.test.answers a server must not give; client_test.test.limits are not run into twice; client_test.test.refusals; client_test.test.waiting ends |
| `jws-url`: the address is left out of the header | `zig_acme/src/jws.zig` | red | client_test.test.a nonce refused, a connection lost; client_test.test.a predecessor the server does not accept; client_test.test.an order from start to end; client_test.test.answers a server must not give; client_test.test.limits are not run into twice; client_test.test.refusals; client_test.test.waiting ends |
| `key-file`: the key file lacks the public key's tag | `zig_acme/src/keys.zig` | red | anchor_test.test.private key file is OpenSSL's, byte for byte; solvers.test.Front: certificates, a challenge beside them, and a file that cannot be used; store.test.files, their modes and their replacement |
| `csr-version`: the request's version is 1 | `zig_acme/src/x509.zig` | red | anchor_test.test.certificate request is OpenSSL's |
| `csr-extension`: the names are in another attribute | `zig_acme/src/x509.zig` | red | anchor_test.test.certificate request is OpenSSL's |
| `alpn-critical`: the tls-alpn-01 extension is not critical | `zig_acme/src/x509.zig` | red | anchor_test.test.tls-alpn-01 certificate is OpenSSL's |
| `alpn-hash`: the hash is not of the key authorization | `zig_acme/src/x509.zig` | red | anchor_test.test.tls-alpn-01 certificate is OpenSSL's |
| `chain-key`: a certificate for another key is taken | `zig_acme/src/x509.zig` | red | anchor_test.test.issued chain; client_test.test.a nonce refused, a connection lost; client_test.test.a predecessor the server does not accept; client_test.test.an order from start to end |
| `chain-names`: a certificate without our names is taken | `zig_acme/src/x509.zig` | red | anchor_test.test.issued chain |
| `chain-links`: the chain's links are not checked | `zig_acme/src/x509.zig` | red | anchor_test.test.issued chain |
| `chain-only-certificates`: other PEM blocks are skipped | `zig_acme/src/x509.zig` | red | anchor_test.test.issued chain |
| `chain-bound`: a chain of any length | `zig_acme/src/x509.zig` | red | anchor_test.test.issued chain |
| `chain-current`: an expired certificate is taken | `zig_acme/src/x509.zig` | red | anchor_test.test.issued chain |
| `serial-zero`: the serial's leading zero is lost | `zig_acme/src/x509.zig` | red | anchor_test.test.renewal identifier of RFC 9773's example |
| `serial-bound`: a serial of any length | `zig_acme/src/x509.zig` | red | anchor_test.test.serial numbers: 20 octets and a zero, no more |
| `der-minimal`: lengths need not be minimal | `zig_acme/src/der.zig` | red | der.test.malformed elements |
| `der-bound`: an element may claim more than there is | `zig_acme/src/der.zig` | red | der.test.malformed elements |
| `name-case`: capitals are let through | `zig_acme/src/names.zig` | red | names.decltest.check |
| `name-address`: IPv4 addresses are let through | `zig_acme/src/names.zig` | red | names.decltest.check |
| `rfc3339-offset`: the offset has the wrong sign | `zig_acme/src/time.zig` | red | time.decltest.parseRfc3339 |
| `rfc3339-day`: every month has 31 days | `zig_acme/src/time.zig` | red | time.decltest.parseRfc3339 |
| `due`: renewal when a tenth is left | `zig_acme/src/renewal.zig` | red | renewal.decltest.decide |
| `last-tenth`: the server's window may end after the certificate | `zig_acme/src/renewal.zig` | red | renewal.decltest.decide |
| `next-look`: a window that closes before the next look is missed | `zig_acme/src/renewal.zig` | red | renewal.decltest.bySuggestion |
| `check-floor`: Retry-After may make the client ask all the time | `zig_acme/src/renewal.zig` | red | renewal.decltest.byAge |
| `backoff`: failures do not slow it down | `zig_acme/src/renewal.zig` | red | renewal.decltest.backoff |
| `file-mode`: keys are readable by all | `zig_acme/src/os/store.zig` | red | store.test.files, their modes and their replacement |
| `file-mode-kept`: a mode for all is kept | `zig_acme/src/os/store.zig` | red | store.test.files, their modes and their replacement |
| `file-in-place`: files are written in place | `zig_acme/src/os/store.zig` | red | store.test.files, their modes and their replacement |
| `file-leftover`: what a crash left stops everything | `zig_acme/src/os/store.zig` | red | store.test.files, their modes and their replacement |
| `directory-mode`: a directory others can write is used | `zig_acme/src/os/store.zig` | red | store.test.files, their modes and their replacement |
| `directory-lock`: two processes work in one directory | `zig_acme/src/os/store.zig` | red | store.test.files, their modes and their replacement |
| `token-prefix`: part of a token is enough | `zig_acme/src/os/solvers.zig` | red | solvers.decltest.Tokens |
| `front-keeps`: a file that cannot be used pushes out the good one | `zig_acme/src/os/solvers.zig` | red | solvers.test.Front: certificates, a challenge beside them, and a file that cannot be used |
| `front-reserved`: the challenge's certificate is shown to everybody | `zig_acme/src/os/solvers.zig` | red | solvers.test.Front: certificates, a challenge beside them, and a file that cannot be used |
| `set-early`: a set is freed while connections use it | `zerve/src/live_tls.zig` | red | live_tls.test.a set lives until its last connection closes; live_tls.test.taking and replacing sets from several threads; server.test.certificates are replaced under open connections |
| `set-leak`: old sets are never freed | `zerve/src/live_tls.zig` | red | live_tls.test.a set lives until its last connection closes; server.test.certificates are replaced under open connections |
| `set-stale`: connections keep getting the first set | `zerve/src/live_tls.zig` | red | live_tls.test.a set lives until its last connection closes; live_tls.test.taking and replacing sets from several threads; server.test.certificates are replaced under open connections |
| `challenge-requests`: requests are answered on a tls-alpn-01 check | `zerve/src/server.zig` | red | server.test.certificates are replaced under open connections |
| `total-time`: slow answers can take any time | `zig_acme/src/client.zig` | red | client_test.test.a slow server and one that says much |
| `total-bound`: the responses together may be of any length | `zig_acme/src/client.zig` | red | the suite hung |
| `suggested-again`: a server that always suggests renewal gets an order every minute | `zig_acme/src/renewal.zig` | red | renewal.decltest.decide |
| `webroot-leftover`: an answer left over from a crash stops every later attempt | `zig_acme/src/os/solvers.zig` | red | solvers.test.Webroot: an answer left over from a crash |
| `retry-life`: Retry-After may outlast the certificate | `zig_acme/src/renewal.zig` | red | renewal.decltest.backoff |
| `age`: a certificate's age is not known | `zig_acme/src/os/store.zig` | red | store.test.files, their modes and their replacement |
<<<<<<< origin/main
=======
| `directory-owner`: another user's directory is used | `zig_acme/src/os/store.zig` | red | store.test.files, their modes and their replacement |
>>>>>>> 9684a672
