# Audit of zig_quic

- **Date:** 25 December 2026.
- **Commit audited:** 27b3283e, with the fixes below on top of it.
- **Auditor:** an AI agent (Claude) that did not write the library. No person took part in it.
- **Where it ran:** x86_64 Linux (Debian 12), the forge's patched Zig 0.17.0, ReleaseSafe for
  everything that opens connections.

## Verdict

**Promote, once `zig_tls` is**, for exactly this scope: QUIC version 1 (RFC 9000, 9001, 9002) as
client and server through `Connection` and `Endpoint`, and HTTP/3 (RFC 9114) with QPACK
(RFC 9204) through `h3`, without what the README lists as not supported. The handshake and the
certificate checks are `zig_tls`'s, whose own audit is not finished; until it is, nothing here
is better than that. `udp` is promoted for Linux only.

## What was checked, and how

**The README against the source.** Every claim and number was run. Corrected: stateless reset
was said to work both ways; the quic-go recipe lacked `go mod tidy`; the encoded size of a field
section and two unsupported cases were not mentioned.

**The anchors.** RFC 9001 and RFC 9204 were fetched again from rfc-editor.org; the extraction
scripts give the files in `testdata/` and `src/qpack_static.zig` byte for byte. The 25 qifs files
were fetched again from github.com/qpackers/qifs at da52cd9 and are equal. Without the
round-trip tests, packet protection, packet numbers, QPACK decoding and the frame, packet and
parameter errors are still held by outside data; connection behaviour is held by interop and
h3spec, and otherwise by our own reading of the RFCs.

**The source.** All of `src/` was read against RFC 9000, 9001, 9002, 9114 and 9204.

**Mutations.** 97 of our own (`tools/mutate_rules.py`), none of them the author's, each run against all tests. In
the first round 92 were run: 43 were caught, 42 survived and 7 did not compile. The rules were in
the code, but no test would have noticed them go. `src/rules_test.zig` came from that. Of the 97
now, 96 are caught. The last, `early-1rtt`, changes nothing: the check it removes is a second one,
as the server has no 1-RTT read keys before the client's Finished. The author's 68 were run again
after the fixes: 68 caught. `MUTATIONS.md` has the list.

**A fuzzer of another design**, `src/soak.zig`: a peer with the real keys that knows the
connection's state, on QUIC and on HTTP/3 with QPACK; and honest traffic over a bad link while
allocations fail. The last run, on the final
source in ReleaseSafe, was six processes of 40 minutes each: 2,535,104 connections in `quic` mode, 1,441,519 in
`h3` and 2,028,493 in `oom`, without a finding. Earlier runs found two of the defects below.

**A differential run** of the QPACK decoder against ls-qpack (pylsqpack, as aioquic uses it) on
89,000 sections and encoder streams, about 70 % of them damaged: wherever both decoded a section
the fields were the same. The two differ in what they refuse and when. The samples looked at were
a negative Base and entries larger than the table (refused here, as the RFC says), and an empty
section, a Required Insert Count higher than needed and a Huffman error in an unfinished
instruction (accepted here, which the RFC allows).

**Other implementations.** `interop/run.py`: 31 of 31, with aioquic 1.10.0, quic-go 0.67.0, curl 8.24.0 and TShark 4.0.17.
h3spec 0.1.15 against `examples/h3_server.zig`: 85 of 85 cases, one skipped because it needs
0-RTT.

## What was fixed

Each has a test that failed before (`src/audit_test.zig`, `src/rules_test.zig`).

- Old read keys are kept until the peer has used the new ones (RFC 9001 section 6.1).
- A connection ID can be retired only after it was sent (RFC 9000 section 19.16), one given up is
  never used again, and changes of ID cancel out instead of piling up.
- Records of sent packets that nothing depends on are bounded; a stream that was read keeps no
  large buffer.
- An acknowledgment that has to wait does not leave the timer in the past.
- An answer to a path probe keeps to what its address may still be sent.
- Stateless resets are recognised from 21 bytes up, and only for IDs in use (section 10.3.1).
- A client drops a server's Initial packet that carries a token (section 17.2.2).
- Version Negotiation has room for connection IDs of 255 bytes (RFC 8999).
- HTTP/3: ending a message whose last bytes waited for room is handled in one place; abandoned
  streams are told to the QPACK encoder (RFC 9204 section 4.4.2); CONNECT is a tunnel (RFC 9114
  section 4.4); no blanks or control bytes in :scheme, :authority and :path; a server cannot send a
  body before its headers; running out of memory within a message closes the connection;
  after a connection error nothing more is read from the streams.

`Connection.updateKeys` no longer takes the time.

## What was not checked

- macOS and other processors: `src/udp.zig` for macOS compiles only, and no test ran on arm64.
- `zig_tls` beyond how it is used here. It has an audit of its own, as had `zig_http2`, whose
  Huffman code QPACK uses.
- Constant time, beyond the use of `std.crypto.timing_safe` for tokens and tags.
- Speed, fairness of the congestion control on real networks, and paths other than loopback and
  the simulation.
- Thousands of connections at once on one `Endpoint`.
