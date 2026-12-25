# Mutation tests

Each mutation of `tools/mutations.txt` breaks one rule in a copy of the source and runs the tests.
One that does not compile is a mistake in the list, not a catch. Reproduce with:

```sh
WORKERS=2 python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR [mutation-id ...]
```

Recorded 25 Dec 2026 with Zig 0.17.0-p2: 52 mutations, 52 red. In the first run of 50, 11 survived: two
rules about `meta version`, a file with siblings, four about the halves of a hybrid, a piece layer of no file, version 1
hashes, the kind of multihash, a file that is too long. The code was right in each place and had no test; the tests "one
rule of version 2 broken at a time" and "the halves of a hybrid have to agree" and additions to others came from that.

| mutation | file | result | tests red |
|---|---|---|---|
| `leading-zero`: numbers may begin with zeros | `src/bencode.zig` | red | 3: BEP 3's examples; libtorrent's test torrents: what is accepted means the same there; only one encoding is accepted |
| `minus-zero`: "-0" is a number | `src/bencode.zig` | red | 1: BEP 3's examples |
| `no-digits`: a number without digits is zero | `src/bencode.zig` | red | 1: only one encoding is accepted |
| `key-order`: keys in any order | `src/bencode.zig` | red | 2: libtorrent's test torrents: what is accepted means the same there; only one encoding is accepted |
| `key-twice`: a key twice | `src/bencode.zig` | red | 1: only one encoding is accepted |
| `depth-list`: lists of any depth | `src/bencode.zig` | red | 1: depth and the number of values are bounded |
| `values`: any number of values | `src/bencode.zig` | red | 1: depth and the number of values are bounded |
| `trailing`: bytes after the value are ignored | `src/bencode.zig` | red | 2: libtorrent's test torrents: what is accepted means the same there; only one encoding is accepted |
| `string-end`: a string longer than the input is cut | `src/bencode.zig` | red | 1: only one encoding is accepted |
| `pad-layer`: padding of the leaf layer on every layer | `src/merkle.zig` | red | 3: BEP 52's reference creator: the same bytes out of the same files, and every piece checks; piece layers from elsewhere are taken only if they are right; the accumulator's roots are the definition's |
| `pad-base`: padding above pieces starts at the leaves | `src/merkle.zig` | red | 2: BEP 52's reference creator: the same bytes out of the same files, and every piece checks; piece layers from elsewhere are taken only if they are right |
| `proof-index`: the side a hash is on does not matter | `src/merkle.zig` | red | 1: uncle hashes prove a place and nothing else |
| `proof-place`: a proof may leave the tree at its side | `src/merkle.zig` | red | 1: uncle hashes prove a place and nothing else |
| `dotdot`: ".." is a name | `src/path.zig` | red | 3: libtorrent's test torrents: what is accepted means the same there; paths that leave the directory, or meet; what cannot become a torrent |
| `slash`: a slash in a name | `src/path.zig` | red | 4: damaged torrents: refused or consistent, whatever memory there is; libtorrent's test torrents: what is accepted means the same there; paths that leave the directory, or meet; and 1 more |
| `control`: control characters in a name | `src/path.zig` | red | 1: paths that leave the directory, or meet |
| `order`: plain byte order for paths | `src/path.zig` | red | 2: BEP 52's reference creator: the same bytes out of the same files, and every piece checks; paths that leave the directory, or meet |
| `version`: any meta version is version 2 | `src/metainfo.zig` | red | 1: one rule of version 2 broken at a time |
| `version-missing`: a file tree without a meta version is ignored | `src/metainfo.zig` | red | 1: one rule of version 2 broken at a time |
| `v1-half`: version 1 files without version 1 hashes are ignored | `src/metainfo.zig` | red | 1: one rule of version 2 broken at a time |
| `piece-power`: any piece length in version 2 | `src/metainfo.zig` | red | 2: damaged torrents: refused or consistent, whatever memory there is; libtorrent's test torrents: what is accepted means the same there |
| `pieces-length`: too few version 1 hashes | `src/metainfo.zig` | red | 2: lengths are bounded and add up; libtorrent's test torrents: what is accepted means the same there |
| `piece-count`: any number of pieces | `src/metainfo.zig` | red | 1: libtorrent's test torrents: what is accepted means the same there |
| `total`: files beyond any length | `src/metainfo.zig` | red | 1: lengths are bounded and add up |
| `negative`: a negative length is zero | `src/metainfo.zig` | red | 2: lengths are bounded and add up; libtorrent's test torrents: what is accepted means the same there |
| `conflicts`: two files may meet | `src/metainfo.zig` | red | 2: libtorrent's test torrents: what is accepted means the same there; paths that leave the directory, or meet |
| `conflict-below`: a file may be where a directory is | `src/metainfo.zig` | red | 1: paths that leave the directory, or meet |
| `roots`: one root for files of different lengths | `src/metainfo.zig` | red | 1: libtorrent's test torrents: what is accepted means the same there |
| `zero-root`: a root of zeros | `src/metainfo.zig` | red | 1: libtorrent's test torrents: what is accepted means the same there |
| `siblings`: a file with entries beside it | `src/metainfo.zig` | red | 1: one rule of version 2 broken at a time |
| `hybrid-length`: the halves of a hybrid may differ in length | `src/metainfo.zig` | red | 1: the halves of a hybrid have to agree |
| `hybrid-path`: the halves of a hybrid may differ in names | `src/metainfo.zig` | red | 1: the halves of a hybrid have to agree |
| `hybrid-place`: the halves of a hybrid may differ in alignment | `src/metainfo.zig` | red | 1: the halves of a hybrid have to agree |
| `hybrid-count`: version 2 may have more files | `src/metainfo.zig` | red | 1: the halves of a hybrid have to agree |
| `hybrid-no-padding`: padding of no length | `src/metainfo.zig` | red | 1: the halves of a hybrid have to agree |
| `links`: symbolic links become empty files | `src/metainfo.zig` | red | 1: libtorrent's test torrents: what is accepted means the same there |
| `v2-padding`: padding in a file tree | `src/metainfo.zig` | red | 1: libtorrent's test torrents: what is accepted means the same there |
| `layer-root`: a piece layer is not checked against the root | `src/metainfo.zig` | red | 2: libtorrent's test torrents: what is accepted means the same there; piece layers from elsewhere are taken only if they are right |
| `layer-length`: a piece layer of any length | `src/metainfo.zig` | red | 2: damaged torrents: refused or consistent, whatever memory there is; libtorrent's test torrents: what is accepted means the same there |
| `layer-unknown`: a piece layer that belongs to no file | `src/metainfo.zig` | red | 1: one rule of version 2 broken at a time |
| `check-v1`: a hybrid's version 1 hashes are not looked at | `src/metainfo.zig` | red | 1: the halves of a hybrid have to agree |
| `check-v2`: version 2 hashes are not looked at | `src/metainfo.zig` | red | 1: BEP 52's reference creator: the same bytes out of the same files, and every piece checks |
| `check-unknown`: a piece without a known hash is good | `src/metainfo.zig` | red | 1: piece layers from elsewhere are taken only if they are right |
| `tracker-text`: any characters in a tracker's URL | `src/metainfo.zig` | red | 2: magnet links; what cannot become a torrent |
| `magnet-twice`: two version 1 hashes in one link | `src/magnet.zig` | red | 1: magnet links |
| `magnet-multihash`: any kind of multihash | `src/magnet.zig` | red | 1: magnet links |
| `create-short`: a file that became shorter | `src/create.zig` | red | 1: what cannot become a torrent |
| `create-pad`: no padding behind the last file | `src/create.zig` | red | 1: BEP 52's reference creator: the same bytes out of the same files, and every piece checks |
| `store-links`: directories may be symbolic links | `src/store.zig` | red | 1: links in the way are not followed |
| `store-kind`: what is opened may be anything | `src/store.zig` | red | 1: (no end) |
| `store-length`: a file with more behind its end is right | `src/store.zig` | red | 1: pieces copied from one store to another make the same files |
| `store-truncate`: files are emptied when a download goes on | `src/store.zig` | red | 2: links in the way are not followed; pieces copied from one store to another make the same files |
