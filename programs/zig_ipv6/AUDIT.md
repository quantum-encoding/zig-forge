# Audit

25 Dec 2026, of commit `27b3283e`, by an agent that had not written the code. The fixes below are in
the commit that adds this file. Machine: Debian 12, Linux 6.1.0-59, x86_64, patched Zig 0.17.0.

**Verdict: promote, for exactly this scope:** `Host` and its parts as an IPv6 host on one Ethernet
interface, under the conditions in README.md, "What the caller must guarantee". Not included: use
in a kernel or on real network hardware, where it has not run.

## Checked

| What | How | Result |
|---|---|---|
| README, first sentence | against the source: verbs, direction, scope | agrees |
| README, numbers | each run again: 76 tests, 40 demo checks, fuzz ×60, sizes of 110 KB and 25 KB | agree |
| RFC texts | all 14 fetched again from rfc-editor.org | sha256 equal |
| scapy 2.8.0 wheel | fetched again from PyPI | sha256 equal |
| `packets.tsv`, `messages.tsv` | made again with that wheel | equal, octet for octet |
| `addresses.tsv` | made again with CPython 3.11, the recording being from 3.14 | differs where 3.11 writes IPv4-mapped addresses in hexadecimal, and in the mangled texts drawn from those |
| Linux recordings | made again on Linux 6.1, the recording being from 7.3 | equal but for random fields |
| Source | all of `src/` read against RFC 8200, 4861, 4862, 4443, 8201, 6724, 7217, 8981, 9777, 5722, 6946, 6980, 7112 | the fixes below |
| Linux, side by side | `tools/linux_diff.py`, a generator without scapy: 360,000 cases, nine seeds | every difference has a stated reason |
| Own fuzzer | storms of well-formed RA, NS, NA, Redirect, MLD and error messages, 3 × 1.8 million, ReleaseSafe | clean after the fixes |
| Author's fuzzers | ×60 with new seeds, ReleaseSafe | clean |
| Mutations | 45 of the audit's own, 131 of the author's | 176 red; 16 of the 45 were green at first and got tests |
| Freestanding | code generated for x86_64 and aarch64, undefined symbols and stack frames read | `memcpy`, `memmove`, `memset`; 4 KB release, 14 KB Debug |
| Zig 0.16.0 | `zig build test` | 96 of 96 |

## Fixed, each with a test that failed first

- The destination cache keeps the destinations this node uses when it answers many others;
  `Outgoing.unproven` lets the caller mark its own answers.
- The neighbor cache lets entries with no known address go first, and a packet whose neighbor had to
  make room comes back as a failure.
- The ICMPv6 error limit spends one or two tokens at random.
- `send` and `ping` refuse interface-local and reserved multicast scopes and IPv4-mapped addresses.
- A Router Advertisement from one of the node's own addresses is ignored.
- An own address still under duplicate detection never becomes a neighbor.
- A reassembled packet carries the congestion mark of any fragment; mixed ECN marks are refused.
- Hop-by-Hop Options named by a Fragment header are an unrecognized Next Header.
- No error is sent about a packet cut off before its ICMPv6 type.
- `Options.groups` is limited at compile time to what one MLD report can hold.
- `zig build test` generates code for the freestanding targets; before, it only checked types.

## Not checked

- Zigix, real network cards, big-endian machines, and more than one CPU.
- MLD and the timers of address autoconfiguration against another implementation while running,
  beyond what `tools/demo.py` does; they were read against the RFCs and fuzzed.
- Timing side channels.
