# How zig_ipv6 is tested

`zig build test` runs 96 tests and compiles the core for x86_64- and aarch64-freestanding. The Zig
is `~/.local/zig-0.17.0-p2/zig`; 0.16.0 passes them too. Expected values come from outside:

| Anchor | Compared | Where |
|---|---|---|
| Linux 7.3.10, recorded | 94 frames, normal and hostile, given to Linux and to `Host`: the same 47 answers, octet for octet (random fragment identifications masked), and the same 49 silences | `vectors/linux_answers.tsv` |
| Linux 6.1, live | random header chains, options, fragments and neighbor messages, given to Linux and to `Host`; see below | `tools/linux_diff.py` |
| Linux, recorded | the frames sent when an interface comes up (DAD nonce masked) | `vectors/linux_startup.tsv` |
| Linux, recorded | the source address chosen for 403 destinations | `vectors/linux_source.tsv` |
| CPython 3.14.10 `ipaddress` | 1500 address texts, valid and mangled | `vectors/addresses.tsv` |
| scapy 2.8.0 | 28 packets with extension headers, 4 fragmented datagrams both ways, 79 ND, MLD and ICMPv6 frames | `vectors/packets.tsv`, `vectors/messages.tsv` |
| RFC 6724 section 10 | all 9 source and 23 destination examples | `tests/select_test.zig` |
| RFC 4861 appendix C | the state table, row by row | `tests/neighbor_test.zig` |
| RFC 5952, 4291, 2464, 1071 | their examples | `tests/address_test.zig`, `tests/packet_test.zig` |

The recordings are made by `tools/linux_vectors.py`, the scapy and CPython ones by
`tools/gen_vectors.py`. scapy is `scapy-2.8.0-py3-none-any.whl`, sha256
`abf855145ee829a42b2eb28983cd6a0a52b12a31d3f861cb7be36791195ed9aa` (matches PyPI); its output is
data here, none of its code is.

**Live, against Linux:** `tools/demo.py` puts the host on a TAP interface in network namespaces of
its own (no root; the machine's network is not touched) with Linux as neighbor, router, MLD querier
and far host behind a link of MTU 1300. 40 checks, 0 failed on 25 Dec 2026: ping both ways up to
4000 octets, neighbor discovery, SLAAC, UDP echo up to 5000 octets, Port Unreachable both ways, a
real Packet Too Big and Redirect, duplicate detection both ways, bridge snooping, temporary
addresses. Linux sends no Router Advertisements itself, so scapy builds them.

```sh
zig build demo
unshare -Urn --map-root-user <venv with scapy>/bin/python -I tools/demo.py
```

**Random frames, against Linux:** `tools/linux_diff.py` sends the same frames to Linux and to
`Host` and compares the answers octet for octet. 160,000 cases (201,287 frames) on 25 Dec 2026:
55,692 with the same answer, 98,909 with none from either, 5,399 different, every one for a reason
that the tool works out from the frames: those under "Limits and choices", and four habits of
Linux's own (it answers an echo request with a code, takes a UDP length of 0, ignores a Routing
header to a group, and is silent about some faulty fragments).

```sh
zig build answers -Doptimize=safe
sudo unshare -n python3 -I tools/linux_diff.py --seed 1 --cases 20000
```

**Fuzzing:** four seeded tests in the suite (header chains, fragments against a model, mutated
frames into a whole `Host` with its clock jumping, and storms of well-formed control messages after
which the host must still work). Longer runs, 60 times the default (900,000 mutated frames, 1.8
million control messages, 180,000 packets in fragments, 1.2 million chains) with safety checks on,
were clean for three seeds:
`zig build suite -Doptimize=safe -Dtest-filter=fuzz -Dfuzz=60 -Dfuzz-seed=1`.

**Mutations:** 176, all caught; see `MUTATIONS.md`.

RFC texts used, `https://www.rfc-editor.org/rfc/rfcNNNN.txt`, sha256:

    1071 e10dfd6816447843d47a7f1b990eba756a791a6308fd5b698a6276075a8e4f9b
    2464 f9554329ef1f4e093513e5b6f7af00bb5d206710e0c61d08bd578fa5f00aee9a
    4291 4d58dff6b432d5d524bf3a3b7f0337a4177fa65f92ed72f2a92e97b471de48b2
    4443 f20d1de8878e1142000bfeaa3ad1b0540fab7653a395cf7b07e81d2da2f650bf
    4861 1a4309c117d765a7c0edfcb2297fc90c3c09f0fcae255f15e53b20748bcc09fb
    4862 6d3d2af5d2f6c9109b4ebd038ff7a6cec56771bbb0b5d8bd520357e03f097aa2
    5722 c92412b441d6abeb820b97d05536fd61c89904131273d8e08ec25be72e2bbb8f
    5952 c75e82c5f53bcec8148820fadf0d65935336ee2031fa6ce10504797ed4c1979d
    6724 deab574626b2bc886748401617f29a33cf97927f3690dba2fb183d31315741f6
    7217 00c9bbd863d51112268934a456eea2c5d41a8bc9de9d85ee44895ee3965439e0
    8200 371ae3f133d562db5d6385e6def4ca9914c4f831be228ea7779fd28799c2f490
    8201 96c2ea7ac1bf5810f6b817d4ac372a35f68231d2bd0e2675740f1268eb9ac752
    8981 18f61209d7abc7a9aa8f758ca823de10c1c3a24b272c4262064b84dd703c9a01
    9777 ad42a2cc1847291a6aad867ec646594c2626e0709b90ad9bf1d9e72d052ba040
