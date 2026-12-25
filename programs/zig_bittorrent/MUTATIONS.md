# Mutation tests

Each mutation of `tools/mutations.txt` breaks one rule in a copy of the source and runs the tests.
One that does not compile is a mistake in the list, not a catch. Reproduce with:

```sh
WORKERS=2 python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR [mutation-id ...]
```

Recorded 25 Dec 2026 with Zig 0.17.0-p2: 123 mutations, 123 red. They were run in groups as the parts were
written, not all at once on the last source; a mutation whose rule or test changed was run again.

What the first runs were for: of the first 50, 11 survived, about `meta version`, the halves of a hybrid, version 1
hashes and a file that is too long. Of those for the exchange 14 survived: blocks and hash requests of any size,
a second connection to itself, a piece that is fetched again from one peer, metadata and unanswered requests, the work that
hash requests cost, addresses that cannot be connected to. Of those for uTP and the encrypted channel, 5: round trips
measured with packets sent twice, resets, data behind the end, acknowledgements, long messages. The code was right in each
place and had no test that could tell; each got one. One more, about a torrent without pieces, showed code that could not
be reached, which is gone.

| mutation | file | result | tests red |
|---|---|---|---|
| `leading-zero`: numbers may begin with zeros | `src/bencode.zig` | red | 3: BEP 3's examples; libtorrent's test torrents: what is accepted means the same there; only one encoding is accepted |
| `minus-zero`: "-0" is a number | `src/bencode.zig` | red | 1: BEP 3's examples |
| `no-digits`: a number without digits is zero | `src/bencode.zig` | red | 1: only one encoding is accepted |
| `key-order`: keys in any order | `src/bencode.zig` | red | 2: libtorrent's test torrents: what is accepted means the same there; only one encoding is accepted |
| `key-twice`: a key twice | `src/bencode.zig` | red | 1: only one encoding is accepted |
| `depth-list`: lists of any depth | `src/bencode.zig` | red | 1: depth and the number of values are bounded |
| `values`: any number of values | `src/bencode.zig` | red | 1: depth and the number of values are bounded |
| `trailing`: bytes after the value are ignored | `src/bencode.zig` | red | 3: libtorrent's test torrents: what is accepted means the same there; only one encoding is accepted; the answer |
| `string-end`: a string longer than the input is cut | `src/bencode.zig` | red | 1: only one encoding is accepted |
| `pad-layer`: padding of the leaf layer on every layer | `src/merkle.zig` | red | 5: BEP 52's reference creator: the same bytes out of the same files, and every piece checks; from the hash alone: metadata, then piece layers, from peers; piece layers from elsewhere are taken only if they are right; and 2 more |
| `pad-base`: padding above pieces starts at the leaves | `src/merkle.zig` | red | 6: BEP 52's reference creator: the same bytes out of the same files, and every piece checks; a hybrid known by its version 1 hash is connected to again for its hashes; any messages in any order: nothing wrong is stored, nothing leaks, nothing is stuck; and 3 more |
| `proof-index`: the side a hash is on does not matter | `src/merkle.zig` | red | 2: hashes are served that prove themselves, at every layer; uncle hashes prove a place and nothing else |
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
| `hybrid-tail`: pieces of nothing but padding | `src/metainfo.zig` | red | 1: the halves of a hybrid have to agree |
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
| `wire-long`: messages of any length | `src/wire.zig` | red | 1: messages whose length is wrong are refused, and the longest right ones are not |
| `wire-block`: blocks of any length are asked for | `src/wire.zig` | red | 1: (no end) |
| `wire-hashes`: any number of hashes in an answer | `src/wire.zig` | red | 1: messages whose length is wrong are refused, and the longest right ones are not |
| `swarm-self`: a connection to oneself | `src/swarm.zig` | red | 1: a connection to oneself, to another torrent, and a second one |
| `swarm-crossed`: both crossed connections are closed | `src/swarm.zig` | red | 1: two that connect to each other at once keep one connection |
| `swarm-bitfield-length`: a bitfield of any length | `src/swarm.zig` | red | 1: what breaks the protocol ends the connection |
| `swarm-bitfield-spare`: bits behind the last piece | `src/swarm.zig` | red | 1: what breaks the protocol ends the connection |
| `swarm-bitfield-late`: a bitfield at any time | `src/swarm.zig` | red | 1: what breaks the protocol ends the connection |
| `swarm-have`: a piece that does not exist | `src/swarm.zig` | red | 1: what breaks the protocol ends the connection |
| `swarm-unasked`: data nobody asked for is no offence | `src/swarm.zig` | red | 1: what breaks the protocol ends the connection |
| `swarm-check`: pieces are stored unchecked | `src/swarm.zig` | red | 3: a bad piece from two peers accuses nobody, and comes from one alone the next time; a peer that sends wrong data is found out and left; any messages in any order: nothing wrong is stored, nothing leaks, nothing is stuck |
| `swarm-solo`: a bad piece is fetched from several again | `src/swarm.zig` | red | 1: a bad piece from two peers accuses nobody, and comes from one alone the next time |
| `swarm-culprit`: whoever sent the last block is to blame | `src/swarm.zig` | red | 2: a bad piece from two peers accuses nobody, and comes from one alone the next time; a peer that is slow with a piece it is to deliver alone does not hold it up |
| `swarm-request-end`: requests over the end of a piece | `src/swarm.zig` | red | 1: what breaks the protocol ends the connection |
| `swarm-choked`: choked peers are served | `src/swarm.zig` | red | 1: blocks are served as asked, and only to those whose turn it is |
| `swarm-missing`: pieces that are not there are served | `src/swarm.zig` | red | 2: any messages in any order: nothing wrong is stored, nothing leaks, nothing is stuck; what breaks the protocol ends the connection |
| `swarm-refusals`: refusals without end | `src/swarm.zig` | red | 1: a peer that reads nothing cannot fill the memory |
| `swarm-queue`: requests without end | `src/swarm.zig` | red | 1: a peer that reads nothing cannot fill the memory |
| `swarm-hash-queue`: hash requests without end | `src/swarm.zig` | red | 1: a peer that reads nothing cannot fill the memory |
| `swarm-hashes-proof`: hashes are believed | `src/swarm.zig` | red | 1: wrong hashes are not believed |
| `swarm-hashes-unasked`: hashes nobody asked for | `src/swarm.zig` | red | 1: wrong hashes are not believed |
| `swarm-metadata`: metadata is believed | `src/swarm.zig` | red | 1: metadata that is not the hash's is not believed |
| `swarm-metadata-served`: metadata as often as asked | `src/swarm.zig` | red | 1: what costs work is rationed |
| `swarm-private`: peers of a private torrent are passed on | `src/swarm.zig` | red | 1: peers are told about peers, and never those of a private torrent |
| `swarm-pex-often`: peer lists as often as they like | `src/swarm.zig` | red | 1: what breaks the protocol ends the connection |
| `swarm-snub`: requests that are never answered are waited for | `src/swarm.zig` | red | 1: silence, and requests that are not answered |
| `swarm-leaf-work`: leaf hashes without end | `src/swarm.zig` | red | 1: what costs work is rationed |
| `swarm-version`: a version 1 answer to a version 2 question | `src/swarm.zig` | red | 1: a question about version 2 is not answered with version 1 |
| `swarm-upgrade`: a hybrid's hashes are waited for over version 1 | `src/swarm.zig` | red | 1: a hybrid known by its version 1 hash is connected to again for its hashes |
| `swarm-unusable`: metadata that cannot be used is fetched again | `src/swarm.zig` | red | 1: metadata that cannot be used is fetched once |
| `address-port`: port 0 can be connected to | `src/address.zig` | red | 1: the answer |
| `address-group`: many hosts at once can be connected to | `src/address.zig` | red | 1: the answer |
| `address-mapped`: a mapped address is another host | `src/address.zig` | red | 1: the answer |
| `channel-trust`: every key is trusted | `src/channel.zig` | red | 1: a stranger is refused, and does not learn who asked |
| `channel-long`: messages of any length | `src/channel.zig` | red | 1: a message that is too long is not waited for |
| `tracker-local`: any address of this machine and its network | `src/announce.zig` | red | 1: a tracker on this machine or its network is asked only if the user allows it |
| `tracker-allowed`: private addresses are refused to a user who allows them | `src/announce.zig` | red | 1: a tracker on this machine or its network is asked only if the user allows it |
| `swarm-metadata-slow`: as long as metadata comes at all it is waited for | `src/swarm.zig` | red | 1: a peer that is slow with metadata does not hold it up |
| `swarm-metadata-turn`: the slow one is asked for metadata again | `src/swarm.zig` | red | 1: a peer that is slow with metadata does not hold it up |
| `swarm-solo-slow`: a peer keeps a piece it is to deliver alone | `src/swarm.zig` | red | 1: a peer that is slow with a piece it is to deliver alone does not hold it up |
| `swarm-solo-late`: who was late with a piece gets it again | `src/swarm.zig` | red | 1: a peer that is slow with a piece it is to deliver alone does not hold it up |
| `swarm-solo-choke`: a piece given up with a choke is not counted | `src/swarm.zig` | red | 1: a peer that is slow with a piece it is to deliver alone does not hold it up |
| `swarm-solo-new`: a new connection is as good as one that has sent much | `src/swarm.zig` | red | 1: a piece that failed its check is not for a peer that has just come |
| `swarm-three`: three slow peers keep a block | `src/swarm.zig` | red | 1: three peers that are slow with one block do not hold it up |
| `tracker-scheme`: any scheme | `src/tracker.zig` | red | 2: BEP 12: within a tier the one that answers comes first; the next tier is for when all fail; which trackers are asked |
| `tracker-interval`: a tracker is asked as often as it says | `src/tracker.zig` | red | 1: events, intervals and the name a tracker gives |
| `tracker-front`: the order in a tier never changes | `src/tracker.zig` | red | 1: BEP 12: within a tier the one that answers comes first; the next tier is for when all fail |
| `tracker-pause`: no pause when all have failed | `src/tracker.zig` | red | 1: BEP 12: within a tier the one that answers comes first; the next tier is for when all fail |
| `tracker-peers`: any number of peers | `src/tracker.zig` | red | 1: the answer |
| `tracker-event`: an event that came meanwhile is lost | `src/tracker.zig` | red | 1: events, intervals and the name a tracker gives |
| `tracker-reason`: whatever the tracker says is shown | `src/tracker.zig` | red | 1: the answer |
| `tracker-lonely`: asked again at once when nobody is there | `src/tracker.zig` | red | 1: nobody there: asked again sooner, but not at once and not for ever |
| `utp-window`: more is sent than the window allows | `src/utp.zig` | red | 1: a slow path's queue is not filled |
| `utp-delay`: delay does not matter | `src/utp.zig` | red | 1: a slow path's queue is not filled |
| `utp-twice`: the round trip is measured with packets that were sent twice | `src/utp.zig` | red | 1: three that came later: sent again at once, and only what is missing |
| `utp-early`: lost after two that came later | `src/utp.zig` | red | 2: loss, reordering, duplicates and a full system: everything arrives once and in order; three that came later: sent again at once, and only what is missing |
| `utp-again`: sent again for every acknowledgement | `src/utp.zig` | red | 2: loss, reordering, duplicates and a full system: everything arrives once and in order; three that came later: sent again at once, and only what is missing |
| `utp-ack`: any acknowledgement is believed | `src/utp.zig` | red | 1: the packets of BEP 29 |
| `utp-reset`: any reset is believed | `src/utp.zig` | red | 1: the packets of BEP 29 |
| `utp-held`: a connection may hold any number of bytes | `src/utp.zig` | red | 1: a full receiver is waited for |
| `utp-held-all`: all connections together may hold any number of bytes | `src/utp.zig` | red | 1: strangers cannot take all the places, nor all the memory |
| `utp-half`: strangers may take all the places | `src/utp.zig` | red | 1: strangers cannot take all the places, nor all the memory |
| `utp-syn`: a connection is there before the other side has shown its address | `src/utp.zig` | red | 1: the packets of BEP 29 |
| `utp-end`: data behind the end | `src/utp.zig` | red | 1: the packets of BEP 29 |
| `utp-from`: packets from any address | `src/utp.zig` | red | 3: nobody answers; strangers cannot take all the places, nor all the memory; the packets of BEP 29 |
| `utp-sack`: the mask begins one packet early | `src/utp.zig` | red | 2: loss, reordering, duplicates and a full system: everything arrives once and in order; three that came later: sent again at once, and only what is missing |
| `utp-extension`: extensions longer than the packet | `src/utp.zig` | red | 1: any packets in any order |
| `utp-patience`: a peer without room is given up | `src/utp.zig` | red | 1: a full receiver is waited for |
| `utp-give-up`: silence is waited for without end | `src/utp.zig` | red | 1: nobody answers |
| `utp-guess`: a number near the right one shows an address | `src/utp.zig` | red | 1: the packets of BEP 29 |
