# Mutation tests

Each mutation breaks one rule in a private copy of the source and runs the whole suite there;
the table says which tests turned red. Only a named failing test counts as caught; a mutation
that does not compile, or a run that dies some other way, is a failure of the tool. The tool
first runs the suite unchanged and stops if that is not green. Reproduce with:

```sh
JOBS=8 python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <work-dir>          # from programs/zig_tls
JOBS=8 python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <work-dir> guards
```

Recorded 25 Dec 2026 on Linux x86_64 with the forge's patched Zig 0.17.0, in the audit
(`AUDIT.md`): 126 mutations written by hand, all red (the table below), and `guards`, which
switches off each `if (...) return error.X;` in turn:

| file | checks | caught at first |
|---|---|---|
| `src/handshake.zig` | 25 | 24 |
| `src/connection.zig` | 14 | 14 |
| `src/messages.zig` | 21 | 21 |
| `src/record.zig` | 3 | 3 |
| `src/key_schedule.zig` | 1 | 1 |
| `src/credentials.zig` | 24 | 24 |
| `src/key_exchange.zig` | 2 | 1 |
| `src/client.zig` | 38 | 25 |
| `src/trust.zig` | 36 | 24 |
| together | 164 | 137 |

Of the 27 that were not, one check was redundant and is gone (`std.crypto` refuses the same
key shares, and a test holds it to that). The other 26 had no test of their own; each has one
now and was run again: red. The rest were not run again after those tests were added.

Earlier runs found more of the same: rules without a test, one equivalent mutation, and snippets
that did not compile. All are repaired.

