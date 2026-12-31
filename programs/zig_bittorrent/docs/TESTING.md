# How zig_bittorrent is tested

| What | Source | Used by |
|---|---|---|
| `vectors/reference.ben`: 16 torrents of 8 trees | BEP 52's [reference creator](https://github.com/bittorrent/bittorrent.org/blob/7b7b41f46d57ff1d1cb1e24ed6e9bacfbf958c06/beps/bep_0052_torrent_creator.py) (public domain), sha256 `d28ede84d078ad214558f23d2381efbc1465bd3c9ad175b4839477910ba6546e` | `zig build test`: the same bytes, and every piece checks |
| `vectors/libtorrent.ben`: 102 torrents with libtorrent's verdict, hashes, files and magnet link | [libtorrent's `test/test_torrents`](https://github.com/arvidn/libtorrent/tree/2fabc88df7af980b0d9d508646373cf650eabed2/test/test_torrents) (BSD, `vectors/LICENSE-libtorrent`), archive sha256 `56aa736952c54cd4e63e70d6515e8191da802bba2229fe1580ae575b71b6c36d`; judged by libtorrent 2.1.3 | `zig build test`: what is accepted here means the same there; what only libtorrent accepts is listed with the reason |
| Random trees | the reference creator and libtorrent 2.1.3 | `tools/create_compare.py`: 1277 trees in both formats on 25 Dec 2026, the same bytes |
| Damaged torrents | libtorrent 2.1.3 | `tools/read_compare.py`: 80,000 on 25 Dec 2026, which found three rules missing here; since then none is accepted here and refused there, but for files beyond libtorrent's largest |
| Examples | BEP 3, 5, 9, 29, 42, 44 | `zig build test` |
| Exchanges | libtorrent 2.1.3 | `tools/interop.py`: 62 cases in network namespaces, both directions, every version, torrent files and magnet links, chains of five, peer exchange, a peer that serves damaged data, interruption, encryption, closed groups, trackers (with Debian's opentracker), uTP with and without loss, the DHT with torrents and items in both directions, strangers that send noise, nothing or too many requests |

`zig build attack -Doptimize=ReleaseSafe` makes three programs that attack the library: `attack-cost`
(what one peer's messages cost), `attack-swarm` (strangers around an honest pair) and `attack-udp` (the
DHT node and uTP). Someone other than the author has audited it: [AUDIT.md](../AUDIT.md).

`src/swarm_tests.zig` lets swarms talk to each other through memory with liars, floods, damaged and
disordered messages and failing allocations; there the author's code judges itself.

Speed, measured on 25 Dec 2026 on one machine (e2-standard-4, AMD EPYC 7B12) over loopback between
files in memory: 1 GB in 2.8 s, ReleaseFast, version 2, `zbt get --quiet` from one `zbt seed`.

`tools/make_vectors.py` writes both vector files. Mutation tests: `MUTATIONS.md`.
