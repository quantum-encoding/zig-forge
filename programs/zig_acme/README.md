# zig_acme

`zig_acme` is an ACME client (RFC 8555) for Zig: it gets TLS certificates from a certificate
authority, renews them in time, and puts them in place in files or in a running zerve server.
It is a library in two modules and a program, `zacme`. It is not an ACME server.

Pure Zig: no C, no package dependencies. Cryptography is `std.crypto`'s and `../zig_tls`'s.

It has been tested on Linux against Pebble, Let's Encrypt's test server, and once from macOS
against Let's Encrypt itself, staging and production (see Evidence).

## zacme

```sh
zig build -Doptimize=ReleaseSafe     # zig-out/bin/zacme, zig-out/bin/zacme-serve
zacme run --server URL --dir /var/lib/zacme --agree-terms --http 80 example.com,www.example.com
```

Every argument is one certificate, its names separated by commas, written to
`DIR/<first name>.pem`. `once` does what is due and exits, for a timer; `run` stays; `force` renews
now. Exactly one way to prove control of the names:

| Option | Challenge | Needs |
|---|---|---|
| `--http PORT` | http-01 | port 80 of every name to reach this port |
| `--webroot DIR` | http-01 | a web server that serves `DIR` on port 80 |
| `--tls PORT` | tls-alpn-01 | port 443 of every name to reach this port |

`--server` has no default: which authority to use, and agreeing to its terms with
`--agree-terms`, is the operator's decision. `zacme help` has the other options.

### Files

`DIR` is made with mode 0700. It is refused if it does not belong to the user zacme runs as, or if
its group or others can write to it. One process works on it at a time.

- `<name>.pem`: private key, certificate and issuers in one file, so that key and certificate
  change together. Mode 0600; if the operator lets the group read it (0640), renewal keeps that.
- `account.key`: the account's private key, 0600.
- `.<name>.retry`: when an attempt that failed may be repeated.

A file is written beside its place, synced, and renamed over it: a reader sees the old one or
the new one, whole. Every certificate gets a new private key.

### When it renews

At the moment the server suggests (RFC 9773), picked at random in its window; without a
suggestion, when a third of the lifetime is left; and always once the last tenth begins. After a
failure it waits an hour, then longer each time, or as long as the server's `Retry-After` says, but
never longer than half of what is left of the certificate's life, and a day without a certificate.
A suggestion is not followed for a certificate less than an hour old.
The time is kept in the store, so restarts do not get around it.

## With zerve

In the same process: `os.Manager` renews, `os.Front` gives the certificates to a
`zerve.LiveTls` and answers tls-alpn-01 on the HTTPS port itself. `tools/zacme-serve.zig` is a
complete server of this kind. In another process: zerve's `TlsFiles` notices the new file. In
both cases open connections go on with the certificate they began with.

## The library

- `zig_acme`: `Client` does account, order, challenges, request and certificate. It has no I/O of
  its own: `Env` gives it a function that sends a request, a clock, a pause and randomness, and
  `Solver` puts the answers to challenges in place. Compiled for freestanding x86_64 and
  aarch64 by `zig build test`; it has not been run there.
- `zig_acme_os`: `Store`, `Transport` (HTTPS by `../http_sentinel`), `Tokens`, `Webroot`, `Front`,
  `Manager`. Needs libc.

Give `Client` an arena: it frees nothing.

What a server sends is bounded, each response and all of them together (`src/limits.zig`), and so is
the time an order may take (`Options.max_total_s`, half an hour). Addresses must be `https`, tokens base64url,
authorizations for names that were asked for, and the certificate must fit the key, the names
and the time and be signed by the next one in the chain. Text from the server is stripped of
control characters before it is logged. That the chain ends at a root a browser trusts is not
checked.

## Not supported

- dns-01, and so wildcard names; IP addresses as identifiers (RFC 8738).
- Revoking a certificate, deactivating an account or an authorization, changing the account's key.
- Choosing among alternate chains or certificate profiles.
- Account and certificate keys other than ECDSA P-256.
- Names in Unicode: write them as `xn--` labels.
- Running a command after a renewal.
- Windows.

## Evidence

`zig build test` runs the unit tests, the client against a scripted server, and the anchors, whose
answers come from outside:

| What | Judge | Source, SHA-256 |
|---|---|---|
| Key thumbprint (RFC 7638) | RFC 9449 sections 4.1 and 6.1 | `rfc9449.txt` 3842c58e1f6043389416023b9bb8d765048266024982fbbd90640e05943f4e13 |
| Key file, certificate request, tls-alpn-01 certificate, chain | OpenSSL 4.1.1, byte for byte up to the random signature | key of RFC 9500, `rfc9500.txt` 838d15624be54dc05b5b803d1b7e117f3e15ad34337e83c1b24e9ce7bf0f2a1a |
| Certificate identifier for renewal | RFC 9773's example | `rfc9773.txt` 3d6ef345fe6b026b6bf0656f3d510a99d74a763e3ad498d6d82456f770373af9 |

The RFCs are from `https://www.rfc-editor.org/rfc/`; `tools/make_anchors.sh` makes `testdata/`.

`tools/pebble.py` runs the programs against Pebble v2.9.0
(github.com/letsencrypt/pebble, commit 39065bb084771bb1c31046e0fd0c3c200a9e8b45), which refuses one good nonce in ten except under load;
OpenSSL and Python's `ssl` judge the results. 26 Dec 2026, on Linux x86_64: 60 checks, none
failed. Among them: all three ways to answer, external account binding, renewal at the server's
suggestion and by age (a certificate that lives 62 seconds), refused names and failed
challenges; and zerve renewing its own certificate about every three seconds for 25 seconds,
while 86,353 requests on 8 lasting connections and 40,588 new connections all succeeded.

On 25 Dec 2026 `zacme once --http`, on macOS arm64 behind a Cloudflare Tunnel, got one certificate
for one name from Let's Encrypt's staging server and then one from its production server, each at the
first attempt. OpenSSL 4.1.1 verified the production one against the roots of macOS,
`security verify-cert` did so too, and a second run asked for nothing. Renewal, `--tls` and `--webroot` have not been
tried against a real authority.

`tools/mutate.py` breaks one rule at a time: [MUTATIONS.md](MUTATIONS.md).
