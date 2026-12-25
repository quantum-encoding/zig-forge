# Audit of zig_wireguard

25 Dec 2026, by an agent that did not write the code. Audited: commit 27b3283e. The fixes and
tests below are in the commit that adds this file; every result is for the code with them, unless
it says otherwise. Zig 0.17.0 with the forge's patch.

**Verdict: promote**, for exactly this: the module (`Device`: both sides of the WireGuard handshake,
transport data, replay window, cookies, rate limit, timers, allowed IPs, roaming), the config
reader, and `zwg` on x86_64 Linux as a foreground program for one interface with numeric endpoints.
Not promoted: `zwg` on other processors, on machines where replies must leave from a chosen local
address, or where throughput matters.

## Checked

| what | how | result |
|---|---|---|
| README's first sentence | against the source | agrees |
| Recorded sessions | recorded again from wireguard-go b3bc704e with new keys, and the suite run on those | 65 of 65 |
| Upstream tables | replay, allowed IPs and rate limiter read row by row against wireguard-go's tests | equal; rows that remove with a nil peer are left out, as the README says |
| Source | all of `src/`, against the whitepaper, wireguard-go b3bc704e and Linux v6.12 | what was found is under Fixed |
| wireguard-go's device, virtual clock | `tools/against_wireguard_go/` | below |
| Live | `tools/interop.py` with Linux 6.1.0, wireguard-go and a second `zwg` | 13 of 13 each; soak: 1000 pings each across a rekey, none lost |
| Config files | `tools/config_compare.py` against `wg` ba8556ce | 39 of 39; 1281 addresses taken and 600 refused as inet_pton does |
| Tests | `zig build test` from an empty cache; unit tests in ReleaseSafe, ReleaseFast, and as aarch64 code under QEMU | 65 of 65 each |
| Mutations | `tools/mutate.py`; those no test can tell apart are in `MUTATIONS.md` | 114 of 114 caught |
| Zig's fuzzer | `--fuzz=60K` on datagrams | 60,082 runs, no failure, 82 paths |
| `zig-lens --strict` | | clean |

Against wireguard-go's device:

- Hostile network: 24,000 worlds of random loss, duplication, reordering, replay, damage,
  reflection, roaming and load; 1,222,245 packets delivered, 1,502,255 hostile datagrams, 216,467
  cookie replies. No packet arrived twice or altered, and every tunnel worked again afterwards.
- The same initiations to both: 2400 of 2400 answered by both or by neither.
- Replay window 300,000 counters, allowed IPs 200,000 operations, rate limiter 100,000 requests:
  no difference.
- Timers: 120 schedules, messages counted per side. Two runs of wireguard-go with itself differed
  on 22 sides; the pairings with `zig_wireguard` on 18 to 52. The excess comes from the first two
  differences the README lists: with a patch to wireguard-go that postpones a retry, as here, it was
  20 against 21 to 40, and what is left of that is mostly ages of exactly 120 s.

## Fixed

- An unanswered handshake has its own 90 s limit; before, it shared the timer of the old sessions.
- Erasing old sessions leaves a handshake under way alone.
- A peer with a persistent keepalive and no endpoint connects as soon as it is given one.
- Timers need no memory, so none can fail for lack of it.
- `zwg` erases preshared keys from the parsed file as well as the private key.
- The optimised hostile-input test (200,000 datagrams) failed at 27b3283e: its clock stands still,
  so it put the device under load and the last genuine message was asked for a cookie. The test
  sets the threshold out of reach; load has tests of its own.
- 23 tests were added, most for mutations that survived.

## To know when using it

- A `PeerId` is a slot number. After `removePeer` the next peer added may get the same one, so drop
  every copy of it.
- At `max_allowed_ips`, moving a prefix from one peer to another is refused too: remove it first.

## Not checked

- Constant time, and copies of keys that the compiler may leave in registers or on the stack.
- The Linux layer by mutation; only the live runs cover it.
- `zwg` on real networks, on aarch64, or for longer than 200 s.
- Being under load with the kernel as the peer. With wireguard-go it was, in both directions.
