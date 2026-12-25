# Mutation tests

Each mutation breaks one rule in the source; `tools/mutate.py` applies it to a private copy, runs
the whole suite and records which tests turned red. One that does not compile counts as a failure
of the list, not as caught. The mutations are in `tools/mutations.txt`. Reproduce, from this
directory:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig            # all of them
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig overlap    # by id
```

Recorded 25 Dec 2026, Zig 0.17.0 (patched forge toolchain).

One mutation first survived: `checksum-carry` (folding the carry once). No vector had a sum whose
fold carries again; the RFC 1071 test now has one.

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
| `prefix-bit`: containment is one bit too generous | `src/address.zig` | red | 1: prefixes: RFC 4291 section 2.3 texts, containment at the bit boundary |
| `eui64-ulbit`: the universal/local bit is not inverted | `src/address.zig` | red | 1: derived addresses: RFC 4291 and RFC 2464 examples |
| `reserved-iid`: the reserved anycast identifiers are allowed | `src/address.zig` | red | 1: reserved interface identifiers: the IANA registry's ranges and their neighbours |
| `checksum-odd`: an odd slice does not carry into the next | `src/checksum.zig` | red | 1: checksum: the RFC 1071 section 3 example, however it is split |
| `checksum-carry`: the end-around carry is folded once | `src/checksum.zig` | red | 1: checksum: the RFC 1071 section 3 example, however it is split |
| `checksum-protocol`: the pseudo-header leaves out the Next Header | `src/checksum.zig` | red | 1: packets: scapy's headers, chains and checksums read back as scapy built them |
| `header-version`: the version is not checked | `src/packet.zig` | red | 1: header: too short, wrong version, payload length past the end |
| `header-padding`: link-layer padding is taken as payload | `src/packet.zig` | red | 1: packets: scapy's headers, chains and checksums read back as scapy built them |
| `hbh-anywhere`: Hop-by-Hop Options are accepted after another header | `src/packet.zig` | red | 1: chains: hop-by-hop only comes first, routing with segments left is refused, no next header ends |
| `routing-segments`: a Routing header with segments left is skipped | `src/packet.zig` | red | 1: chains: hop-by-hop only comes first, routing with segments left is refused, no next header ends |
| `routing-pointer`: the problem points at the header, not the Routing Type | `src/packet.zig` | red | 1: chains: hop-by-hop only comes first, routing with segments left is refused, no next header ends |
| `option-discard`: action 01 skips the option | `src/packet.zig` | red | 2: options are read in order: the first that stops the packet wins; options: the action bits of an unrecognized option decide (RFC 8200 section 4.2) |
| `option-multicast`: action 11 also answers multicast | `src/packet.zig` | red | 1: options: the action bits of an unrecognized option decide (RFC 8200 section 4.2) |
| `limit-headers`: no limit on the number of headers | `src/packet.zig` | red | 1: limits: header count, header octets, option count, padding |
| `limit-bytes`: no limit on header octets | `src/packet.zig` | red | 1: limits: header count, header octets, option count, padding |
| `limit-options`: one option more than the limit is read | `src/packet.zig` | red | 1: limits: header count, header octets, option count, padding |
| `padn-contents`: PadN may carry data | `src/packet.zig` | red | 1: limits: header count, header octets, option count, padding |
| `header-truncated`: a header may run past the packet | `src/packet.zig` | red | 2: fuzz: walking random and mutated packets terminates in bounds; truncation: a chain cut at any octet is never delivered as something else |
| `nested-fragment`: a Fragment header inside a reassembled packet is followed | `src/packet.zig` | red | 1: nested: a Fragment header inside a reassembled packet is refused |
| `overlap`: overlapping fragments are taken | `src/reassembly.zig` | red | 2: fuzz: random fragments against a plain model of the packet; overlap voids the packet, fragments still to come included (RFC 5722) |
| `overlap-voids`: an overlap drops only the one fragment | `src/reassembly.zig` | red | 1: overlap voids the packet, fragments still to come included (RFC 5722) |
| `duplicate-content`: a duplicate's octets are not compared | `src/reassembly.zig` | red | 1: overlap voids the packet, fragments still to come included (RFC 5722) |
| `duplicate-end`: a duplicate may change whether it is the last | `src/reassembly.zig` | red | 1: two ends, or data past the end, void the packet |
| `past-end`: fragments beyond the last one are taken | `src/reassembly.zig` | red | 1: two ends, or data past the end, void the packet |
| `last-before-data`: a last fragment may end before data already received | `src/reassembly.zig` | red | 1: two ends, or data past the end, void the packet |
| `fragment-multiple`: a middle fragment may be any length | `src/reassembly.zig` | red | 1: errors: length not a multiple of 8, past 65535, headers missing from the first fragment |
| `fragment-65535`: a packet over 65535 octets is not reported | `src/reassembly.zig` | red | 1: errors: length not a multiple of 8, past 65535, headers missing from the first fragment |
| `first-fragment-chain`: a first fragment may lack its headers | `src/reassembly.zig` | red | 1: errors: length not a multiple of 8, past 65535, headers missing from the first fragment |
| `reassembly-size`: data one block past the buffer is taken | `src/reassembly.zig` | red | 1: bounds: slots, fragments and size are capped, and the oldest packet gives way |
| `reassembly-timer`: every fragment restarts the timer | `src/reassembly.zig` | red | 1: timeout: 60 seconds after the first arrival, reported with the first fragment only |
| `reassembly-late`: a late fragment still joins an expired packet | `src/reassembly.zig` | red | 1: timeout: 60 seconds after the first arrival, reported with the first fragment only |
| `reassembly-next`: the Next Header octet is not restored | `src/reassembly.zig` | red | 1: reassembly: scapy's fragments give scapy's packet, in any order and with duplicates |
| `timeout-report`: an expiry is reported without the first fragment | `src/reassembly.zig` | red | 1: timeout: 60 seconds after the first arrival, reported with the first fragment only |
| `fragment-id`: fragments of different packets are mixed | `src/reassembly.zig` | red | 2: bounds: slots, fragments and size are capped, and the oldest packet gives way; fuzz: random fragments against a plain model of the packet |
| `fragmenter-more`: the last fragment has the M flag | `src/reassembly.zig` | red | 1: fragmenting: the same fragments scapy cuts |

43 mutations, 0 not red
