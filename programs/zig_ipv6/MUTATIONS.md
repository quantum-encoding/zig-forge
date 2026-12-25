# Mutation tests

Each mutation breaks one rule in the source; `tools/mutate.py` applies it to a private copy, runs
the whole suite and records which tests turned red. One that does not compile counts as a failure
of the list, not as caught. The mutations are in `tools/mutations.txt`. Reproduce, from this
directory:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig            # all of them
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig overlap    # by id
```

Recorded 25 Dec 2026, Zig 0.17.0 (patched forge toolchain), Linux x86_64: 176 mutations, 176 red.
The author wrote 131; the 45 called `audit-` came with the audit (`AUDIT.md`). In their first run 16
of those were green, and each got a test in `tests/audit_test.zig`: among them the TCP checksum, the
destination of the frame itself, errors about packets from other addresses, and the MTU a router may
set. One more, a router lifetime of zero handled one `poll` later, changes nothing and was dropped.

| mutation | file | result | tests red |
|---|---|---|---|
| `parse-trailing-colon`: a single trailing ':' is accepted | `src/address.zig` | red | 1: text: CPython ipaddress agrees on every accepted, refused and canonical form |
| `parse-two-gaps`: "::" may appear twice | `src/address.zig` | red | 1: text: CPython ipaddress agrees on every accepted, refused and canonical form |
| `parse-full-gap`: "::" may stand for no group at all | `src/address.zig` | red | 1: text: CPython ipaddress agrees on every accepted, refused and canonical form |
| `parse-v4-zero`: leading zeros in an embedded IPv4 address are accepted | `src/address.zig` | red | 1: text: CPython ipaddress agrees on every accepted, refused and canonical form |
| `format-single-zero`: one zero group is shortened to "::" | `src/address.zig` | red | 2: text: CPython ipaddress agrees on every accepted, refused and canonical form; text: RFC 5952 examples |
| `format-last-run`: the last of equal zero runs is shortened, not the first | `src/address.zig` | red | 2: text: CPython ipaddress agrees on every accepted, refused and canonical form; text: RFC 5952 examples |
| `format-mapped`: IPv4-mapped addresses lose the dotted form | `src/address.zig` | red | 2: text: CPython ipaddress agrees on every accepted, refused and canonical form; text: RFC 5952 examples |
| `link-local-mask`: link-local is fe80::/16, not /10 | `src/address.zig` | red | 1: text: CPython ipaddress agrees on every accepted, refused and canonical form |
| `prefix-bit`: containment is one bit too generous | `src/address.zig` | red | 4: RFC 6724 section 10.1: source address selection; RFC 6724 sections 10.2 to 10.7: destination address selection; linux: the same source address for 403 destinations; and 1 more |
| `eui64-ulbit`: the universal/local bit is not inverted | `src/address.zig` | red | 31: DAD: a defender or another prober makes the address a duplicate; with EUI-64 IPv6 goes off; DAD: probe after a random delay, usable a second later, never before; DAD: solicitations from a real address, or our own probe looped back, are not conflicts; and 28 more |
| `reserved-iid`: the reserved anycast identifiers are allowed | `src/address.zig` | red | 1: reserved interface identifiers: the IANA registry's ranges and their neighbours |
| `checksum-odd`: an odd slice does not carry into the next | `src/checksum.zig` | red | 1: checksum: the RFC 1071 section 3 example, however it is split |
| `checksum-carry`: the end-around carry is folded once | `src/checksum.zig` | red | 1: checksum: the RFC 1071 section 3 example, however it is split |
| `checksum-protocol`: the pseudo-header leaves out the Next Header | `src/checksum.zig` | red | 31: DAD: a defender or another prober makes the address a duplicate; with EUI-64 IPv6 goes off; MLD: an answer to a general query that comes first covers a group query (rule 1); MLD: joining and leaving, twice each, within a second; and 28 more |
| `header-version`: the version is not checked | `src/packet.zig` | red | 2: header: too short, wrong version, payload length past the end; linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `header-padding`: link-layer padding is taken as payload | `src/packet.zig` | red | 2: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments; packets: scapy's headers, chains and checksums read back as scapy built them |
| `hbh-anywhere`: Hop-by-Hop Options are accepted after another header | `src/packet.zig` | red | 3: chain: hop-by-hop options behind a Fragment header are an unrecognized Next Header; chains: hop-by-hop only comes first, routing with segments left is refused, no next header ends; linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `routing-segments`: a Routing header with segments left is skipped | `src/packet.zig` | red | 3: chains: hop-by-hop only comes first, routing with segments left is refused, no next header ends; errors: none about a packet cut before its ICMPv6 type; linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `routing-pointer`: the problem points at the header, not the Routing Type | `src/packet.zig` | red | 2: chains: hop-by-hop only comes first, routing with segments left is refused, no next header ends; linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `option-discard`: action 01 skips the option | `src/packet.zig` | red | 3: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments; options are read in order: the first that stops the packet wins; options: the action bits of an unrecognized option decide (RFC 8200 section 4.2) |
| `option-multicast`: action 11 also answers multicast | `src/packet.zig` | red | 2: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments; options: the action bits of an unrecognized option decide (RFC 8200 section 4.2) |
| `limit-headers`: no limit on the number of headers | `src/packet.zig` | red | 1: limits: header count, header octets, option count, padding |
| `limit-bytes`: no limit on header octets | `src/packet.zig` | red | 1: limits: header count, header octets, option count, padding |
| `limit-options`: one option more than the limit is read | `src/packet.zig` | red | 1: limits: header count, header octets, option count, padding |
| `padn-contents`: PadN may carry data | `src/packet.zig` | red | 1: limits: header count, header octets, option count, padding |
| `header-truncated`: a header may run past the packet | `src/packet.zig` | red | 4: fuzz: mutated traffic never breaks the host, its bounds or its timers; fuzz: walking random and mutated packets terminates in bounds; linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments; and 1 more |
| `nested-fragment`: a Fragment header inside a reassembled packet is followed | `src/packet.zig` | red | 1: nested: a Fragment header inside a reassembled packet is refused |
| `overlap`: overlapping fragments are taken | `src/reassembly.zig` | red | 3: fuzz: random fragments against a plain model of the packet; linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments; overlap voids the packet, fragments still to come included (RFC 5722) |
| `overlap-voids`: an overlap drops only the one fragment | `src/reassembly.zig` | red | 1: overlap voids the packet, fragments still to come included (RFC 5722) |
| `duplicate-content`: a duplicate's octets are not compared | `src/reassembly.zig` | red | 1: overlap voids the packet, fragments still to come included (RFC 5722) |
| `duplicate-end`: a duplicate may change whether it is the last | `src/reassembly.zig` | red | 1: two ends, or data past the end, void the packet |
| `past-end`: fragments beyond the last one are taken | `src/reassembly.zig` | red | 1: two ends, or data past the end, void the packet |
| `last-before-data`: a last fragment may end before data already received | `src/reassembly.zig` | red | 1: two ends, or data past the end, void the packet |
| `fragment-multiple`: a middle fragment may be any length | `src/reassembly.zig` | red | 2: errors: length not a multiple of 8, past 65535, headers missing from the first fragment; linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `fragment-65535`: a packet over 65535 octets is not reported | `src/reassembly.zig` | red | 2: errors: length not a multiple of 8, past 65535, headers missing from the first fragment; linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `first-fragment-chain`: a first fragment may lack its headers | `src/reassembly.zig` | red | 2: errors: length not a multiple of 8, past 65535, headers missing from the first fragment; linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `reassembly-size`: data one block past the buffer is taken | `src/reassembly.zig` | red | 1: bounds: slots, fragments and size are capped, and the oldest packet gives way |
| `reassembly-timer`: every fragment restarts the timer | `src/reassembly.zig` | red | 1: timeout: 60 seconds after the first arrival, reported with the first fragment only |
| `reassembly-late`: a late fragment still joins an expired packet | `src/reassembly.zig` | red | 1: timeout: 60 seconds after the first arrival, reported with the first fragment only |
| `reassembly-next`: the Next Header octet is not restored | `src/reassembly.zig` | red | 2: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments; reassembly: scapy's fragments give scapy's packet, in any order and with duplicates |
| `timeout-report`: an expiry is reported without the first fragment | `src/reassembly.zig` | red | 1: timeout: 60 seconds after the first arrival, reported with the first fragment only |
| `fragment-id`: fragments of different packets are mixed | `src/reassembly.zig` | red | 3: bounds: slots, fragments and size are capped, and the oldest packet gives way; fuzz: random fragments against a plain model of the packet; linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `fragmenter-more`: the last fragment has the M flag | `src/reassembly.zig` | red | 2: fragmenting: the same fragments scapy cuts; linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `error-about-error`: errors are answered with errors | `src/icmpv6.zig` | red | 1: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `error-multicast`: errors are sent about multicast packets | `src/icmpv6.zig` | red | 1: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `error-link-multicast`: a unicast packet in a group frame is answered | `src/icmpv6.zig` | red | 1: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `error-size`: an error may be longer than the minimum MTU | `src/icmpv6.zig` | red | 1: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `error-rate`: errors are not rate limited | `src/icmpv6.zig` | red | 2: errors: at most ten in a burst, then ten a second (RFC 4443 section 2.4 (f)); errors: how many come in a burst differs from one time to the next |
| `nd-hop-limit`: forwarded messages are accepted | `src/nd.zig` | red | 6: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments; redirects: to a better router or the destination itself, from the current router only; validity: advertisements (section 7.1.2); and 3 more |
| `nd-code`: a non-zero code is accepted | `src/nd.zig` | red | 5: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments; validity: advertisements (section 7.1.2); validity: redirects (section 8.1); and 2 more |
| `nd-fragmented`: fragmented messages are accepted (RFC 6980) | `src/nd.zig` | red | 5: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments; validity: advertisements (section 7.1.2); validity: redirects (section 8.1); and 2 more |
| `nd-option-zero`: an option of length 0 ends the list instead of voiding the message | `src/nd.zig` | red | 5: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments; validity: advertisements (section 7.1.2); validity: redirects (section 8.1); and 2 more |
| `nd-lladdr-length`: a link-layer address option of any length is taken | `src/nd.zig` | red | 1: validity: solicitations (section 7.1.1) |
| `ns-target-multicast`: a solicitation for a multicast target is accepted | `src/nd.zig` | red | 1: validity: solicitations (section 7.1.1) |
| `ns-unspecified`: a DAD probe may go to any group and carry an address | `src/nd.zig` | red | 2: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments; validity: solicitations (section 7.1.1) |
| `na-solicited-multicast`: a multicast advertisement may claim to be solicited | `src/nd.zig` | red | 1: validity: advertisements (section 7.1.2) |
| `ra-source`: routers may advertise from any address | `src/nd.zig` | red | 2: RA: hostile values are refused one by one; validity: router advertisements (section 6.1.2) |
| `redirect-source`: redirects from any address are read | `src/nd.zig` | red | 1: validity: redirects (section 8.1) |
| `redirect-target`: a redirect may point at any address | `src/nd.zig` | red | 2: redirects: to a better router or the destination itself, from the current router only; validity: redirects (section 8.1) |
| `redirect-multicast`: a multicast destination may be redirected | `src/nd.zig` | red | 1: validity: redirects (section 8.1) |
| `na-override`: a solicited answer does not set Override | `src/nd.zig` | red | 1: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `nud-override`: an advertisement without Override replaces the address | `src/neighbor.zig` | red | 1: appendix C: known neighbors and advertisements |
| `nud-suspect`: a conflicting claim leaves a neighbor REACHABLE | `src/neighbor.zig` | red | 1: appendix C: known neighbors and advertisements |
| `nud-solicited`: an unsolicited advertisement confirms | `src/neighbor.zig` | red | 1: appendix C: known neighbors and advertisements |
| `nud-learn`: a solicitation with the same address resets the state | `src/neighbor.zig` | red | 1: appendix C: solicitations, advertisements of routers, redirects |
| `nud-confirm`: upper-layer advice completes address resolution | `src/neighbor.zig` | red | 1: appendix C: upper-layer confirmation |
| `nud-count`: one solicitation too many | `src/neighbor.zig` | red | 1: appendix C: timeouts |
| `nud-delay`: probing starts at once | `src/neighbor.zig` | red | 3: appendix C: timeouts; queue: a packet whose neighbor was pushed out of the cache comes back as a failure; unreachability: scapy's unicast probe; then each packet that waited comes back as a failure |
| `nud-expiry`: REACHABLE never lapses | `src/neighbor.zig` | red | 1: appendix C: timeouts |
| `nud-room`: a flood of neighbors pushes out routers | `src/neighbor.zig` | red | 1: a full table drops hosts before routers and unconfirmed before confirmed |
| `router-lost`: a router that became a host stays a router | `src/neighbor.zig` | red | 1: routers: lifetime, zero lifetime, turning into a host |
| `router-list-full`: a full router list lets a new one push out the first | `src/route.zig` | red | 1: routers: with none reachable each gets its turn (section 6.3.6) |
| `router-reachable`: an unreachable router is chosen over a reachable one | `src/route.zig` | red | 2: redirects: to a better router or the destination itself, from the current router only; routers: with none reachable each gets its turn (section 6.3.6) |
| `router-turns`: the same unreachable router is asked again and again | `src/route.zig` | red | 1: routers: with none reachable each gets its turn (section 6.3.6) |
| `pmtu-minimum`: a path MTU under 1280 is believed | `src/route.zig` | red | 1: path MTU: the table itself refuses values under 1280 |
| `pmtu-increase`: a Packet Too Big can raise the path MTU | `src/route.zig` | red | 1: path MTU: down only, not under 1280, for destinations in use, and forgotten after ten minutes |
| `pmtu-age`: a lowered path MTU is kept for ever | `src/route.zig` | red | 1: path MTU: down only, not under 1280, for destinations in use, and forgotten after ten minutes |
| `redirect-kept`: an advertisement undoes a redirect | `src/route.zig` | red | 1: redirects: to a better router or the destination itself, from the current router only |
| `two-hours`: a short lifetime is taken as advertised | `src/addrconf.zig` | red | 1: SLAAC lifetimes: the two-hour rule of RFC 4862 section 5.5.3 (e) |
| `two-hours-left`: under two hours left, the lifetime is raised to two hours | `src/addrconf.zig` | red | 1: SLAAC lifetimes: the two-hour rule of RFC 4862 section 5.5.3 (e) |
| `preferred-over-valid`: preferred may exceed valid | `src/addrconf.zig` | red | 1: RA: hostile values are refused one by one |
| `slaac-length`: a prefix that is not a /64 makes an address | `src/addrconf.zig` | red | 1: RA: hostile values are refused one by one |
| `slaac-link-local`: the link-local prefix is autoconfigured from an advertisement | `src/addrconf.zig` | red | 1: SLAAC: the link-local and multicast prefixes make no address (section 5.5.3 (b)) |
| `dad-answer`: a tentative address is answered for | `src/addrconf.zig` | red | 1: DAD: solicitations from a real address, or our own probe looped back, are not conflicts |
| `dad-nonce`: our own probe coming back is a duplicate | `src/addrconf.zig` | red | 1: DAD: solicitations from a real address, or our own probe looped back, are not conflicts |
| `dad-collision`: another host's probe is ignored | `src/addrconf.zig` | red | 2: DAD: a defender or another prober makes the address a duplicate; with EUI-64 IPv6 goes off; DAD: solicitations from a real address, or our own probe looped back, are not conflicts |
| `dad-disable`: a duplicate hardware address leaves IPv6 on | `src/addrconf.zig` | red | 1: DAD: a defender or another prober makes the address a duplicate; with EUI-64 IPv6 goes off |
| `dad-wait`: the address is assigned as soon as the probe is out | `src/addrconf.zig` | red | 3: DAD: a defender or another prober makes the address a duplicate; with EUI-64 IPv6 goes off; DAD: probe after a random delay, usable a second later, never before; DAD: solicitations from a real address, or our own probe looped back, are not conflicts |
| `temp-preferred`: a temporary address is preferred as long as its prefix | `src/addrconf.zig` | red | 2: temporary addresses: none for a deprecated prefix, a new one when it comes back, none when off; temporary addresses: preferred as source, a day at most, replaced in time, gone after two days |
| `temp-valid`: a temporary address is valid as long as its prefix | `src/addrconf.zig` | red | 1: temporary addresses: preferred as source, a day at most, replaced in time, gone after two days |
| `temp-advance`: the successor comes only when the address is deprecated | `src/addrconf.zig` | red | 3: fuzz: storms of well-formed control messages leave a host that works; temporary addresses: none for a deprecated prefix, a new one when it comes back, none when off; temporary addresses: preferred as source, a day at most, replaced in time, gone after two days |
| `temp-restore`: an address preferred again is never replaced | `src/addrconf.zig` | red | 1: temporary addresses: none for a deprecated prefix, a new one when it comes back, none when off |
| `temp-retries`: colliding temporary addresses are tried for ever | `src/addrconf.zig` | red | 1: temporary addresses: a collision makes another, four tries in all |
| `stable-counter`: the DAD counter does not change a stable identifier | `src/addrconf.zig` | red | 1: DAD: a stable identifier that is taken is replaced, three times at most (RFC 7217 section 6) |
| `mld-robustness`: a change is reported once | `src/mld.zig` | red | 2: MLD: joining and leaving, twice each, within a second; MLDv1: a version 1 querier gets version 1 messages, until it has been gone long enough |
| `mld-float`: the Maximum Response Code is always linear | `src/mld.zig` | red | 1: MLD: queries are answered once, with the right record, inside the maximum delay |
| `mld-rule-1`: a pending general answer does not cover a group query | `src/mld.zig` | red | 1: MLD: an answer to a general query that comes first covers a group query (rule 1) |
| `mld-v1`: version 1 queriers get version 2 reports | `src/mld.zig` | red | 1: MLDv1: a version 1 querier gets version 1 messages, until it has been gone long enough |
| `mld-overheard`: another host's report does not count | `src/mld.zig` | red | 1: MLDv1: a version 1 querier gets version 1 messages, until it has been gone long enough |
| `mld-all-nodes`: ff02::1 is reported | `src/mld.zig` | red | 1: MLD: joining and leaving, twice each, within a second |
| `select-1`: rule 1 is left out | `src/select.zig` | red | 1: RFC 6724 section 10.1: source address selection |
| `select-2`: rule 2 takes the largest scope | `src/select.zig` | red | 2: RFC 6724 section 10.1: source address selection; RFC 6724 sections 10.2 to 10.7: destination address selection |
| `select-3`: rule 3 is left out | `src/select.zig` | red | 1: linux: the same source address for 403 destinations |
| `select-4`: rule 4 is left out | `src/select.zig` | red | 2: RFC 6724 section 10.1: source address selection; RFC 6724 sections 10.2 to 10.7: destination address selection |
| `select-5`: rule 5 is left out | `src/select.zig` | red | 1: rules the examples leave out: 1, 5, 5.5, 7 reversed, 7 for tunnels, 10 |
| `select-5.5`: rule 5.5 is left out | `src/select.zig` | red | 1: rules the examples leave out: 1, 5, 5.5, 7 reversed, 7 for tunnels, 10 |
| `select-6`: rule 6 is left out | `src/select.zig` | red | 3: RFC 6724 section 10.1: source address selection; RFC 6724 sections 10.2 to 10.7: destination address selection; linux: the same source address for 403 destinations |
| `select-8`: rule 8 compares the interface identifier too | `src/select.zig` | red | 1: rules the examples leave out: 1, 5, 5.5, 7 reversed, 7 for tunnels, 10 |
| `select-longest`: the first matching policy counts, not the longest | `src/select.zig` | red | 3: RFC 6724 section 10.1: source address selection; RFC 6724 sections 10.2 to 10.7: destination address selection; linux: the same source address for 403 destinations |
| `select-d2`: destination rule 2 is left out | `src/select.zig` | red | 1: RFC 6724 sections 10.2 to 10.7: destination address selection |
| `select-d6`: destination rule 6 is left out | `src/select.zig` | red | 1: RFC 6724 sections 10.2 to 10.7: destination address selection |
| `select-d8`: destination rule 8 is left out | `src/select.zig` | red | 1: RFC 6724 sections 10.2 to 10.7: destination address selection |
| `host-destination`: packets for other addresses are taken | `src/host.zig` | red | 1: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `host-loopback-source`: ::1 is accepted from the wire | `src/host.zig` | red | 1: receive: a datagram is delivered with its addresses; one from ::1, ourselves or nobody is not |
| `host-dad-listen`: nobody listens during the DAD start delay | `src/host.zig` | red | 1: DAD: a defender or another prober makes the address a duplicate; with EUI-64 IPv6 goes off |
| `host-icmp-checksum`: ICMPv6 checksums are not verified | `src/host.zig` | red | 1: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `host-udp-zero`: UDP without a checksum is delivered | `src/host.zig` | red | 1: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `host-send-zero`: a UDP checksum of zero is sent as zero | `src/host.zig` | red | 1: send: every refusal, and the checksum it fills in |
| `host-hop-limit`: a router may set the hop limit to 1 | `src/host.zig` | red | 3: RA: hostile values are refused one by one; fuzz: mutated traffic never breaks the host, its bounds or its timers; fuzz: storms of well-formed control messages leave a host that works |
| `host-retrans`: a router may set any RetransTimer | `src/host.zig` | red | 1: RA: hostile values are refused one by one |
| `host-link-mtu`: a router may set an MTU under 1280 | `src/host.zig` | red | 3: RA: hostile values are refused one by one; fuzz: mutated traffic never breaks the host, its bounds or its timers; fuzz: storms of well-formed control messages leave a host that works |
| `host-redirect`: anyone may redirect | `src/host.zig` | red | 1: redirects: to a better router or the destination itself, from the current router only |
| `host-rs-stop`: solicitations go on after an advertisement | `src/host.zig` | red | 1: RS: three at most, four seconds apart, and none after an advertisement |
| `host-too-big-stranger`: errors about packets never sent are believed | `src/host.zig` | red | 1: path MTU: down only, not under 1280, for destinations in use, and forgotten after ten minutes |
| `host-mld-alert`: queries without a Router Alert are answered | `src/host.zig` | red | 1: MLD: queries are answered once, with the right record, inside the maximum delay |
| `host-mld-hops`: queries from beyond the link are answered | `src/host.zig` | red | 1: MLD: queries are answered once, with the right record, inside the maximum delay |
| `host-announce`: groups are not reported again from the link-local address | `src/host.zig` | red | 1: linux: coming up sends the same reports, probe and solicitations |
| `host-queue-neighbor`: the queue for one neighbor has no limit of its own | `src/host.zig` | red | 1: queue: eight frames wait per neighbor, the oldest replaced; half the pool for all |
| `host-queue-all`: unreachable neighbors can take the whole pool | `src/host.zig` | red | 1: queue: eight frames wait per neighbor, the oldest replaced; half the pool for all |
| `host-release-expired`: a queued packet is sent from an expired address | `src/host.zig` | red | 1: queue: a packet whose source address expired while it waited is not sent |
| `host-order`: frames leave in slot order, not in the order sent | `src/host.zig` | red | 3: linux: coming up sends the same reports, probe and solicitations; linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments; resolution: scapy's solicitation, the queue, and release in order |
| `audit-room-unknown`: neighbors with no address go no earlier than unconfirmed ones | `src/neighbor.zig` | red | 1: neighbors: those never resolved make way before those with a known address |
| `audit-room-lru`: the most recently used neighbor gives way | `src/neighbor.zig` | red | 1: a full table drops hosts before routers and unconfirmed before confirmed |
| `audit-learn-stale`: a changed address counts as confirmed | `src/neighbor.zig` | red | 1: appendix C: solicitations, advertisements of routers, redirects |
| `audit-na-stale`: an unsolicited new address counts as confirmed | `src/neighbor.zig` | red | 1: appendix C: known neighbors and advertisements |
| `audit-na-create`: an advertisement nobody asked for makes an entry | `src/neighbor.zig` | red | 1: appendix C: known neighbors and advertisements |
| `audit-retrans`: solicitations go out at once, one after the other | `src/neighbor.zig` | red | 7: appendix C: a packet to send; appendix C: timeouts; queue: a packet whose neighbor was pushed out of the cache comes back as a failure; and 4 more |
| `audit-dest-proven`: answers to strangers push out destinations in use | `src/route.zig` | red | 1: destinations: what an entry costs to lose |
| `audit-dest-order`: destinations in use go before those of strangers | `src/route.zig` | red | 1: destinations: what an entry costs to lose |
| `audit-dest-keep`: an answer to a destination in use makes it expendable | `src/route.zig` | red | 1: destinations: what an entry costs to lose |
| `audit-dest-raise`: a destination first seen as a stranger's stays expendable | `src/route.zig` | red | 1: destinations: what an entry costs to lose |
| `audit-pmtu-own`: a path MTU above the link's is used | `src/route.zig` | red | 1: path MTU: never above what the link carries now |
| `audit-limiter-random`: every error costs one token | `src/icmpv6.zig` | red | 1: errors: how many come in a burst differs from one time to the next |
| `audit-limiter-refill`: tokens pile up beyond a burst | `src/icmpv6.zig` | red | 2: errors: at most ten in a burst, then ten a second (RFC 4443 section 2.4 (f)); errors: how many come in a burst differs from one time to the next |
| `audit-error-unseen`: an ICMPv6 packet cut before its type is answered | `src/icmpv6.zig` | red | 1: errors: none about a packet cut before its ICMPv6 type |
| `audit-error-later`: a later fragment of an ICMPv6 packet is answered | `src/icmpv6.zig` | red | 1: errors: who and what gets none (RFC 4443 section 2.4 (e)) |
| `audit-error-unspecified`: errors go to the unspecified address | `src/icmpv6.zig` | red | 1: errors: who and what gets none (RFC 4443 section 2.4 (e)) |
| `audit-skim-two`: a header cut under 8 octets hides what it names | `src/packet.zig` | red | 1: errors: none about a packet cut before its ICMPv6 type |
| `audit-hbh-fragment`: hop-by-hop options may follow a Fragment header | `src/reassembly.zig` | red | 1: chain: hop-by-hop options behind a Fragment header are an unrecognized Next Header |
| `audit-ecn-mark`: a congestion mark on a later fragment is lost | `src/reassembly.zig` | red | 1: reassembly: a congestion mark on any fragment marks the packet (RFC 3168 section 5.3) |
| `audit-ecn-mixed`: contradicting ECN marks are taken | `src/reassembly.zig` | red | 1: reassembly: a congestion mark on any fragment marks the packet (RFC 3168 section 5.3) |
| `audit-ecn-reset`: ECN marks of an earlier packet stay in the slot | `src/reassembly.zig` | red | 1: reassembly: a congestion mark on any fragment marks the packet (RFC 3168 section 5.3) |
| `audit-slot-headers`: a reused slot remembers the headers of the packet before | `src/reassembly.zig` | red | 1: timeout: 60 seconds after the first arrival, reported with the first fragment only |
| `audit-slot-total`: a reused slot remembers the length of the packet before | `src/reassembly.zig` | red | 5: bounds: slots, fragments and size are capped, and the oldest packet gives way; fuzz: random fragments against a plain model of the packet; linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments; and 2 more |
| `audit-slot-newest`: the newest unfinished packet gives way | `src/reassembly.zig` | red | 1: bounds: slots, fragments and size are capped, and the oldest packet gives way |
| `audit-void-report`: a refused packet is reported as timed out | `src/reassembly.zig` | red | 1: linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments |
| `audit-send-local`: interface-local groups go out on the link | `src/host.zig` | red | 1: send: what never crosses a link is refused |
| `audit-send-reserved`: groups of reserved scope go out on the link | `src/host.zig` | red | 1: send: what never crosses a link is refused |
| `audit-send-mapped`: IPv4-mapped addresses go out on the link | `src/host.zig` | red | 1: send: what never crosses a link is refused |
| `audit-send-tentative`: an own address still being checked is a neighbor | `src/host.zig` | red | 1: neighbors: an address under duplicate detection is not one |
| `audit-ra-own`: this node takes itself for a router | `src/host.zig` | red | 1: RA: one that claims to come from this node is ignored |
| `audit-redirect-own`: a redirect may point at this node | `src/host.zig` | red | 1: fuzz: storms of well-formed control messages leave a host that works |
| `audit-learn-own`: our own address gets a neighbor entry | `src/host.zig` | red | 2: fuzz: storms of well-formed control messages leave a host that works; neighbors: an address under duplicate detection is not one |
| `audit-vain`: a packet whose neighbor made way for others waits for ever | `src/host.zig` | red | 2: queue: a packet whose neighbor was pushed out of the cache comes back as a failure; unreachability: scapy's unicast probe; then each packet that waited comes back as a failure |
| `audit-vain-deadline`: nobody is told that a packet has failed | `src/host.zig` | red | 1: queue: a packet whose neighbor was pushed out of the cache comes back as a failure |
| `audit-echo-unspecified`: a ping from the unspecified address is answered | `src/host.zig` | red | 1: echo: no answer to the unspecified address, nor to a code |
| `audit-echo-code`: an echo request with a code is answered | `src/host.zig` | red | 1: echo: no answer to the unspecified address, nor to a code |
| `audit-error-group`: errors sent to a group are believed | `src/host.zig` | red | 1: errors received: only by unicast, and only about packets from our addresses |
| `audit-report-source`: errors about packets from other addresses are believed | `src/host.zig` | red | 1: errors received: only by unicast, and only about packets from our addresses |
| `audit-ra-mtu-high`: a router may raise the MTU over the configured one | `src/host.zig` | red | 1: RA: the MTU stays under the configured one |
| `audit-ra-reachable`: a router may keep neighbors REACHABLE for weeks | `src/host.zig` | red | 2: RA: hostile values are refused one by one; fuzz: storms of well-formed control messages leave a host that works |
| `audit-solicit-source`: solicitations do not use the address of the packet that asks | `src/host.zig` | red | 1: solicitation: from the address of the packet that asks (RFC 4861 section 7.2.2) |
| `audit-tcp-short`: TCP shorter than its header is delivered | `src/host.zig` | red | 1: receive: TCP needs its header and a right checksum, and any frame our address |
| `audit-tcp-checksum`: TCP checksums are not verified | `src/host.zig` | red | 1: receive: TCP needs its header and a right checksum, and any frame our address |
| `audit-own-datagram`: a datagram from our own address is delivered | `src/host.zig` | red | 1: receive: a datagram is delivered with its addresses; one from ::1, ourselves or nobody is not |
| `audit-wrong-mac`: frames for other link-layer addresses are taken | `src/host.zig` | red | 1: receive: TCP needs its header and a right checksum, and any frame our address |
