# Mutation tests

Each mutation breaks one rule in a private copy of the source and runs the whole suite there;
the table says which tests turned red. Only a named failing test counts as caught; a mutation
that does not compile, or a run that dies some other way, is a failure of the tool. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <work-dir>      # from programs/zig_tls
```

Recorded 25 Dec 2026 with the forge's patched Zig 0.17.0: 61 mutations, 61 red, in one run.

The first complete run found gaps, since closed:

- Five rules had no test: answering with an extension the client did not offer, dropping queued
  events after a failure, wiping secrets after a failure, bytes after the supported_versions
  list, and an X25519 share one byte too long. Each now has a case.
- `early-data-grace` was an equivalent mutant, because two conditions ended the tolerance for
  early data. One was removed and the other is tested.
- Three snippets left a parameter unused and did not compile; they now keep it alive.

| mutation | file | result | tests red |
|---|---|---|---|
| `finished-unchecked`: any client Finished is accepted | `src/handshake.zig` | red | 1: message order, sizes and key changes at the core |
| `finished-length`: the Finished length is not checked | `src/handshake.zig` | red | 1: message order, sizes and key changes at the core |
| `binder-unchecked`: a wrong PSK binder is accepted | `src/handshake.zig` | red | 1: tickets resume; expired, foreign, renamed and altered ones do not |
| `binder-label`: the binder key uses the external-PSK label | `src/handshake.zig` | red | 3: a retry, then resumption with the binder over the retried transcript; every allocation failure is an error, not a leak or a crash; tickets resume; expired, foreign, renamed and altered ones do not |
| `psk-hash`: a PSK is used with a suite of another hash | `src/handshake.zig` | red | 1: tickets resume; expired, foreign, renamed and altered ones do not |
| `psk-name`: a session resumes under another server name | `src/handshake.zig` | red | 1: tickets resume; expired, foreign, renamed and altered ones do not |
| `psk-mode`: a PSK is accepted without psk_dhe_ke | `src/handshake.zig` | red | 1: tickets resume; expired, foreign, renamed and altered ones do not |
| `version`: TLS 1.3 need not be offered | `src/handshake.zig` | red | 1: ClientHello: what is refused, and how |
| `compression`: other compression methods are let through | `src/handshake.zig` | red | 1: ClientHello: what is refused, and how |
| `quic-session-id`: QUIC accepts a legacy session id | `src/handshake.zig` | red | 1: QUIC mode follows RFC 9001 section 8 |
| `quic-params-over-tls`: QUIC parameters are ignored over TLS | `src/handshake.zig` | red | 1: ClientHello: what is refused, and how |
| `quic-params-missing`: QUIC works without transport parameters | `src/handshake.zig` | red | 1: QUIC mode follows RFC 9001 section 8 |
| `quic-alpn`: QUIC works without ALPN | `src/handshake.zig` | red | 1: QUIC mode follows RFC 9001 section 8 |
| `alpn-mismatch`: no common protocol is not an error | `src/handshake.zig` | red | 1: ALPN and SNI policy |
| `retry-identity`: the second ClientHello may differ | `src/handshake.zig` | red | 1: the second ClientHello may only change what the retry asked for |
| `retry-shares`: extra shares after a retry are let through | `src/handshake.zig` | red | 1: the second ClientHello may only change what the retry asked for |
| `retry-early-data`: early data may be offered after a retry | `src/handshake.zig` | red | 1: the second ClientHello may only change what the retry asked for |
| `retry-cookie`: the retry cookie is not compared | `src/handshake.zig` | red | 1: the second ClientHello may only change what the retry asked for |
| `retry-loop`: a second retry is sent instead of failing | `src/handshake.zig` | red | 1: the second ClientHello may only change what the retry asked for |
| `share-unoffered`: a share for a group not offered is used | `src/handshake.zig` | red | 1: ClientHello: what is refused, and how |
| `key-boundary`: bytes may follow a key change in one record | `src/handshake.zig` | red | 1: post-handshake messages a client may not send |
| `level`: handshake bytes are taken at any level | `src/handshake.zig` | red | 1: message order, sizes and key changes at the core |
| `message-bound`: no bound on a handshake message | `src/handshake.zig` | red | 1: message order, sizes and key changes at the core |
| `key-update-quic`: QUIC mode takes a TLS KeyUpdate | `src/handshake.zig` | red | 1: QUIC mode: pause for transport parameters, events in order, no KeyUpdate |
| `key-update-value`: an undefined KeyUpdate value is accepted | `src/handshake.zig` | red | 1: post-handshake messages a client may not send |
| `key-update-coalesce`: every KeyUpdate request queues an answer | `src/handshake.zig` | red | 2: floods of records that carry nothing are cut off; key updates in both directions |
| `unoffered-extension`: EncryptedExtensions answers what was not offered | `src/handshake.zig` | red | 1: EncryptedExtensions holds nothing the client did not offer |
| `no-wipe`: secrets stay in memory after a failure | `src/handshake.zig` | red | 1: message order, sizes and key changes at the core |
| `events-after-failure`: events of a failed call are still delivered | `src/handshake.zig` | red | 1: QUIC mode follows RFC 9001 section 8 |
| `cv-context`: CertificateVerify signs the client's context string | `src/handshake.zig` | red | 5: RFC 8448 section 3: 1-RTT handshake, data both ways, close; RFC 8448 section 5: HelloRetryRequest with a cookie, P-256; RFC 8448 section 7: middlebox compatibility mode; RFC 8448: the secrets, through the bare handshake core; std.crypto.tls.Client: every suite and group with a P-256 certificate |
| `ticket-expiry`: tickets never expire | `src/tickets.zig` | red | 1: tickets resume; expired, foreign, renamed and altered ones do not |
| `ticket-future`: a ticket from the future is accepted | `src/tickets.zig` | red | 1: tickets resume; expired, foreign, renamed and altered ones do not |
| `ticket-previous`: the previous ticket key is forgotten at once | `src/tickets.zig` | red | 1: tickets resume; expired, foreign, renamed and altered ones do not |
| `duplicate-extension`: an extension may appear twice | `src/messages.zig` | red | 1: ClientHello: what is refused, and how |
| `psk-last`: pre_shared_key need not be last | `src/messages.zig` | red | 1: ClientHello: what is refused, and how |
| `psk-count`: binders and identities may differ in number | `src/messages.zig` | red | 1: ClientHello: what is refused, and how |
| `duplicate-share`: two shares for one group are let through | `src/messages.zig` | red | 1: ClientHello: what is refused, and how |
| `sni-bytes`: a server name may hold any byte | `src/messages.zig` | red | 1: ClientHello: what is refused, and how |
| `sni-length`: no bound on the server name | `src/messages.zig` | red | 1: ClientHello: what is refused, and how |
| `trailing-extension-bytes`: bytes after a list are ignored | `src/messages.zig` | red | 1: ClientHello: what is refused, and how |
| `share-off-curve`: a P-256 share of the wrong form is used | `src/key_exchange.zig` | red | 1: ClientHello: what is refused, and how |
| `hkdf-label`: the HKDF label prefix is wrong | `src/key_schedule.zig` | red | 6: RFC 8448 section 3: 1-RTT handshake, data both ways, close; RFC 8448 section 5: HelloRetryRequest with a cookie, P-256; RFC 8448 section 7: middlebox compatibility mode; RFC 8448 sections 3 and 4: resumption PSK and PSK binder; RFC 8448: the secrets, through the bare handshake core; std.crypto.tls.Client: every suite and group with a P-256 certificate |
| `retry-transcript`: the first hello is not replaced by its hash | `src/key_schedule.zig` | red | 3: RFC 8448 section 5: HelloRetryRequest with a cookie, P-256; a retry, then resumption with the binder over the retried transcript; early data is stepped over, within a bound, and never delivered |
| `nonce-sequence`: the record number is left out of the nonce | `src/record.zig` | red | 3: RFC 8448 section 3: 1-RTT handshake, data both ways, close; records that cannot be right; std.crypto.tls.Client: every suite and group with a P-256 certificate |
| `inner-type`: an all-zero record is taken as data | `src/record.zig` | red | 1: records that cannot be right |
| `record-bound`: no bound on the record length | `src/connection.zig` | red | 1: records that cannot be right |
| `plaintext-after-keys`: plaintext records are taken once keys exist | `src/connection.zig` | red | 1: records that cannot be right |
| `ccs-any-time`: ChangeCipherSpec is dropped at any time | `src/connection.zig` | red | 2: ChangeCipherSpec: only between ClientHello and Finished, only the byte 1; records that cannot be right |
| `interleave`: data may split a handshake message | `src/connection.zig` | red | 1: nothing may interrupt a handshake message |
| `idle-flood`: no bound on records that carry nothing | `src/connection.zig` | red | 1: floods of records that carry nothing are cut off |
| `early-data-bound`: early data is skipped without a bound | `src/connection.zig` | red | 1: early data is stepped over, within a bound, and never delivered |
| `early-data-grace`: undecryptable records are skipped after the first good one | `src/connection.zig` | red | 1: early data is stepped over, within a bound, and never delivered |
| `early-data-uninvited`: undecryptable records are skipped without early_data | `src/connection.zig` | red | 1: early data is stepped over, within a bound, and never delivered |
| `rekey`: the sending key is never replaced | `src/connection.zig` | red | 1: the sending key is replaced after the record limit |
| `output-bound`: write takes any amount | `src/connection.zig` | red | 1: output is bounded and input waits for the reader |
| `truncation`: end of stream without close_notify is fine | `src/connection.zig` | red | 1: closing: close_notify, truncation, half-close, fatal alerts |
| `alert-answered`: a fatal alert is ignored | `src/connection.zig` | red | 1: closing: close_notify, truncation, half-close, fatal alerts |
| `key-mismatch`: a key that does not fit the certificate loads | `src/credentials.zig` | red | 1: chain and key must belong together |
| `sni-strict`: strict SNI serves the first certificate anyway | `src/credentials.zig` | red | 1: ALPN and SNI policy |
| `sni-wrong-cert`: a known name falls back to another host's certificate | `src/credentials.zig` | red | 1: ALPN and SNI policy |
| `scheme-ignored`: a certificate the client cannot verify is served | `src/credentials.zig` | red | 1: ClientHello: what is refused, and how |
