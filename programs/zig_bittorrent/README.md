# zig_bittorrent

`zig_bittorrent` reads and writes torrent files (BitTorrent version 1, version 2 and hybrids) and
magnet links, and exchanges the files with peers over TCP and uTP. `zbt` is its command line tool, meant
for moving large files between machines of one's own.

Peers are the ones you name, those that connect, and those that trackers and other peers tell of.
With `--dht` they are looked for in a distributed hash table too. Peers are named by address; only
trackers may have host names.

The library is pure Zig without dependencies. It uses the caller's allocator and has no input or
output, clock or randomness of its own; it compiles for freestanding x86_64 and aarch64. The tool
adds `programs/zig_noise` for encryption and `programs/http_sentinel` for trackers. Built and tested with the forge's patched Zig 0.17.0 only.

```sh
zig build test            # vectors, damaged input, stored files, freestanding check
zig build -Doptimize=ReleaseSafe

zbt create --hybrid --tracker https://tracker.example.com/announce images/
zbt show images.torrent
zbt magnet images.torrent
zbt verify images.torrent /srv    # checks /srv/images

zbt seed -d /srv images.torrent                              # on 10.0.0.1, port 6881
zbt get -d /srv --peer 10.0.0.1:6881 images.torrent          # or its magnet link, in quotes
zbt get -d /srv --peers fleet.txt --listen 0.0.0.0:6881 --stay images.torrent

zbt item put --local-dht --dht-node 10.0.0.1:6881 --key ~/.zbt-key --seq 2 "release 2"    # prints the public key
zbt item get --local-dht --dht-node 10.0.0.1:6881 KEY
```

Encrypted, among machines that know each other's keys:

```sh
zbt key ~/.zbt-key >> trust.txt       # on each machine; then give all of them the whole trust.txt
zbt seed --key ~/.zbt-key --trust trust.txt -d /srv images.torrent
zbt get --key ~/.zbt-key --trust trust.txt -d /srv --peer 10.0.0.1:6881 images.torrent
```

## What it does

| Part | Specification | Notes |
|---|---|---|
| `bencode` | BEP 3 | One encoding for each value: sorted keys, no leading zeros, no trailing bytes. Integers of 64 bits. Depth and number of values are limited. |
| `merkle` | BEP 52 | Roots, piece layers and proofs over 16 KiB blocks, in constant memory. |
| `metainfo` | BEP 3, 12, 27, 47 (padding, executable), 52 | Reading, with every rule that ties the parts of a torrent together. Version 2 piece layers are checked against the files' roots. |
| `create` | BEP 52 | Version 2 (the default), 1 or hybrid. The same files give the same bytes. |
| `magnet` | BEP 9 | `btih` in hexadecimal and base32, `btmh`. |
| `wire` | BEP 3, 6, 10, 52 | The handshake and messages between peers. |
| `swarm` | BEP 3, 6 (without allowed-fast sets), 9, 10, 11, 27, 52 | One torrent and its peers: what to ask whom, whom to serve, metadata and piece hashes from peers, peer exchange. The caller moves the bytes and tells the time. |
| `tracker` | BEP 3, 7, 12, 23 | Announces over HTTP and HTTPS: the URL, the answer in both forms, tiers, when to ask again. No UDP trackers (BEP 15), no scrape. |
| `utp` | BEP 29 | Connections over UDP that give way to other traffic: acknowledgements, resending, the window by delay. No path MTU search: packets have at most 1200 bytes. |
| `dht` | BEP 5, 32 (one address family for each node), 42, 43, 44 | A node: searches, announcements, small stored items. Identities that do not fit their address are not used, except in private networks. |

The tool's own parts: `src/store.zig` keeps a torrent's files below one directory, opens paths one
name at a time and follows no symbolic link. `src/net.zig` is one thread with one poll loop.
`src/channel.zig` is the encrypted connection, `src/announce.zig` one request to a tracker.

## Exchanging

- A piece is stored, announced and served only after its hash has been checked. A piece that fails
  is fetched again from one peer alone; whoever delivers a wrong one alone is left, and its
  address is refused for ten minutes.
- A download is called `NAME.zbt-part` until all of it is there, and is then given its name. It goes
  on where it ended, after all pieces on the disk have been checked again. If NAME exists it is
  checked and never written to.
