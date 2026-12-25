# Mutation tests

Each mutation breaks one rule in a copy of the source and runs the whole suite (`zig build
test`); the table says which tests turned red. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig      # from programs/zfirewall
```

Recorded 25 Dec 2026 with the forge's patched Zig 0.17.0: 55 mutations, 55 red.

What earlier runs changed: `udp6-zero-checksum` and `quoted-short` survived the first recorded
packets, which happened to hold no such packet, so `talk.vec` and `broken.vec` were recorded
again, larger. `ct-evict-out` survived until a test filled the inbound share with established
connections while outbound ones were still unanswered. Four mutants did not compile at first and
were rewritten. A run that times out is not counted as caught.

| mutation | file | result | tests red |
|---|---|---|---|
| `ip-checksum`: a wrong IPv4 header checksum is accepted | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `ip-total-below-header`: a total length shorter than the header is accepted | `src/packet.zig` | red | 1: mutated kernel-corpus packets get a verdict, explain agrees, the table stays whole |
| `ip-source-route`: source routing is accepted | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `l4-checksum-tcp`: a wrong TCP checksum is accepted | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `l4-checksum-pseudo`: the pseudo header leaves out the protocol | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `udp6-zero-checksum`: UDP over IPv6 may omit its checksum | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `udp-length`: a UDP length past the packet's end is accepted | `src/packet.zig` | red | 1: mutated kernel-corpus packets get a verdict, explain agrees, the table stays whole |
| `tcp-flags`: any flag combination is accepted | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `hbh-first`: hop-by-hop options may come later | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `routing-segments`: a routing header with segments left is accepted | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `ah-length`: the AH length is counted like the others | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `fragment-offset-units`: IPv4 fragment offsets are in bytes | `src/packet.zig` | red | 3: Linux nftables gives the same verdict on every recorded packet; fragments: a partial overlap condemns the datagram (RFC 5722); fragments: the first decides, and nothing passes twice |
| `quoted-short`: seven quoted bytes are enough | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `tcp-begin-any`: any segment starts a connection | `src/tcp.zig` | red | 3: Linux nftables gives the same verdict on every recorded packet; new rules: recheck, keep and flush existing connections; timeouts follow the state of the connection |
| `tcp-window-upper`: nothing is too far ahead | `src/tcp.zig` | red | 4: Linux nftables gives the same verdict on every recorded packet; RFC 7323 2.2: windows scale only when both SYNs carry the option; RFC 9293 3.10.7.4: acceptability by segment length and window; and 1 more |
| `tcp-window-lower`: nothing is too old | `src/tcp.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; RFC 9293 3.10.7.4: acceptability by segment length and window |
| `tcp-ack-unsent`: acknowledging unsent data is fine | `src/tcp.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; RFC 5961 5.2: SND.UNA - MAX.SND.WND =< SEG.ACK =< SND.NXT |
| `tcp-ack-old`: acknowledgements may be any age | `src/tcp.zig` | red | 1: RFC 5961 5.2: SND.UNA - MAX.SND.WND =< SEG.ACK =< SND.NXT |
| `tcp-rst-inexact`: a RST anywhere in the window ends the connection | `src/tcp.zig` | red | 1: RFC 5961 3.2: only a RST at exactly RCV.NXT ends the connection |
| `tcp-rst-window`: a RST outside the window passes | `src/tcp.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; RFC 5961 3.2: only a RST at exactly RCV.NXT ends the connection |
| `tcp-rst-syn-sent`: a RST need not acknowledge the SYN | `src/tcp.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; RFC 9293 3.10.7.3: in SYN-SENT a RST counts only if it acknowledges the SYN |
| `tcp-synack-ack`: a SYN,ACK may acknowledge anything | `src/tcp.zig` | red | 2: RFC 9293 figure 8: recovery from old duplicate SYN, seen beside A; a forged answer to a SYN carries no data past the filter |
| `tcp-stale-data`: a stale answer may carry data | `src/tcp.zig` | red | 1: a forged answer to a SYN carries no data past the filter |
| `tcp-scale-one-side`: one side's window scale is enough | `src/tcp.zig` | red | 1: RFC 7323 2.2: windows scale only when both SYNs carry the option |
| `tcp-responder-syn`: the answering side may send a new SYN | `src/tcp.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `tcp-simultaneous-open`: the second SYN,ACK of a simultaneous open is a repeat | `src/tcp.zig` | red | 1: RFC 9293 figure 7: simultaneous connection synchronization |
| `tcp-fin`: a FIN is not noticed | `src/tcp.zig` | red | 4: FIN before the SYN is acknowledged (RFC 9293 3.10.4, CLOSE in SYN-RECEIVED); RFC 9293 figure 12: normal close sequence; RFC 9293 figure 13: simultaneous close sequence; and 1 more |
| `tcp-wrap`: sequence numbers compare without wrapping | `src/tcp.zig` | red | 21: FIN before the SYN is acknowledged (RFC 9293 3.10.4, CLOSE in SYN-RECEIVED); Linux nftables gives the same verdict on every recorded packet; RFC 5961 3.2: only a RST at exactly RCV.NXT ends the connection; and 18 more |
| `tcp-extend`: a fragmented segment ends at its first fragment | `src/tcp.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `ct-inbound-share`: inbound connections may fill the table | `src/conntrack.zig` | red | 4: SYN flood: half-open connections make way, established and outbound ones do not; SYN flood: repeating a SYN does not keep its place; a table full of established connections refuses more, and leaves room to call out; and 1 more |
| `ct-evict-out`: inbound floods evict outbound connections | `src/conntrack.zig` | red | 1: a table full of established connections refuses more, and leaves room to call out |
| `ct-evict-established`: established TCP can be evicted | `src/conntrack.zig` | red | 2: SYN flood: half-open connections make way, established and outbound ones do not; a table full of established connections refuses more, and leaves room to call out |
| `ct-keep-place`: a repeated SYN goes to the back of the queue | `src/conntrack.zig` | red | 1: SYN flood: repeating a SYN does not keep its place |
| `ct-expiry`: expired entries are still found | `src/conntrack.zig` | red | 2: fragments: a partial overlap condemns the datagram (RFC 5722); timeouts follow the state of the connection |
| `ct-udp-replied`: an answered UDP exchange times out like an unanswered one | `src/conntrack.zig` | red | 1: timeouts follow the state of the connection |
| `ct-explain-room`: explain forgets what insertion sweeps away | `src/conntrack.zig` | red | 1: mutated kernel-corpus packets get a verdict, explain agrees, the table stays whole |
| `frag-overlap`: overlapping fragments pass | `src/fragments.zig` | red | 1: fragments: a partial overlap condemns the datagram (RFC 5722) |
| `frag-duplicate`: a repeated fragment passes | `src/fragments.zig` | red | 1: fragments: the first decides, and nothing passes twice |
| `frag-condemned`: an overlap condemns only itself | `src/fragments.zig` | red | 1: fragments: a partial overlap condemns the datagram (RFC 5722) |
| `frag-share`: inbound datagrams may take every slot | `src/fragments.zig` | red | 1: fragments: a header split across fragments, and a full table |
| `frag-first`: later fragments pass before the first | `src/firewall.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; fragments: the first decides, and nothing passes twice |
| `default-in`: the default is to let everything in | `src/table.zig` | red | 6: IPv6 without neighbour discovery is pointed out; a limit per source counts each source, and an IPv6 /64 as one; an empty file denies inbound and allows outbound; and 3 more |
| `commit-valid`: a damaged table is put in force | `src/firewall.zig` | red | 1: a rule set that does not compile leaves the old one in force |
| `recheck`: new rules never apply to old connections | `src/firewall.zig` | red | 1: new rules: recheck, keep and flush existing connections |
| `direction`: a tracked packet may come from either side | `src/firewall.zig` | red | 1: a packet claiming to come from the wrong side |
| `icmp-error-target`: an ICMP error may go to someone else | `src/firewall.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `icmp-reply-unasked`: echo replies nobody asked for reach the rules | `src/firewall.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `limit-refill`: buckets refill twice as fast | `src/limit.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; a limit per source counts each source, and an IPv6 /64 as one |
| `limit-source`: every IPv6 address is its own source | `src/limit.zig` | red | 1: a limit per source counts each source, and an IPv6 /64 as one |
| `limit-idle`: a refused source ages out | `src/limit.zig` | red | 1: a refused source cannot age out of its bucket while it keeps trying |
| `explain-writes`: explain takes a token | `src/firewall.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; explain tells what filter does, rule by rule, and changes nothing |
| `lang-host-bits`: 10.0.0.1/8 is taken for 10.0.0.0/8 | `src/lang.zig` | red | 1: mistakes are found where they are |
| `lang-negation`: ! is read and forgotten | `src/lang.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; every clause lands in the table |
| `lang-leading-zero`: 010.0.0.1 is an address | `src/lang.zig` | red | 2: addresses read the way std.Io.net reads them; mistakes are found where they are |
| `table-prefix`: a /17 matches like a /16 | `src/types.zig` | red | 3: Linux nftables gives the same verdict on every recorded packet; prefix lengths 0 and full width; rules that can never be reached are pointed out |
