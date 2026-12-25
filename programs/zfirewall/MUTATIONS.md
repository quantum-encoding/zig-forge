# Mutation tests

Each mutation breaks one rule in a copy of the source and runs the whole suite (`zig build
test`); the table says which tests turned red. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig      # from programs/zfirewall
```

Recorded 25 Dec 2026 with the forge's patched Zig 0.17.0: 111 mutations, 111 red. The last 57 were
added by the audit.

Of the audit's 57, 25 were green at first and got tests in `src/audit_test.zig` and `src/tcp_test.zig`:
IP options and fragment sizes, the order and number of extension headers, the window scale's cap,
codes and hop limits of ICMPv6, SYN and RST in fragments, the identity and the end of a fragmented
datagram, what an ICMP error may quote and from which side, two rules of the TCP tracker, and the
search for unreachable rules. One mutation of the author's list, `frag-share`, stayed green once
the host's datagrams could take the place of inbound ones; the share it guarded had no effect left
and was removed.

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
| `l4-checksum-pseudo`: the pseudo header leaves out the protocol | `src/packet.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here |
| `udp6-zero-checksum`: UDP over IPv6 may omit its checksum | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `udp-length`: a UDP length past the packet's end is accepted | `src/packet.zig` | red | 2: Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; mutated kernel-corpus packets get a verdict, explain agrees, the table stays whole |
| `tcp-flags`: any flag combination is accepted | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `hbh-first`: hop-by-hop options may come later | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `routing-segments`: a routing header with segments left is accepted | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `ah-length`: the AH length is counted like the others | `src/packet.zig` | red | 2: IPv6: how extension headers may follow each other (RFC 8200 section 4, RFC 4302 section 2.2); Linux nftables gives the same verdict on every recorded packet |
| `fragment-offset-units`: IPv4 fragment offsets are in bytes | `src/packet.zig` | red | 8: IPv4: options and fragment sizes (RFC 791 section 3.1); Linux nftables gives the same verdict on every recorded packet; TCP fragments: no SYN or RST among them, and the end belongs to the connection that began them; and 5 more |
| `quoted-short`: seven quoted bytes are enough | `src/packet.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `tcp-begin-any`: any segment starts a connection | `src/tcp.zig` | red | 4: Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; new rules: recheck, keep and flush existing connections; and 1 more |
| `tcp-window-upper`: nothing is too far ahead | `src/tcp.zig` | red | 6: Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; RFC 7323 2.2: windows scale only when both SYNs carry the option; and 3 more |
| `tcp-window-lower`: nothing is too old | `src/tcp.zig` | red | 3: Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; RFC 9293 3.10.7.4: acceptability by segment length and window |
| `tcp-ack-unsent`: acknowledging unsent data is fine | `src/tcp.zig` | red | 3: Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; RFC 5961 5.2: SND.UNA - MAX.SND.WND =< SEG.ACK =< SND.NXT |
| `tcp-ack-old`: acknowledgements may be any age | `src/tcp.zig` | red | 2: Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; RFC 5961 5.2: SND.UNA - MAX.SND.WND =< SEG.ACK =< SND.NXT |
| `tcp-rst-inexact`: a RST anywhere in the window ends the connection | `src/tcp.zig` | red | 1: RFC 5961 3.2: only a RST at exactly RCV.NXT ends the connection |
| `tcp-rst-window`: a RST outside the window passes | `src/tcp.zig` | red | 3: Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; RFC 5961 3.2: only a RST at exactly RCV.NXT ends the connection |
| `tcp-rst-syn-sent`: a RST need not acknowledge the SYN | `src/tcp.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; RFC 9293 3.10.7.3: in SYN-SENT a RST counts only if it acknowledges the SYN |
| `tcp-synack-ack`: a SYN,ACK may acknowledge anything | `src/tcp.zig` | red | 3: RFC 9293 figure 8: recovery from old duplicate SYN, seen beside A; a forged answer to a SYN carries no data past the filter; after a refused attempt a stale answer has nothing left to clear |
| `tcp-stale-data`: a stale answer may carry data | `src/tcp.zig` | red | 2: a forged answer to a SYN carries no data past the filter; after a refused attempt a stale answer has nothing left to clear |
| `tcp-scale-one-side`: one side's window scale is enough | `src/tcp.zig` | red | 2: Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; RFC 7323 2.2: windows scale only when both SYNs carry the option |
| `tcp-responder-syn`: the answering side may send a new SYN | `src/tcp.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `tcp-simultaneous-open`: the second SYN,ACK of a simultaneous open is a repeat | `src/tcp.zig` | red | 1: RFC 9293 figure 7: simultaneous connection synchronization |
| `tcp-fin`: a FIN is not noticed | `src/tcp.zig` | red | 4: FIN before the SYN is acknowledged (RFC 9293 3.10.4, CLOSE in SYN-RECEIVED); RFC 9293 figure 12: normal close sequence; RFC 9293 figure 13: simultaneous close sequence; and 1 more |
| `tcp-wrap`: sequence numbers compare without wrapping | `src/tcp.zig` | red | 26: FIN before the SYN is acknowledged (RFC 9293 3.10.4, CLOSE in SYN-RECEIVED); Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; and 23 more |
| `tcp-extend`: a fragmented segment ends at its first fragment | `src/tcp.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; a fragmented segment is held to the window once its length is known |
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
| `frag-first`: later fragments pass before the first | `src/firewall.zig` | red | 6: Linux nftables gives the same verdict on every recorded packet; fragments: a full table gives up its oldest inbound datagram; fragments: one end, nothing past it, and one identity (RFC 791, RFC 8200 section 4.5); and 3 more |
| `default-in`: the default is to let everything in | `src/table.zig` | red | 6: IPv6 without neighbour discovery is pointed out; a limit per source counts each source, and an IPv6 /64 as one; an empty file denies inbound and allows outbound; and 3 more |
| `commit-valid`: a damaged table is put in force | `src/firewall.zig` | red | 2: a rule set that does not compile leaves the old one in force; rules: a table left unfinished by an error cannot be switched to |
| `recheck`: new rules never apply to old connections | `src/firewall.zig` | red | 2: an ICMP error comes from beyond, never from the side that sent the quoted packet; new rules: recheck, keep and flush existing connections |
| `direction`: a tracked packet may come from either side | `src/firewall.zig` | red | 1: a packet claiming to come from the wrong side |
| `icmp-error-target`: an ICMP error may go to someone else | `src/firewall.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; fuzz: with nothing let in, only answers come in |
| `icmp-reply-unasked`: echo replies nobody asked for reach the rules | `src/firewall.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `limit-refill`: buckets refill twice as fast | `src/limit.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; a limit per source counts each source, and an IPv6 /64 as one |
| `limit-source`: every IPv6 address is its own source | `src/limit.zig` | red | 1: a limit per source counts each source, and an IPv6 /64 as one |
| `limit-idle`: a refused source ages out | `src/limit.zig` | red | 1: a refused source cannot age out of its bucket while it keeps trying |
| `explain-writes`: explain takes a token | `src/firewall.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; explain tells what filter does, rule by rule, and changes nothing |
| `lang-host-bits`: 10.0.0.1/8 is taken for 10.0.0.0/8 | `src/lang.zig` | red | 1: mistakes are found where they are |
| `lang-negation`: ! is read and forgotten | `src/lang.zig` | red | 4: Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; every clause lands in the table; and 1 more |
| `lang-leading-zero`: 010.0.0.1 is an address | `src/lang.zig` | red | 2: addresses read the way std.Io.net reads them; mistakes are found where they are |
| `table-prefix`: a /17 matches like a /16 | `src/types.zig` | red | 4: Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; prefix lengths 0 and full width; and 1 more |
| `addr-source`: any source address is accepted | `src/packet.zig` | red | 1: addresses that cannot be on a link are refused before any rule |
| `addr6-source`: any IPv6 source or destination is accepted | `src/packet.zig` | red | 1: addresses that cannot be on a link are refused before any rule |
| `addr-loopback`: 127/8 may be on a link | `src/types.zig` | red | 1: addresses that cannot be on a link are refused before any rule |
| `addr6-loopback`: ::1 may be on a link | `src/types.zig` | red | 1: addresses that cannot be on a link are refused before any rule |
| `addr6-mapped`: ::ffff:10.0.0.1 may be on a link | `src/types.zig` | red | 1: addresses that cannot be on a link are refused before any rule |
| `addr-broadcast`: 255.255.255.255 may be a source | `src/types.zig` | red | 1: addresses that cannot be on a link are refused before any rule |
| `addr6-scope`: multicast to scope 1 may be on a link | `src/types.zig` | red | 1: addresses that cannot be on a link are refused before any rule |
| `addr-unspecified`: 0.0.0.0 may be a destination | `src/types.zig` | red | 1: addresses that cannot be on a link are refused before any rule |
| `ip-options-length`: an option may reach past the header | `src/packet.zig` | red | 1: IPv4: options and fragment sizes (RFC 791 section 3.1) |
| `ip-truncated`: an IPv4 packet may be shorter than it says | `src/packet.zig` | red | 3: Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; mutated kernel-corpus packets get a verdict, explain agrees, the table stays whole |
| `frag-units`: a fragment before the last may have any length | `src/packet.zig` | red | 1: IPv4: options and fragment sizes (RFC 791 section 3.1) |
| `frag-ping-of-death`: a datagram may grow past 65535 octets | `src/packet.zig` | red | 1: IPv4: options and fragment sizes (RFC 791 section 3.1) |
| `frag-empty`: a fragment may be empty | `src/packet.zig` | red | 1: IPv4: options and fragment sizes (RFC 791 section 3.1) |
| `ext-count`: nine extension headers are followed | `src/packet.zig` | red | 1: IPv6: how extension headers may follow each other (RFC 8200 section 4, RFC 4302 section 2.2) |
| `ext-two-fragments`: two fragment headers are accepted | `src/packet.zig` | red | 1: IPv6: how extension headers may follow each other (RFC 8200 section 4, RFC 4302 section 2.2) |
| `ext-ah-align`: an AH of any length is accepted over IPv6 | `src/packet.zig` | red | 1: IPv6: how extension headers may follow each other (RFC 8200 section 4, RFC 4302 section 2.2) |
| `frag-split-tcp`: a first fragment may end inside the TCP options | `src/packet.zig` | red | 2: Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here |
| `scale-cap`: a window scale above 14 is used as it is | `src/packet.zig` | red | 1: a window scale above 14 means 14 (RFC 7323 section 2.3) |
| `icmp-cross`: ICMPv4 over IPv6 is read as ICMP | `src/packet.zig` | red | 1: IPv6: how extension headers may follow each other (RFC 8200 section 4, RFC 4302 section 2.2) |
| `quoted-code`: a quoted query may have any code | `src/packet.zig` | red | 1: an ICMP error must quote a query with its one code |
| `quoted-later-fragment`: a quoted later IPv4 fragment is read for ports | `src/packet.zig` | red | 2: Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; what an ICMP error quotes must begin the quoted packet |
| `quoted6-later-fragment`: a quoted later IPv6 fragment is read for ports | `src/packet.zig` | red | 1: what an ICMP error quotes must begin the quoted packet |
| `nd-hop-limit`: neighbour discovery may come from far away | `src/firewall.zig` | red | 1: queries and neighbour discovery have code 0, and discovery comes from this link (RFC 4861) |
| `nd-code`: neighbour discovery may have any code | `src/firewall.zig` | red | 1: queries and neighbour discovery have code 0, and discovery comes from this link (RFC 4861) |
| `nd-fragment`: neighbour discovery may come in a fragment | `src/firewall.zig` | red | 1: neighbour discovery never comes in fragments (RFC 6980) |
| `icmp-code`: a query may have any code | `src/firewall.zig` | red | 2: Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; queries and neighbour discovery have code 0, and discovery comes from this link (RFC 4861) |
| `frag-syn`: a SYN may come in fragments | `src/firewall.zig` | red | 1: TCP fragments: no SYN or RST among them, and the end belongs to the connection that began them |
| `frag-rst`: a RST may come in fragments | `src/firewall.zig` | red | 1: TCP fragments: no SYN or RST among them, and the end belongs to the connection that began them |
| `related-direction`: an ICMP error may come from the side that is quoted | `src/firewall.zig` | red | 1: an ICMP error comes from beyond, never from the side that sent the quoted packet |
| `related-recheck`: an ICMP error about a connection the new rules refuse passes | `src/firewall.zig` | red | 1: an ICMP error comes from beyond, never from the side that sent the quoted packet |
| `same-endpoints`: a packet may come from its own destination | `src/firewall.zig` | red | 1: a packet claiming to come from the wrong side |
| `not-configured`: without rules the empty table decides | `src/firewall.zig` | red | 2: before any rule set, and with an empty one; rules: a table left unfinished by an error cannot be switched to |
| `frag-serial`: the end of a fragmented segment is told to whoever has the slot | `src/firewall.zig` | red | 1: TCP fragments: no SYN or RST among them, and the end belongs to the connection that began them |
| `frag-evict`: a full fragment table refuses | `src/fragments.zig` | red | 3: fragments: a full table gives up its oldest inbound datagram; fragments: a header split across fragments, and more datagrams than slots; fragments: the host's own take the place of inbound ones, never the other way round |
| `frag-evict-order`: the newest datagram gives way | `src/fragments.zig` | red | 2: fragments: a full table gives up its oldest inbound datagram; fragments: the host's own take the place of inbound ones, never the other way round |
| `frag-evict-out`: an inbound datagram takes the place of an outbound one | `src/fragments.zig` | red | 1: fragments: the host's own take the place of inbound ones, never the other way round |
| `frag-two-ends`: a datagram may end twice | `src/fragments.zig` | red | 1: fragments: one end, nothing past it, and one identity (RFC 791, RFC 8200 section 4.5) |
| `frag-end-before`: a datagram may end before octets already seen | `src/fragments.zig` | red | 1: fragments: one end, nothing past it, and one identity (RFC 791, RFC 8200 section 4.5) |
| `frag-past-end`: fragments may lie past the end | `src/fragments.zig` | red | 2: fragments: a partial overlap condemns the datagram (RFC 5722); fragments: one end, nothing past it, and one identity (RFC 791, RFC 8200 section 4.5) |
| `frag-direction`: a fragment of an inbound datagram may go out | `src/fragments.zig` | red | 1: fragments: one end, nothing past it, and one identity (RFC 791, RFC 8200 section 4.5) |
| `frag-protocol`: IPv4 datagrams of two protocols share an identifier | `src/fragments.zig` | red | 1: fragments: one end, nothing past it, and one identity (RFC 791, RFC 8200 section 4.5) |
| `limit-clock`: a clock that steps back wraps | `src/limit.zig` | red | 1: a clock that steps back refills no bucket |
| `commit-complete`: an unfinished table can be put in force | `src/table.zig` | red | 1: rules: a table left unfinished by an error cannot be switched to |
| `lint-budget`: the search for unreachable rules has no end | `src/table.zig` | red | 1: rules: looking for unreachable ones costs a bounded amount of work |
| `lint-negated`: a negated list covers what the list covers | `src/table.zig` | red | 1: rules: a negated list hides only what it matches |
| `lint-limit`: a rate limited rule hides later ones | `src/table.zig` | red | 1: rules that can never be reached are pointed out |
| `match-interface`: a rule for one interface matches all | `src/table.zig` | red | 1: Linux nftables gives the same verdict on every recorded packet |
| `match-direction`: a rule matches both ways | `src/table.zig` | red | 4: Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; fragments: a full table gives up its oldest inbound datagram; and 1 more |
| `port-range-end`: the last port of a range is left out | `src/types.zig` | red | 19: Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; SYN flood: half-open connections make way, established and outbound ones do not; and 16 more |
| `ct-key-protocol`: a UDP packet finds a connection of another protocol | `src/conntrack.zig` | red | 2: connections of two protocols are never the same; fuzz: with nothing let in, only answers come in |
| `ct-timeout-udp`: an unanswered UDP packet is remembered as long as an answered one | `src/conntrack.zig` | red | 1: fragments: a partial overlap condemns the datagram (RFC 5722) |
| `tcp-simultaneous-limit`: a SYN from both sides widens nothing | `src/tcp.zig` | red | 1: simultaneous open: the other side's SYN offers its window at once |
| `tcp-fin-sequence`: a FIN takes no sequence number | `src/tcp.zig` | red | 6: FIN before the SYN is acknowledged (RFC 9293 3.10.4, CLOSE in SYN-RECEIVED); Linux nftables gives the same verdict on every recorded packet; Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; and 3 more |
| `tcp-synack-repeat`: a second SYN,ACK may have another number | `src/tcp.zig` | red | 2: Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here; a repeated SYN,ACK keeps its sequence number |
| `tcp-extend-window`: a fragmented segment may reach past the window | `src/tcp.zig` | red | 1: a fragmented segment is held to the window once its length is known |
| `tcp-stale-closed`: a stale answer passes after the attempt was refused | `src/tcp.zig` | red | 1: after a refused attempt a stale answer has nothing left to clear |
| `frag-start-write`: explain takes a fragment slot | `src/firewall.zig` | red | 7: Linux nftables gives the same verdict on every recorded packet; TCP fragments: no SYN or RST among them, and the end belongs to the connection that began them; fragments: a full table gives up its oldest inbound datagram; and 4 more |
