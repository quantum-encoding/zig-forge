# zig_ipv6

An IPv6 packet core in pure Zig, for hosts: addresses and their text form, header and extension
header parsing with limits, fragment reassembly and fragmenting, and checksums. It does no I/O,
allocates nothing and calls no OS, so a kernel can use it; the caller passes in packets and the
time.

Status: milestone 1 of 3. ICMPv6, neighbour discovery, address autoconfiguration, path MTU, MLD
and address selection (milestone 2) and a TAP demonstration against Linux (milestone 3) are not
here yet.

## What there is

| File | What | Rules from |
|---|---|---|
| `src/address.zig` | `Address`, `Prefix`: parse, canonical text, types, scope, solicited-node, EUI-64 | RFC 4291, 5952, 2464, 5453 |
| `src/checksum.zig` | Internet checksum with the IPv6 pseudo-header | RFC 1071, 8200 8.1 |
| `src/packet.zig` | `Packet.parse` for the fixed header, `walk` for the extension header chain | RFC 8200, 7112, 8504 5.3 |
| `src/reassembly.zig` | `Reassembler(options)` in fixed storage; `Fragmenter` for sending | RFC 8200 4.5, 5722, 6946 |

## Anchors

Run with `zig build test` (26 tests; the Zig is `~/.local/zig-0.17.0-p2/zig`).

| Anchor | Where | Source |
|---|---|---|
| CPython `ipaddress`: 1500 texts, accepted and refused, with bytes, canonical text and types | `vectors/addresses.tsv` | CPython 3.14.10, `tools/gen_vectors.py addresses` |
| scapy: 28 packets and 4 fragmented datagrams | `vectors/packets.tsv` | scapy 2.8.0, `scapy-2.8.0-py3-none-any.whl` sha256 `abf855145ee829a42b2eb28983cd6a0a52b12a31d3f861cb7be36791195ed9aa` (matches PyPI), `tools/gen_vectors.py packets` |
| RFC 5952, 4291, 2464, 1071 examples | `tests/address_test.zig`, `tests/packet_test.zig` | the RFC sections named in each test |

RFC texts read (`https://www.rfc-editor.org/rfc/rfcNNNN.txt`), sha256:

    1071 e10dfd6816447843d47a7f1b990eba756a791a6308fd5b698a6276075a8e4f9b
    4291 4d58dff6b432d5d524bf3a3b7f0337a4177fa65f92ed72f2a92e97b471de48b2
    5952 c75e82c5f53bcec8148820fadf0d65935336ee2031fa6ce10504797ed4c1979d
    8200 371ae3f133d562db5d6385e6def4ca9914c4f831be228ea7779fd28799c2f490

The fuzz tests in the suite are seeded and fixed-length: 100,000 random header chains, 20,000
packets' worth of random fragments against a model. Mutation tests: `MUTATIONS.md`.

## Limits and choices

- `packet.Limits`: 8 extension headers, 512 octets of them, 8 options per header. Padding of more
  than 7 octets, or PadN that is not zero, is refused. All refused in silence (RFC 8504 5.3).
- Reassembly keeps 4 packets of up to 8192 octets, 64 fragments each, by default. When full, the
  oldest unfinished packet is dropped. Overlap voids the packet until its 60 seconds are up. An
  exact duplicate is ignored only if its octets are the same.
- A Fragment header inside a reassembled packet, or a second one in a packet, is refused; RFC 8200
  does not forbid it.
- ESP and AH are handed up as upper-layer protocols, never skipped.
- Not supported: jumbograms (RFC 2675), any routing header type with segments left, zones
  (`%eth0`) in address text.