| mutation | file | result | tests red |
|---|---|---|---|
| `finished-unchecked`: any client Finished is accepted | `src/handshake.zig` | red | 1: message order, sizes and key changes at the core |
| `finished-length`: the Finished length is not checked | `src/handshake.zig` | red | 1: message order, sizes and key changes at the core |
| `binder-unchecked`: a wrong PSK binder is accepted | `src/handshake.zig` | red | 1: tickets resume; expired, foreign, renamed and altered ones do not |
| `binder-label`: the binder key uses the external-PSK label | `src/handshake.zig` | red | 4: a reserved credential is shown even to a client with a session; a retry, then resumption with the binder over the retried transcript; every allocation failure is an error, not a leak or a crash; tickets resume; expired, foreign, renamed and altered ones do not |
| `psk-hash`: a PSK is used with a suite of another hash | `src/handshake.zig` | red | 1: tickets resume; expired, foreign, renamed and altered ones do not |
| `psk-name`: a session resumes under another server name | `src/handshake.zig` | red | 1: tickets resume; expired, foreign, renamed and altered ones do not |
| `psk-mode`: a PSK is accepted without psk_dhe_ke | `src/handshake.zig` | red | 1: tickets resume; expired, foreign, renamed and altered ones do not |
| `version`: TLS 1.3 need not be offered | `src/handshake.zig` | red | 1: ClientHello: what is refused, and how |
| `compression`: other compression methods are let through | `src/handshake.zig` | red | 1: ClientHello: what is refused, and how |
| `quic-session-id`: QUIC accepts a legacy session id | `src/handshake.zig` | red | 1: QUIC mode follows RFC 9001 section 8 |
| `quic-params-over-tls`: QUIC parameters are ignored over TLS | `src/handshake.zig` | red | 1: ClientHello: what is refused, and how |
| `quic-params-missing`: QUIC works without transport parameters | `src/handshake.zig` | red | 1: QUIC mode follows RFC 9001 section 8 |
| `quic-alpn`: QUIC works without ALPN | `src/handshake.zig` | red | 1: QUIC mode follows RFC 9001 section 8 |
| `alpn-mismatch`: no common protocol is not an error | `src/handshake.zig` | red | 2: ALPN and SNI policy; a reserved credential is out of reach for everyone else |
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
| `cv-context`: CertificateVerify signs the client's context string | `src/handshake.zig` | red | 17: ALPN is offered, and an answer is required; QUIC mode as the client; RFC 8448 section 3: 1-RTT handshake, data both ways, close; RFC 8448 section 5: HelloRetryRequest with a cookie, P-256; RFC 8448 section 7: middlebox compatibility mode; RFC 8448: the secrets, through the bare handshake core; a certificate without its key is worth nothing; a name with the root's dot is sent and matched without it; close_notify is the last thing sent, and a steady writer still answers key updates; every allocation failure in a client is an error, not a leak or a crash; every suite and group, with and without a retry; exporters and data agree; fuzz: server messages to the client; good chains with every kind of key; mutated server messages: 20000 to the client, and none completes; std.crypto.tls.Client: every suite and group with a P-256 certificate; the encrypted flight: order, extensions, and every altered byte; tickets are read past, malformed ones refused, and other messages too |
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
| `hkdf-label`: the HKDF label prefix is wrong | `src/key_schedule.zig` | red | 9: RFC 8448 section 3 as the client: 1-RTT handshake, ticket, data both ways, close; RFC 8448 section 3: 1-RTT handshake, data both ways, close; RFC 8448 section 5 as the client: HelloRetryRequest with a cookie, P-256; RFC 8448 section 5: HelloRetryRequest with a cookie, P-256; RFC 8448 section 7 as the client: middlebox compatibility mode; RFC 8448 section 7: middlebox compatibility mode; RFC 8448 sections 3 and 4: resumption PSK and PSK binder; RFC 8448: the secrets, through the bare handshake core; std.crypto.tls.Client: every suite and group with a P-256 certificate |
| `retry-transcript`: the first hello is not replaced by its hash | `src/key_schedule.zig` | red | 5: RFC 8448 section 5 as the client: HelloRetryRequest with a cookie, P-256; RFC 8448 section 5: HelloRetryRequest with a cookie, P-256; a retry does not change the choice of a reserved credential; a retry, then resumption with the binder over the retried transcript; early data is stepped over, within a bound, and never delivered |
| `nonce-sequence`: the record number is left out of the nonce | `src/record.zig` | red | 4: RFC 8448 section 3 as the client: 1-RTT handshake, ticket, data both ways, close; RFC 8448 section 3: 1-RTT handshake, data both ways, close; records that cannot be right; std.crypto.tls.Client: every suite and group with a P-256 certificate |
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
| `close-early`: close_notify may end a handshake quietly | `src/connection.zig` | red | 1: closing: close_notify, truncation, half-close, fatal alerts |
| `key-mismatch`: a key that does not fit the certificate loads | `src/credentials.zig` | red | 1: chain and key must belong together |
| `sni-strict`: strict SNI serves the first certificate anyway | `src/credentials.zig` | red | 2: ALPN and SNI policy; a reserved credential is out of reach for everyone else |
| `sni-wrong-cert`: a known name falls back to another host's certificate | `src/credentials.zig` | red | 1: ALPN and SNI policy |
| `scheme-ignored`: a certificate the client cannot verify is served | `src/credentials.zig` | red | 2: ClientHello: what is refused, and how; a reserved credential is out of reach for everyone else |
| `reserved-select-name`: a reserved credential answers for its name to anyone | `src/credentials.zig` | red | 1: a reserved credential is out of reach for everyone else |
| `reserved-select-fallback`: a reserved credential is a fallback | `src/credentials.zig` | red | 1: a reserved credential is out of reach for everyone else |
| `reserved-host`: a reserved credential serves any name | `src/credentials.zig` | red | 1: a reserved credential is out of reach for everyone else |
| `reserved-protocol`: a reserved credential serves any protocol | `src/credentials.zig` | red | 1: a reserved credential is out of reach for everyone else |
| `reserved-alone`: the protocol need not be offered alone | `src/messages.zig` | red | 2: a reserved credential is out of reach for everyone else; a retry does not change the choice of a reserved credential |
| `reserved-quic`: QUIC uses a reserved credential | `src/handshake.zig` | red | 1: QUIC does not use a reserved credential |
| `reserved-session`: a session stands in for a reserved credential | `src/handshake.zig` | red | 1: a reserved credential is shown even to a client with a session |
| `reserved-ticket`: tickets are issued under a reserved credential | `src/handshake.zig` | red | 2: a credential reserved for a protocol; a reserved credential is shown even to a client with a session |
| `reserved-scheme`: a reserved credential is used whatever the client can check | `src/handshake.zig` | red | 1: a reserved credential is out of reach for everyone else |
| `record-bound-padding`: padding may take a record past the limit | `src/record.zig` | red | 1: records that cannot be right |
| `c-finished`: any server Finished is accepted | `src/client.zig` | red | 2: mutated server messages: 20000 to the client, and none completes; the encrypted flight: order, extensions, and every altered byte |
| `c-signature`: CertificateVerify is not checked | `src/client.zig` | red | 1: a certificate without its key is worth nothing |
| `c-signature-context`: a signature made for the other role is accepted | `src/client.zig` | red | 16: ALPN is offered, and an answer is required; QUIC mode as the client; RFC 8448 section 3 as the client: 1-RTT handshake, ticket, data both ways, close; RFC 8448 section 5 as the client: HelloRetryRequest with a cookie, P-256; RFC 8448 section 7 as the client: middlebox compatibility mode; a certificate without its key is worth nothing; a client certificate request is answered with an empty one; a name with the root's dot is sent and matched without it; close_notify is the last thing sent, and a steady writer still answers key updates; every allocation failure in a client is an error, not a leak or a crash; every suite and group, with and without a retry; exporters and data agree; fuzz: server messages to the client; good chains with every kind of key; mutated server messages: 20000 to the client, and none completes; the encrypted flight: order, extensions, and every altered byte; tickets are read past, malformed ones refused, and other messages too |
| `c-trust`: no chain is checked | `src/client.zig` | red | 2: a certificate without its key is worth nothing; bad chains, in the manner of badssl.com |
| `c-order`: messages may come in any order | `src/client.zig` | red | 3: QUIC mode as the client; the encrypted flight: order, extensions, and every altered byte; tickets are read past, malformed ones refused, and other messages too |
| `c-key-boundary`: bytes may follow a key change in one record | `src/client.zig` | red | 1: tickets are read past, malformed ones refused, and other messages too |
| `c-version`: an older server is not noticed | `src/client.zig` | red | 1: ServerHello: what is refused, and how |
| `c-version-other`: the server may pick another version | `src/client.zig` | red | 1: ServerHello: what is refused, and how |
| `c-session-id`: the session id echo is not compared | `src/client.zig` | red | 1: ServerHello: what is refused, and how |
| `c-suite-change`: the suite may change after a retry | `src/client.zig` | red | 1: ServerHello: what is refused, and how |
| `c-second-retry`: retries may go on | `src/client.zig` | red | 1: ServerHello: what is refused, and how |
| `c-empty-retry`: a retry may ask for nothing | `src/client.zig` | red | 1: ServerHello: what is refused, and how |
| `c-same-group-retry`: a retry may ask for the share it has | `src/client.zig` | red | 1: ServerHello: what is refused, and how |
| `c-cookie`: the retry cookie is not sent back | `src/client.zig` | red | 1: RFC 8448 section 5 as the client: HelloRetryRequest with a cookie, P-256 |
| `c-share-group`: a share of another group is used | `src/client.zig` | red | 1: ServerHello: what is refused, and how |
| `c-unknown-extension`: extensions that were not offered are let through | `src/client.zig` | red | 1: ServerHello: what is refused, and how |
| `c-ee-extension`: the same in EncryptedExtensions | `src/client.zig` | red | 1: the encrypted flight: order, extensions, and every altered byte |
| `c-alpn-required`: no ALPN answer is fine | `src/client.zig` | red | 2: ALPN is offered, and an answer is required; the encrypted flight: order, extensions, and every altered byte |
| `c-alpn-offered`: the server may pick a protocol nobody offered | `src/client.zig` | red | 1: the encrypted flight: order, extensions, and every altered byte |
| `c-alpn-one`: the server may pick several protocols | `src/client.zig` | red | 1: the encrypted flight: order, extensions, and every altered byte |
| `c-quic-params`: QUIC works without the server's parameters | `src/client.zig` | red | 1: QUIC mode as the client |
| `c-request-schemes`: a malformed certificate request is answered | `src/client.zig` | red | 1: a client certificate request is answered with an empty one |
| `c-no-wipe`: secrets stay in memory after a failure | `src/client.zig` | red | 1: ServerHello: what is refused, and how |
| `c-address-sni`: an IP address is sent as a host name | `src/client.zig` | red | 2: bad chains, in the manner of badssl.com; good chains with every kind of key |
| `c-exporter`: the exporter uses another secret | `src/client.zig` | red | 4: RFC 8448 section 3 as the client: 1-RTT handshake, ticket, data both ways, close; RFC 8448 section 5 as the client: HelloRetryRequest with a cookie, P-256; RFC 8448 section 7 as the client: middlebox compatibility mode; every suite and group, with and without a retry; exporters and data agree |
| `t-name`: the certificate's name is not checked | `src/trust.zig` | red | 2: bad chains, in the manner of badssl.com; chains: names, algorithms, constraints and the way to a root |
| `t-root`: a chain that ends nowhere is trusted | `src/trust.zig` | red | 2: bad chains, in the manner of badssl.com; chains: names, algorithms, constraints and the way to a root |
| `t-path`: links between certificates are not checked | `src/trust.zig` | red | 1: bad chains, in the manner of badssl.com |
| `t-path-len`: the path length limit is ignored | `src/trust.zig` | red | 2: bad chains, in the manner of badssl.com; chains: names, algorithms, constraints and the way to a root |
| `t-purpose`: a client's certificate serves a server | `src/trust.zig` | red | 1: bad chains, in the manner of badssl.com |
| `t-purpose-ca`: a CA for clients issues a server's certificate | `src/trust.zig` | red | 1: chains: names, algorithms, constraints and the way to a root |
| `t-algorithms`: chains signed with SHA-1 or SHA-224 are taken | `src/trust.zig` | red | 1: chains: names, algorithms, constraints and the way to a root |
| `t-dns-address`: a dNSName may hold the address asked for | `src/trust.zig` | red | 1: chains: names, algorithms, constraints and the way to a root |
| `t-address`: any address of that length matches | `src/trust.zig` | red | 1: bad chains, in the manner of badssl.com |
| `t-wildcard-empty`: a wildcard matches an empty label | `src/trust.zig` | red | 1: names: RFC 9525 section 6.3 and RFC 5280 section 4.2.1.10 |
| `t-constraints`: name constraints are ignored | `src/trust.zig` | red | 1: chains: names, algorithms, constraints and the way to a root |
| `t-constraints-root`: a root's name constraints are ignored | `src/trust.zig` | red | 1: chains: names, algorithms, constraints and the way to a root |
| `t-constraints-self`: a leaf that names itself as issuer escapes constraints | `src/trust.zig` | red | 1: chains: names, algorithms, constraints and the way to a root |
| `t-constraints-rollover`: a CA's own new certificate is held to its constraints | `src/trust.zig` | red | 1: chains: names, algorithms, constraints and the way to a root |
| `t-constraints-excluded`: excluded subtrees count for nothing | `src/trust.zig` | red | 1: chains: names, algorithms, constraints and the way to a root |
| `t-constraints-wildcard`: a wildcard over an excluded name is fine | `src/trust.zig` | red | 2: chains: names, algorithms, constraints and the way to a root; names: RFC 9525 section 6.3 and RFC 5280 section 4.2.1.10 |
| `t-constraints-label`: a constraint matches the end of a label | `src/trust.zig` | red | 1: names: RFC 9525 section 6.3 and RFC 5280 section 4.2.1.10 |
| `t-constraints-other`: a constraint on another kind of name is passed over | `src/trust.zig` | red | 1: chains: names, algorithms, constraints and the way to a root |
| `t-critical`: an unknown critical extension is passed over | `src/trust.zig` | red | 1: bad chains, in the manner of badssl.com |
| `t-order`: a certificate too many in the chain is fatal | `src/trust.zig` | red | 1: bad chains, in the manner of badssl.com |
| `legacy-version`: a ClientHello may say SSL 3.0 | `src/handshake.zig` | red | 1: ClientHello: what is refused, and how |
| `empty-alert`: an alert without content is only malformed | `src/connection.zig` | red | 1: records that cannot be right |
| `after-close`: a KeyUpdate is answered after close_notify | `src/connection.zig` | red | 1: close_notify is the last thing sent, and a steady writer still answers key updates |
| `answer-when-empty`: a KeyUpdate request is answered again only once all output has gone | `src/connection.zig` | red | 1: close_notify is the last thing sent, and a steady writer still answers key updates |
| `name-dot`: the server name is sent with the root's dot | `src/client.zig` | red | 1: a name with the root's dot is sent and matched without it |
| `t-key-usage`: a key that may not sign does | `src/trust.zig` | red | 1: bad chains, in the manner of badssl.com |
| `t-scheme`: the scheme need not fit the key | `src/trust.zig` | red | 1: a certificate without its key is worth nothing |
| `t-rsa-size`: RSA keys of any size are accepted | `src/trust.zig` | red | 1: good chains with every kind of key |
| `c-compat-ccs`: no ChangeCipherSpec before the second flight | `src/connection.zig` | red | 2: RFC 8448 section 7 as the client: middlebox compatibility mode; every suite and group, with and without a retry; exporters and data agree |
