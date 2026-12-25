# Mutation tests

Each mutation breaks one rule in the source, runs the tests that should notice, and records
which turned red. The tool works on a copy; the tree is not touched. The named tests must pass
before anything is broken, and a mutation that does not compile counts as a failure of the tool,
not as caught. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig      # from programs/zig_quic
```

For whole-connection mutations only the test meant to catch it is run (built without
optimisation), so the last column is a lower bound.

Recorded 25 Dec 2026 with the forge's Zig 0.17.0: 67 mutations, 67 red, none survived.
The first run had 63 of 67 red. What the other four showed:

- `tls-cert-verify` survived: the test that changes bytes of the server's flight is satisfied by
  the Finished check. A server with the right certificate and the wrong key was not tested. Now
  it is ("an impostor with the server's certificate but not its key").
- `hp-bits` survived: neither of RFC 9001's long header samples has the mask bit concerned, and
  between two copies of the same mistake it only looks like packet loss. A test now checks that
  the packet type stays readable under many masks.
- `no-probe` did not do what it said (it still resent the data), and `qpack-early-length` did not
  compile. Both were rewritten, and are red.

`tls-path-len` was added and run the same day, by itself. Whether an issuer may sign at all is
checked in the forge's patched std (`Certificate.Parsed.isCa`), out of this tool's reach. In a
copy of std without the CA half of it, and then without the keyCertSign half, the same test was red.

The client's TLS handshake has since moved to `zig_tls`. The six `tls-` mutations now break its
source and were run again on 25 Dec 2026: 6 red.

Two bugs were found by other tests and have a mutation to keep them out: `challenge-once` (a
lost PATH_RESPONSE left a new path unvalidated for good) and `h3-body-event` (a body was
announced before its bytes were there, which kept the event loop spinning; found by curl).

| mutation | file | result | tests red |
|---|---|---|---|
| `fixed-bit`: a packet with the fixed bit clear is parsed | `src/packet.zig` | red | 1: reject: malformed packet headers |
| `length-past-end`: a Length past the datagram is accepted | `src/packet.zig` | red | 3: hostile: random bytes never crash the parsers, and what parses writes back; reject: malformed packet headers; every flipped bit of a protected packet is refused |
| `sample-room`: a packet too short to be sampled is accepted | `src/packet.zig` | red | 2: reject: malformed packet headers; every flipped bit of a protected packet is refused |
| `pn-window`: packet numbers are never recovered downwards | `src/packet.zig` | red | 1: RFC 9000 A.2 and A.3: packet number coding |
| `pn-len`: packet number length leaves no margin | `src/packet.zig` | red | 1: a truncated packet number is recovered for every length the encoder picks |
| `hp-bits`: long headers are masked like short ones | `src/protection.zig` | red | 1: RFC 9001 section 5.4.1: the packet type stays readable, whatever the mask |
| `nonce`: the packet number is not mixed into the nonce | `src/protection.zig` | red | 3: RFC 9001 A.2: client Initial, sealed byte for byte and opened; RFC 9001 A.3: server Initial, sealed byte for byte and opened; RFC 9001 A.5: ChaCha20-Poly1305 short header and the key update secret |
| `retry-tag`: the Retry integrity tag is not compared | `src/protection.zig` | red | 1: RFC 9001 A.4: Retry integrity tag |
| `ku-label`: key update uses the wrong label | `src/protection.zig` | red | 1: RFC 9001 A.5: ChaCha20-Poly1305 short header and the key update secret |
| `frame-type-shortest`: overlong frame types are accepted | `src/frame.zig` | red | 1: reject: malformed frames |
| `ack-underflow`: an ACK range may run below zero | `src/frame.zig` | red | 1: reject: malformed frames |
| `frame-space`: any frame is allowed in Initial packets | `src/frame.zig` | red | 1: Table 3: which frames Initial and Handshake packets may carry |
| `cid-prior`: Retire Prior To may exceed the sequence number | `src/frame.zig` | red | 1: reject: malformed frames |
| `stream-offset`: stream data may pass 2^62-1 | `src/frame.zig` | red | 1: reject: malformed frames |
| `tp-duplicate`: a transport parameter may be repeated | `src/transport_params.zig` | red | 1: reject: transport parameters out of range, duplicated, or from the wrong side |
| `tp-server-only`: a client may send server-only parameters | `src/transport_params.zig` | red | 1: reject: transport parameters out of range, duplicated, or from the wrong side |
| `qpack-ric`: Required Insert Count is not unwrapped | `src/qpack.zig` | red | 3: our encoder and decoder agree over a long, lossy conversation; qifs: field sections encoded by six implementations decode to the original; section 4.5.1.1's example: 100 bytes, 10 inserts, encoded 4 is 9 |
| `qpack-capacity`: the peer sets any table capacity | `src/qpack.zig` | red | 1: reject: the encoder stream's rules |
| `qpack-evicted`: an entry above Required Insert Count may be used | `src/qpack.zig` | red | 1: section 4.5.1.1's example: 100 bytes, 10 inserts, encoded 4 is 9 |
| `qpack-section-limit`: a field section may be any size | `src/qpack.zig` | red | 1: a field section over the announced limit is refused, before its memory is spent |
| `qpack-refs`: entries still referred to may be evicted | `src/qpack.zig` | red | 1: our encoder and decoder agree over a long, lossy conversation |
| `qpack-early-length`: an impossible string length is waited for | `src/qpack.zig` | red | 1: reject: the encoder stream's rules |
| `qpack-increment`: the peer may acknowledge inserts never made | `src/qpack.zig` | red | 1: reject: the decoder stream's rules |
| `amplification`: an unvalidated client gets five times what it sent | `src/connection.zig` | red | 1: section 8.1: at most three times what an unvalidated client sent |
| `token-address`: a Retry token works from any address | `src/endpoint.zig` | red | 1: a Retry token from another address, or too old, is refused with INVALID_TOKEN |
| `token-age`: a Retry token never expires | `src/endpoint.zig` | red | 1: a Retry token from another address, or too old, is refused with INVALID_TOKEN |
| `reset-smaller`: a stateless reset may be as long as its cause | `src/endpoint.zig` | red | 1: stateless resets are smaller than their cause, bounded in number, and not for tiny packets |
| `reset-rate`: stateless resets are not limited | `src/endpoint.zig` | red | 1: stateless resets are smaller than their cause, bounded in number, and not for tiny packets |
| `reset-token`: any unreadable packet counts as a stateless reset | `src/cids.zig` | red | 1: a server that lost its state resets the connection |
| `vn-echo`: Version Negotiation need not echo our IDs | `src/connection.zig` | red | 1: the client believes Version Negotiation only when it echoes its IDs and lacks version 1 |
| `vn-downgrade`: Version Negotiation listing version 1 is believed | `src/connection.zig` | red | 1: the client believes Version Negotiation only when it echoes its IDs and lacks version 1 |
| `tp-odcid`: original_destination_connection_id is not checked | `src/connection.zig` | red | 1: transport parameters that do not match the packets are refused |
| `tp-retry`: retry_source_connection_id is not checked | `src/connection.zig` | red | 1: transport parameters that do not match the packets are refused |
| `duplicate-pn`: a repeated packet is processed again | `src/connection.zig` | red | 1: a repeated packet number is processed once |
| `reserved-bits`: reserved header bits are ignored | `src/connection.zig` | red | 1: reserved header bits: PROTOCOL_VIOLATION, but only once authenticated |
| `empty-payload`: a packet without frames is accepted | `src/connection.zig` | red | 1: every violation closes the connection with the code the RFC gives |
| `ack-unsent`: ACK of a packet never sent is accepted | `src/connection.zig` | red | 1: every violation closes the connection with the code the RFC gives |
| `ack-skipped`: ACK of a skipped packet number is accepted | `src/connection.zig` | red | 1: an acknowledgment of a packet number that was skipped is an attack |
| `double-update`: two key updates in a row are accepted | `src/connection.zig` | red | 1: the peer updating keys twice without hearing from us is an error |
| `stream-flow`: a stream's flow control limit is not enforced | `src/connection.zig` | red | 1: every violation closes the connection with the code the RFC gives |
| `conn-flow`: the connection's flow control limit is not enforced | `src/connection.zig` | red | 1: the connection window is enforced over all streams together |
| `final-size`: data may pass the final size | `src/connection.zig` | red | 1: every violation closes the connection with the code the RFC gives |
| `stream-limit`: the peer may open any number of streams | `src/connection.zig` | red | 1: every violation closes the connection with the code the RFC gives |
| `cid-limit`: the peer may issue any number of connection IDs | `src/cids.zig` | red | 1: every violation closes the connection with the code the RFC gives |
| `crypto-ahead`: CRYPTO data is buffered without limit | `src/connection.zig` | red | 1: every violation closes the connection with the code the RFC gives |
| `challenge-once`: PATH_CHALLENGE is sent once only | `src/connection.zig` | red | 1: the client's address changes: the server follows once it is proven, and the transfer goes on |
| `path-response`: any PATH_RESPONSE validates a path | `src/connection.zig` | red | 1: a PATH_RESPONSE that does not echo the challenge proves nothing |
| `no-probe`: nothing is sent on a probe timeout | `src/connection.zig` | red | 1: recovery: a tail loss is probed after about one PTO, not after a timeout of seconds |
| `cc-no-halve`: congestion does not shrink the window | `src/recovery.zig` | red | 1: congestion: the window halves on loss, once per round trip, and persistent congestion floors it |
| `rtt-min`: the peer's delay may push a sample below the minimum | `src/recovery.zig` | red | 1: round-trip time: the arithmetic of RFC 9002 section 5.3 and 6.2.1 |
| `tls-finished`: the server's Finished is not checked | `../zig_tls/src/client.zig` | red | 1: TLS client: no changed byte of the server's flight goes unnoticed |
| `tls-cert-verify`: CertificateVerify is not checked | `../zig_tls/src/client.zig` | red | 1: an impostor with the server's certificate but not its key is refused |
| `tls-name`: the server's name is not checked | `../zig_tls/src/trust.zig` | red | 1: the client refuses a server it cannot authenticate, with the right alert |
| `tls-root`: any chain is trusted | `../zig_tls/src/trust.zig` | red | 1: the client refuses a server it cannot authenticate, with the right alert |
| `tls-path-len`: a chain may be deeper than its issuers allow | `../zig_tls/src/trust.zig` | red | 1: an issuer that may not sign, or not that deep a chain, is refused |
| `tls-alpn`: the server need not pick a protocol | `../zig_tls/src/client.zig` | red | 1: TLS client: what EncryptedExtensions must and must not hold |
| `h3-settings-first`: the control stream may start with any frame | `src/h3.zig` | red | 1: connection errors: each rule with its code |
| `h3-critical`: a critical stream may end | `src/h3.zig` | red | 1: connection errors: each rule with its code |
| `h3-frame-cut`: a frame cut short by the end is ignored | `src/h3.zig` | red | 1: connection errors: each rule with its code |
| `h3-data-first`: DATA may come before HEADERS | `src/h3.zig` | red | 1: connection errors: each rule with its code |
| `h3-body-event`: a body is announced when no bytes are there | `src/h3.zig` | red | 1: (never ends) |
| `h3-ghost`: a given-up stream still reports news | `src/connection.zig` | red | 1: a request cancelled with news of it still queued is not opened again |
| `h3-goaway`: GOAWAY may go up | `src/h3.zig` | red | 1: connection errors: each rule with its code |
| `h3-upper`: upper case field names are accepted | `src/h3_message.zig` | red | 1: malformed requests are refused one by one; the connection lives |
| `h3-value`: CR, LF and NUL are accepted in values | `src/h3_message.zig` | red | 1: malformed requests are refused one by one; the connection lives |
| `h3-connection`: connection-specific fields are accepted | `src/h3_message.zig` | red | 1: malformed requests are refused one by one; the connection lives |
| `h3-length`: content-length need not match the body | `src/h3_message.zig` | red | 1: malformed requests are refused one by one; the connection lives |
| `h3-host`: host may differ from :authority | `src/h3_message.zig` | red | 1: malformed requests are refused one by one; the connection lives |
