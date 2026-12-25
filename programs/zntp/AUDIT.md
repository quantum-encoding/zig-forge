# Audit of zntp

25 December 2026, of commit 27b3283e, by someone who did not write it. The fixes named here are in
the commit that adds this file. Zig 0.17.0 with the forge's patch, Linux 6.1 x86_64.

**Verdict: promote, for exactly this:** an NTPv4 client (RFC 5905, client mode) with Network Time
Security (RFC 8915, AEAD_AES_SIV_CMAC_256), as a library and as the programs `zntp query`, `once`
and `daemon` on Linux. Not promoted: Zigix and macOS as platforms, and the simulator (`src/sim.zig`).

## What was checked, and how

| | |
|---|---|
| README | the first sentence and the claims against the source; the test commands were run, except those on Zigix |
| Anchors | the four RFCs and the draft in `ANCHORS.md` fetched again, and the chrony tarball: all checksums are right. chronyd 4.9, built from it, gives the same nine verdicts as in `vectors/chrony.txt` |
| Source | all of it read, against RFC 5905 sections 7 to 11 and RFC 8915 sections 4 and 5 clause by clause, and for what each failed call leaves behind |
| Mutations | the author's 89 and 47 new ones: 136 of 136 red ([MUTATIONS.md](MUTATIONS.md)) |
| Majority | `tools/fuzz_model.py`: random sets of clocks against `chronyd -Q`; 13,248 sets. 12,760 are judged alike, 2,636 of them as without a majority; 484 have one only by chronyd's rule and 4 only by the RFC's. Each result of zntp also lies in the interval of section 11.2.1, found by brute force |
| Key establishment | the same tool: answers built from the grammar of RFC 8915 section 4 and then broken, against a second reading of it in Python; 29,473,000 answers understood alike |
| Protected answers | the same tool: a server side of its own, with fields added, moved, cut and changed; 16,846,200 sessions |
| Lying servers | the same tool: simulated networks of up to nine servers with fewer than half lying, drifting away, vanishing or refusing, from any clock at boot, with a wrong oscillator and lost packets: the clock and the learnt frequency against the truth; 1,280,940 networks |
| On the path | `tools/path_test.py` against chronyd, 8 of 8 |
| NTS | `tools/chrony_nts_query.py` against chronyd, 10 of 10 |
| Real clock | `tools/linux_vm.sh`: a kernel that starts in 2020, three chronyd servers and one an hour wrong: stepped to the right second, then slewed; no root and no capabilities in the network process |

The fuzzers ran against ReleaseSafe programs.

## What was fixed

Each has a test that failed before.

- With NTS, a refusal without protection counts only if no protected answer to the same request comes.
- An ICMP error does not end a request.
- Steps after the first correction share one bound per hour, and a slew counts as the first correction.
- A configured server keeps its vote when another server's key establishment names its address.
- The frequency is the median over the servers in the majority, followed only as far as more of them
  agree than may be wrong.
- An old sample has to be quicker by what the clock may have drifted since, as far as the frequency is unknown.
- A rough estimate is held to be only as good as the widest bound in its majority, so a step on it always
  brings the clock closer to the truth.
- The first samples are 2.1 s apart, not less than the RFC's 2 s.
- The network process cannot gain privileges through a program it starts.

## Where it differs from chronyd

Both look for an interval that more than half of the clocks share. zntp then counts the midpoints in
it (RFC 5905 section 11.2.1), chronyd the clocks whose own interval holds it or lies in it. So each
finds a majority in some sets where the other finds none. Every difference seen is explained by these
two rules, and zntp agrees with a brute-force reading of the RFC's in all sets.

## What was not checked

- Zigix, and Linux on aarch64 (the author's runs are in the README).
- TLS itself: `../zig_tls` was used as it is.
- Servers other than chronyd 4.9, and the public default servers.
- Suspend, leap seconds, and several weeks of running.
- One machine that answers at several addresses has several votes; the README says so.
