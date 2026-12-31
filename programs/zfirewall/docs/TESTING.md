# How zfirewall is tested

| Anchor | What runs | Where |
|---|---|---|
| Linux nftables verdicts on scapy's packets, recorded | 122 cases, 2574 packets, 0 mismatches; 63 of them "stricter", below | `zig build test` |
| The same, live, any seed | `tools/oracle.py`, then `replay` | by hand: Linux, nft, scapy |
| Linux nftables verdicts on packets made to be awkward, recorded | 55 cases, 1409 packets, 0 mismatches; 26 stricter | `zig build test` |
| The same, live, any seed | `tools/walk.py`, then `replay` | by hand: Linux, nft |
| RFC 9293 figures 6 to 13, 3.10.7.3, 3.10.7.4, 3.8.6.1; RFC 5961 3.2 and 5.2; RFC 7323 2.2 | 19 tests in `src/tcp_test.zig` | `zig build test` |
| `std.Io.net`'s address parser | 200,000 strings, same answer | `zig build test` |
| Two Linux network stacks with `zfw run` between them | 24 checks, among them 60,000 spoofed SYNs | `tools/tap_demo.py` |
| Mutation tests | 111 mutations, 111 red | `MUTATIONS.md` |

The oracle works in a network namespace of its own, with the kernel routing between two TUN
devices. Each random rule set is written twice, for zfirewall and for nftables, and NFLOG says
what the kernel decided and by which rule. The comparison covers the verdict and, where both
name one, the rule. The last live run, seeds 901 to 906 on Linux 6.1 with nftables 1.0.6, was
1500 cases and 32,489 packets with no mismatch.

```sh
python3 tools/oracle.py --seed 7 --cases 200 /tmp/a.vec     # a Python that has scapy
zig build replay && zig-out/bin/replay /tmp/a.vec
```

`tools/walk.py` was written separately, builds its packets itself, and aims at edges: of overlapping
prefixes and port ranges, of the TCP window, of quotations in ICMP errors, and of rule sets that
change under open connections. It cannot know beforehand which packets this filter refuses on
purpose, so the replay counts them by reason. Where Linux refuses and this filter accepts is a
mismatch, except for a TCP SYN or RST: those are counted too, and explained below. The last live run
was 5200 cases and 189,298 packets: three mismatches, all TCP, all of the last two kinds below.

The packets of `oracle.py` come from scapy 2.8.0 (sha256 of the wheel
`abf855145ee829a42b2eb28983cd6a0a52b12a31d3f861cb7be36791195ed9aa`) and Linux 7.3.10 with
nftables 1.1.7. The RFC texts and their hashes are named in `src/tcp_test.zig`.

Fuzzing: `zig build test` runs 60,000 mutated rule files and twelve mutations of every recorded
packet. Zig's own fuzzer runs with `zig build test -Dllvm "-Dfilter=fuzz: any bytes" --fuzz=200K` (or `any text`); the last
runs were 404,246 rule files and 203,174 packet sequences, without a failure. Another test keeps a
model of what the host has said, sends random traffic between a few hosts, and insists that with
no accept rule only answers come in.

## Stricter than Linux, on purpose

These the kernel lets through and zfirewall drops. The corpus marks each such packet when it is
made, and the replay insists on the drop and its reason.

- A datagram whose first fragment does not arrive first. Linux waits and reassembles.
- TCP segments more than a window old, RSTs outside the window once a FIN has been seen, and a
  RST in answer to a SYN that does not acknowledge it.
- UDP over IPv6 with a zero checksum (RFC 8200 section 8.1).
- IPv6 hop-by-hop options after another header; routing headers with segments left.
- ICMP address mask requests (RFC 6918), and errors that quote fewer than eight
  transport bytes.

- Addresses no packet on a link can have; Linux leaves those to its routing.

## Where Linux refuses and this does not

- A SYN or SYN,ACK on a live connection passes when its sequence number is the connection's own; the
  receiver answers it, and nothing here changes.
- A SYN after a RST is put to the rules, from either side; Linux allows it from the opener alone.
- A RST with exactly the next sequence number ends the connection whatever it acknowledges (RFC 9293
  section 3.10.7.4 looks at the RST first).
- SCTP, DCCP and GRE are judged by address here; Linux reads their headers.
- Linux passes some segments without recording what they acknowledge or offer, so its window can be
  narrower.
- An empty segment one octet past a closed window passes; the receiver refuses it.

Not compared with the kernel, and different: neighbour discovery needs hop limit 255 and code
0; ICMPv4 redirects go to the rules; source quench and information requests are dropped;
a UDP packet longer than its UDP length says is accepted when the shorter part's checksum is
right; timeouts are this library's own.
