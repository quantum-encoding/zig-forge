# Audit

25 Dec 2026, of commit `4a1af482`, by an agent that had not written the code. The fixes below are in
the commit that adds this file. Machine: Debian 12, Linux 6.1.0-59, nftables 1.0.6, x86_64, patched
Zig 0.17.0.

**Verdict: promote, for exactly this scope:** the library (`Firewall`, `compile`, `Table`, `explain`,
`describe`) as a stateful packet filter for one host, under README.md, "What the caller must
guarantee". Not included: `zfw run`, which is a test bed; forwarding; and use inside a kernel, where
it has not run.

## Checked

| What | How | Result |
|---|---|---|
| README, first sentence | against the source: verb, direction, scope | agrees |
| README, numbers | each run again: corpora, 24 demo checks, live oracle, memory sizes | agree; the freestanding check generated no code, now it does |
| RFC 9293 and 5961 texts | fetched again from rfc-editor.org | sha256 equal |
| Recorded kernel verdicts | six corpora made again on another kernel (6.1, recorded on 7.3) | same packets but for some random payload; same verdicts, but for five about rate limits, which depend on real time and where the filter agrees with both recordings |
| Linux, author's generator | `tools/oracle.py`, six new seeds: 1500 cases, 32,489 packets | 0 mismatches |
| Linux, own generator | `tools/walk.py`: built without scapy, aimed at the edges of rules, windows and quotations: 5200 cases, 189,298 packets | three mismatches, all TCP, each explained in README.md, "Where Linux refuses and this does not" |
| Source | all of `src/` read against RFC 791, 792, 1122, 4443, 4861, 5722, 5961, 6980, 7112, 7323, 8200, 9293 | the fixes below |
| Own fuzzer | a model of what the host has said, random traffic with no accept rule: six seeds, 200 million steps each, ReleaseSafe | nothing but answers came in; tables whole |
| Author's fuzzers | Zig's fuzzer: 404,246 rule files, 203,174 packet sequences | clean |
| Mutations | 57 of the audit's own, 54 of the author's | 111 red; 25 of the 57 were green at first and got tests |
| Freestanding | code generated for x86_64 and aarch64, undefined symbols and stack frames read | `memcpy`, `memmove`, `memset`, two compiler-rt shifts; largest frame 5.5 KB |
| Debug, ReleaseSafe, ReleaseFast, Zig 0.16.0 | `zig build test` | 77 of 77 each |
| `zig-lens --strict` | on this directory | clean |

## Fixed, each with a test that failed first

- When the fragment table is full, the oldest inbound datagram gives way. The host's own datagrams
  are replaced only by each other.
- Addresses that no packet on a link can have are refused before any rule: `bad_address`.
- Neighbour discovery with a Fragment header is refused (RFC 6980).
- An ICMP error must quote a query with code 0.
- After a refused connection attempt, late answers to it no longer pass.
- `commit` refuses a table whose compilation did not finish.
- The search for rules that can never be reached is bounded, and says when it gave up.
- The reserve of fragment slots for the host is gone: with the rule above it had no effect.
- `zig build test` generates code for the freestanding targets; before, it only checked types.

## Not checked

- Zigix, real network cards, big-endian machines, and more than one CPU.
- Timeouts against another implementation: they are this library's own, from RFC 4787 and 5382.
- `zfw run` as a program that strangers can reach, beyond reading it and running the demo.
- Timing side channels.