- `seed` reads and checks everything before it serves anything.
- `--utp` adds uTP on the same port number and tries it first, then TCP and uTP in turn. Without it and
  `--dht` no UDP port is opened.
- The torrent's trackers are asked unless `--no-trackers` or `--closed` is given. They learn this
  machine's address and which torrent it has. Trackers and the places they redirect to must have
  public addresses; `--local-trackers` allows private ones and this machine's own, for torrents
  you trust. Zigix has no second thread for trackers yet, so none are asked there.
- The DHT is off unless `--dht` or `--dht-node` is given, and `--closed` refuses both. There is no
  built-in list of nodes: it knows those given with `--dht-node` and those that peers run. Nodes, and
  peers they name, must have public addresses unless `--local-dht` is given. All the
  nodes that are asked learn this machine's address and which torrent it has. A private torrent is
  neither announced nor looked for there; of a magnet link that is only known once the metadata is
  here, so it is looked for, and announced after that.
- The DHT node sends an address no more bytes than came from it until that address has answered a
  question; the first question is kept meanwhile. After that it sends one address up to 4 KiB of
  longer answers in a second, and all together 64 KiB.
- `item put` stores up to 996 bytes on the eight nearest nodes, which forget it after two hours;
  nothing stores it again. Everyone can read it. With `--key` it is signed (Ed25519, with a key
  derived from the one in the file), and a higher `--seq` replaces it.
- A private torrent (BEP 27) never takes peers from other peers or passes them on, and changes all
  of them when another tracker takes over. With `--closed` no torrent does, and
  only the addresses given can connect.
- With `--key`, every connection is Noise XX (25519, ChaChaPoly, BLAKE2s) with the peer protocol
  inside, and both sides need a key from the other's `--trust` list. This is not BitTorrent's
  own obfuscation, and other programs do not speak it. Without `--key` nothing is encrypted, and
  whoever reaches the port and knows the torrent's hash can fetch it.
- A peer that is slow with metadata, or with a piece that failed its check before, keeps it for half a
  minute if another peer could deliver it, and longer when every peer has been that slow.
- One peer can hold at most a few MiB of memory. Unfinished pieces take up to 64 MiB for each
  torrent, or two pieces if that is more.

- A peer that asks for more than 1 MiB of answers without reading any is left. One that says that it
  wants nothing gives its slot back, and so does one that has read nothing for five seconds. A free
  slot goes to whose host has the fewest.
- In IPv6 all addresses with the same first 64 bits count as one host, for the number of its
  connections and for its share of the DHT node's tables. Of those who only begin a uTP connection the
  oldest makes room for the newest.

Not there: rate limits, choosing files, web seeds, super-seeding, allowed-fast sets, BitTorrent's
obfuscation (MSE). A hybrid known only by its version 1 hash needs a peer that speaks version 2.
While `zbt` checks a disk it does nothing else.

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
| Examples | BEP 3, 5, 9, 29, 42, 44 | `zig build test` |
| Exchanges | libtorrent 2.1.3 | `tools/interop.py`: 62 cases in network namespaces, both directions, every version, torrent files and magnet links, chains of five, peer exchange, a peer that serves damaged data, interruption, encryption, closed groups, trackers (with Debian's opentracker), uTP with and without loss, the DHT with torrents and items in both directions, strangers that send noise, nothing or too many requests |

`zig build attack -Doptimize=ReleaseSafe` makes three programs that attack the library: `attack-cost`
(what one peer's messages cost), `attack-swarm` (strangers around an honest pair) and `attack-udp` (the
DHT node and uTP). Someone other than the author has audited it: [AUDIT.md](AUDIT.md).

`src/swarm_tests.zig` lets swarms talk to each other through memory with liars, floods, damaged and
disordered messages and failing allocations; there the author's code judges itself.

Speed, measured on 25 Dec 2026 on one machine (e2-standard-4, AMD EPYC 7B12) over loopback between
files in memory: 1 GB in 2.8 s, ReleaseFast, version 2, `zbt get --quiet` from one `zbt seed`.

`tools/make_vectors.py` writes both vector files. Mutation tests: `MUTATIONS.md`.
