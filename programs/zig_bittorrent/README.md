# zig_bittorrent

`zig_bittorrent` reads and writes torrent files (BitTorrent version 1, version 2 and hybrids) and
magnet links, and checks stored files against them. `zbt` is its command line tool.

It does not transfer anything yet: there is no peer protocol, tracker client or DHT in it.

The library is pure Zig without dependencies. It uses the caller's allocator and has no input or
output, clock or randomness of its own; it compiles for freestanding x86_64 and aarch64. Built and
tested with the forge's patched Zig 0.17.0 only.

```sh
zig build test            # vectors, damaged input, stored files, freestanding check
zig build -Doptimize=ReleaseSafe

zbt create --hybrid --tracker http://tracker.internal/announce images/
zbt show images.torrent
zbt magnet images.torrent
zbt verify images.torrent /srv    # checks /srv/images
```

## What it does

| Part | Specification | Notes |
|---|---|---|
| `bencode` | BEP 3 | One encoding for each value: sorted keys, no leading zeros, no trailing bytes. Integers of 64 bits. Depth and number of values are limited. |
| `merkle` | BEP 52 | Roots, piece layers and proofs over 16 KiB blocks, in constant memory. |
| `metainfo` | BEP 3, 12, 27, 47 (padding, executable), 52 | Reading, with every rule that ties the parts of a torrent together. Version 2 piece layers are checked against the files' roots. |
| `create` | BEP 52 | Version 2 (the default), 1 or hybrid. The same files give the same bytes. |
| `magnet` | BEP 9 | `btih` in hexadecimal and base32, `btmh`. |

`src/store.zig`, part of the tool, keeps a torrent's files below one directory. It opens paths one
name at a time and follows no symbolic link.

## Stricter than other programs

These are refused, not repaired:

- names with separators, control characters or invisible marks, "." and "..", names that are not
  UTF-8 or longer than 255 bytes, paths longer than 1023 bytes;
- two files with one path, and a file where another needs a directory;
- symbolic links (BEP 47), when reading and when creating;
- dictionaries whose keys are not sorted, and bytes after the torrent;
- hybrids whose halves differ in names, lengths, order, alignment or executable files;
- more than 200,000 files, 4,194,304 pieces, 64 MiB in a piece or 1 PiB in all (`src/limits.zig`).

Good to know:

- A version 2 torrent of a directory with one file in it is a torrent of that file: BEP 52 has no
  way to tell them apart.
- Names that differ only in case stay two files. A file system that ignores case cannot hold both.
- `url-list`, `httpseeds`, `nodes`, `similar` and `collections` are ignored.
- Empty directories, owners, times and permissions other than "executable" are not in a torrent.

## Anchors

| What | Source | Used by |
|---|---|---|
| `vectors/reference.ben`: 16 torrents of 8 trees | BEP 52's [reference creator](https://github.com/bittorrent/bittorrent.org/blob/7b7b41f46d57ff1d1cb1e24ed6e9bacfbf958c06/beps/bep_0052_torrent_creator.py) (public domain), sha256 `d28ede84d078ad214558f23d2381efbc1465bd3c9ad175b4839477910ba6546e` | `zig build test`: the same bytes, and every piece checks |
| `vectors/libtorrent.ben`: 102 torrents with libtorrent's verdict, hashes, files and magnet link | [libtorrent's `test/test_torrents`](https://github.com/arvidn/libtorrent/tree/2fabc88df7af980b0d9d508646373cf650eabed2/test/test_torrents) (BSD, `vectors/LICENSE-libtorrent`), archive sha256 `56aa736952c54cd4e63e70d6515e8191da802bba2229fe1580ae575b71b6c36d`; judged by libtorrent 2.1.3 | `zig build test`: what is accepted here means the same there; what only libtorrent accepts is listed with the reason |
| Random trees | the reference creator and libtorrent 2.1.3 | `tools/create_compare.py`: 1277 trees in both formats on 25 Dec 2026, the same bytes |
| Damaged torrents | libtorrent 2.1.3 | `tools/read_compare.py`: 80,000 on 25 Dec 2026, which found three rules missing here; since then none is accepted here and refused there, but for files beyond libtorrent's largest |
| Examples | BEP 3, BEP 9 | `zig build test` |

`tools/make_vectors.py` writes both vector files. Mutation tests: `MUTATIONS.md`.
