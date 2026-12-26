# Audit of zig_mdns

26 December 2026, of commit 31c1cfaf, by someone who did not write it. The fix named here is in the
commits before the one that adds this file. Zig 0.17.0 with the forge's patch, Linux x86_64.

**Verdict: promote, for exactly this:** the mDNS and DNS-SD engine without I/O, asking and answering,
and `zmdns` on Linux, on links whose hosts may be hostile but where nothing is decided by what they say.

## What was checked, and how

| | |
|---|---|
| README | the first sentence and the claims about hostile hosts against the source |
| Source | all of `src/` and the parser it uses in `../zig_dns_server` read, asking what a host can do that writes any packet from any address |
| Attacks | `fuzz flood`: hosts that send without pause, from any address: 100 floods of two minutes, ReleaseSafe. No answer left the link, at most 24 unicast answers and 1,782 bytes multicast in a second |
| Time | `fuzz cost`: the largest messages made to be expensive, with 64 and 512 services |
| A second reading | `tools/compare.py`: invented messages read by the engine's parser and by Python, written from the RFCs: 5,763,000 understood alike, 1,433,624 of them malformed |
| The author's fuzzer | 600 seeds of 20,000 messages, ReleaseSafe: clean |
| Mutations | the author's 75 and 2 new ones: 77 of 77 red ([MUTATIONS.md](MUTATIONS.md)) |
| Other implementations | `tools/avahi.py` on Debian 12, against Avahi, python-zeroconf and dnspython: all 54 checks pass |

## What was fixed

It has a test that failed before.

- One packet of 8,972 bytes full of records about our own names kept an engine with 512 services busy
  for half a second. The limit on comparisons, which was there for questions, now holds for known
  answers and for responses too, and such a packet takes under 30 ms.

## What stays

- Anyone on the link can answer for any name, take one that is being claimed, and make a host rename
  itself. Multicast DNS has nothing against that.
- A multicast response is believed whatever its source address says.
- A host that invents source addresses can push others' records out of the cache.
- An engine with 512 services needs up to 35 ms for one packet of questions, so some thirty packets a
  second keep it busy. With 64 services, the default, the worst was 5 to 15 ms.

## What was not checked

- `zmdns` against Avahi on macOS or against Apple's responder; the freestanding build was only compiled.
- `src/net.zig` under attack: it was read, and used in the live runs.
- The rest of `../zig_dns_server`.
