# Audit, 26 December 2026

By a Claude session that did not write the library, against `d7467cf0`, on Debian 12 (x86_64), with Zig 0.17.0 and the forge's patches. No person has reviewed it.

## Read

All of `src/`.

## Found and mended

| Where | What |
|---|---|
| `Parser.parseRecord` | The data of an SOA or MX record whose names have the greatest length did not fit its buffer. |
| `Server` | What is itself an answer was answered. |
| `Server` | An answer longer than 512 bytes was cut in the middle of a record. Without EDNS and with a TCP port that nobody accepted on, it could not be had at all. |
| `Server` | NOTIFY, UPDATE, other classes and several questions were answered as if they were plain queries. Errors came without the question. |
| `Server` | The rate limit and the cache that the README named were not used. There is a rate limit now, over a table of one size with a keyed hash. The cache, which compared a hash and not the name, is gone. |
| `Server` | ANY gave every record, and each answer the name servers besides. |
| `Zone` | Names with only names below them, and wildcards asked for another type, were said not to exist. Wildcards also stood for names below names that exist. Below a cut there was "no such name" and not a referral. |
| `ZoneParser` | Records over several lines, or with a comment after them, were left out in silence, and so was the SOA of the README's own example. Hosts named like a type or a class were misread. A TTL that is too large ended the program. |
| `dnssec.zig` | Key tags were not those of RFC 4034. ECDSA "signatures" were hashes that nobody can verify, and the validator took everything. Ed25519 is left, with RFC 8080's examples. |
| `dot.zig` | One address could hold every connection, and a client that took no answers held its place for as long as it liked. |
| `main.zig` | `--doh`, `--dnssec` and `--config` did nothing. An address or port that could not be read became `0.0.0.0` and 53. |
| `doh.zig` | Did not compile once used. Removed. |

Each is shown by a test in `src/` with its mutation, or by `tools/live.py`.

## Run

| What | How much | Result |
|---|---|---|
| `tools/partner.py`: random zones with wildcards, cuts, glue, chains and empty names, asked of BIND 9, NSD and Knot DNS as well | 152,640 questions, 360 zones | every answer is one that at least one of the three gives. They differ among themselves on 7,803: often in the TTL of an SOA |
| `tools/zonetext.py`: zone files damaged at random, against dnspython | 20,500 files | both take: the same records |
| `dns-fuzz`: damaged queries and zone files, answers read by a second reader | 368,376,000 messages, 3,683,760 zone files | no difference, no leak |
| `tools/live.py`: held and slow connections, a flood, SIGTERM | | pass; 31 MiB at most |
| `tools/dot_interop.sh`: Go's `miekg/dns` over TLS | 5 queries | pass |
| Zones and answers of RFC 1035 §5.3, RFC 4592 §2.2.1 and RFC 8080 §6.1 | in `zig build test` | pass |
| `tools/mutate.py` | 52 mutations | all red |

`zig-lens --strict` has no gating finding.

One side takes what the other refuses in 1 file of 100: dnspython takes a name without a record and `\.` inside an address, and refuses digests of a wrong length.

## Who uses it

`zig_mdns`, which imports `src/protocol/parser.zig`. Of it, it uses names, questions and headers, and not `parseRecord`. Its tests pass with this version (56 of 56).

## Not looked at

- `zig_tls`, which has an audit of its own.
- Speed: UDP has one thread, and a zone is searched through a hash table for each label of a name.
- Zones with hundreds of thousands of records: a record takes about 1.3 KiB.
- Big-endian and 32-bit systems, and macOS beyond a build.
