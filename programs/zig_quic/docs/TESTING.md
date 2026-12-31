# How zig_quic is tested

## Tests

`zig build test` runs 142 tests:

| Anchor | Source | Result |
|---|---|---|
| RFC 9001 Appendix A, all of it: keys, client and server Initial, Retry, ChaCha20 packet, key update | `testdata/rfc9001_appendix_a.txt`, cut from the RFC by `tools/extract_rfc9001.py` | byte for byte |
| RFC 9000 Appendix A.1 to A.3 examples | in `src/codec_test.zig` | all |
| RFC 9204 Appendix B, all five examples | `testdata/rfc9204_appendix_b.txt`, cut by `tools/extract_rfc9204.py` | all |
| QPACK by six other encoders (f5, ls-qpack, nghttp3, proxygen, qthingey, quinn) | `testdata/qifs`, from github.com/qpackers/qifs at da52cd9 (its licence and `SHA256SUMS` beside it) | 432 of 432 field sections |
| qifs `encoded/errors` | copied into `src/qpack_test.zig` | 10 of 12 refused; err9 and err10 were written for an older draft's static table and are valid in RFC 9204 |

The extracted files name the RFC's URL and the sha256 of the text they were cut from.

Zig's coverage-guided fuzzer ran 1,005,487 inputs through the packet, frame, transport
parameter, QPACK and message parsers without a finding (25 Dec 2026):

```sh
zig build test-codec --fuzz=1M -Dtest-filter="fuzz: every" -Doptimize=ReleaseSafe
```

On x86_64 Linux it needs an optimised build; the Debug backend adds no coverage points.

The rest are our own: whole connections on a virtual network with seeded loss, reordering,
duplication and corruption (`src/sim.zig`); a peer with valid keys that breaks one rule at a
time and must be answered with the RFC's error code (`src/hostile_test.zig`,
`src/h3_test.zig`); each byte of the server's TLS flight changed in turn; allocation failure at
every point; random bytes at every parser; one test for each rule nothing else would miss
(`src/rules_test.zig`), and what must stay bounded over time (`src/audit_test.zig`).
`MUTATIONS.md` lists the checks that were broken on purpose, and the tests that noticed.

`src/soak.zig` is a second fuzzer, aware of the protocol's structure: it seals frames, HTTP/3
and QPACK bytes with the real keys, near the edges of what the connection's state allows, or
lets allocations fail under honest traffic. It checks for leaks, memory, timers that stick and
the 3x limit. `AUDIT.md` has the length of the runs.

```sh
zig build soak && zig-out/bin/soak quic 1 60      # also h3 and oom: first seed, seconds
```

## Interop

`interop/run.py` runs these on loopback, 31 of 31 on 25 Dec 2026:

| Peer | Runs |
|---|---|
| aioquic 1.10.0 | client and server: large and many streams, Retry, key update, new connection ID, NAT rebind, HTTP/3 with dynamic QPACK (ls-qpack) |
| quic-go 0.67.0 | client and server: large and many streams, Retry, key update, HTTP/3 |
| curl 8.24.0 (ngtcp2 1.26.0, nghttp3 1.19.0) | client: GET, POST, HEAD, 200 parallel requests |
| TShark 4.0.17 | decrypts our packets, through a key update, with our key log |
| h3spec 0.1.15 | client that breaks one rule at a time: 85 of 85 cases answered as the RFCs say, 1 skipped (0-RTT) |

```sh
python3 -m venv v && v/bin/pip install aioquic==1.10.0
(cd interop/quicgo && go mod init quicgo && go get github.com/quic-go/quic-go@v0.67.0 && go mod tidy && go build)
zig build interop-peers -Doptimize=ReleaseSafe
python3 -I interop/run.py --python v/bin/python --quicgo interop/quicgo/quicgo
```

The certificates used there and in the tests are signed with keys that RFC 9500 and RFC 8410
publish for testing. They protect nothing.
