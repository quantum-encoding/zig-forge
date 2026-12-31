# Mutation tests

Each mutation of `tools/mutations.txt` breaks one rule in a copy of the source and runs the tests.
One that does not compile is a mistake in the list, not a catch. Reproduce with:

```sh
WORKERS=2 python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR [mutation-id ...]
```

Recorded 26 Dec 2026 with Zig 0.17.0-p2: 181 mutations, 181 red, all on one state of the source. Two of the
newest survived that run, about slots of peers that read slowly or not at all; the test they lacked was added, and
those two and the other three about slots were run again.

What the first runs were for: of the first 50, 11 survived, about `meta version`, the halves of a hybrid, version 1
hashes and a file that is too long. Of those for the exchange 14 survived: blocks and hash requests of any size,
a second connection to itself, a piece that is fetched again from one peer, metadata and unanswered requests, the work that
hash requests cost, addresses that cannot be connected to. Of those for uTP and the encrypted channel, 5: round trips
measured with packets sent twice, resets, data behind the end, acknowledgements, long messages. The code was right in each
place and had no test that could tell; each got one. Of those for the DHT 12: who
gets into its table, what one host may store, what is believed of an answer. Two more, about a torrent without
pieces and very short questions to the DHT, showed code that could not matter, which is gone.

| mutation | file | result | tests red |
|---|---|---|---|
| `leading-zero`: numbers may begin with zeros | `src/bencode.zig` | red | 1: (no end) |
| `minus-zero`: "-0" is a number | `src/bencode.zig` | red | 1: BEP 3's examples |
| `no-digits`: a number without digits is zero | `src/bencode.zig` | red | 1: (no end) |
| `key-order`: keys in any order | `src/bencode.zig` | red | 1: (no end) |
| `key-twice`: a key twice | `src/bencode.zig` | red | 1: only one encoding is accepted |
| `depth-list`: lists of any depth | `src/bencode.zig` | red | 1: (no end) |
| `values`: any number of values | `src/bencode.zig` | red | 1: depth and the number of values are bounded |
| `trailing`: bytes after the value are ignored | `src/bencode.zig` | red | 3: libtorrent's test torrents: what is accepted means the same there; only one encoding is accepted; the answer |
| `string-end`: a string longer than the input is cut | `src/bencode.zig` | red | 1: (no end) |
| `pad-layer`: padding of the leaf layer on every layer | `src/merkle.zig` | red | 5: BEP 52's reference creator: the same bytes out of the same files, and every piece checks; from the hash alone: metadata, then piece layers, from peers; piece layers from elsewhere are taken only if they are right; and 2 more |
| `pad-base`: padding above pieces starts at the leaves | `src/merkle.zig` | red | 6: BEP 52's reference creator: the same bytes out of the same files, and every piece checks; a hybrid known by its version 1 hash is connected to again for its hashes; any messages in any order: nothing wrong is stored, nothing leaks, nothing is stuck; and 3 more |
| `proof-index`: the side a hash is on does not matter | `src/merkle.zig` | red | 1: (no end) |
| `proof-place`: a proof may leave the tree at its side | `src/merkle.zig` | red | 1: uncle hashes prove a place and nothing else |
| `dotdot`: ".." is a name | `src/path.zig` | red | 3: libtorrent's test torrents: what is accepted means the same there; paths that leave the directory, or meet; what cannot become a torrent |
| `slash`: a slash in a name | `src/path.zig` | red | 1: (no end) |
| `control`: control characters in a name | `src/path.zig` | red | 1: paths that leave the directory, or meet |
| `order`: plain byte order for paths | `src/path.zig` | red | 2: BEP 52's reference creator: the same bytes out of the same files, and every piece checks; paths that leave the directory, or meet |
| `version`: any meta version is version 2 | `src/metainfo.zig` | red | 1: (no end) |
| `version-missing`: a file tree without a meta version is ignored | `src/metainfo.zig` | red | 1: (no end) |
| `v1-half`: version 1 files without version 1 hashes are ignored | `src/metainfo.zig` | red | 1: one rule of version 2 broken at a time |
| `piece-power`: any piece length in version 2 | `src/metainfo.zig` | red | 1: (no end) |
| `pieces-length`: too few version 1 hashes | `src/metainfo.zig` | red | 1: (no end) |
| `piece-count`: any number of pieces | `src/metainfo.zig` | red | 1: libtorrent's test torrents: what is accepted means the same there |
| `total`: files beyond any length | `src/metainfo.zig` | red | 1: (no end) |
| `negative`: a negative length is zero | `src/metainfo.zig` | red | 1: (no end) |
| `conflicts`: two files may meet | `src/metainfo.zig` | red | 2: libtorrent's test torrents: what is accepted means the same there; paths that leave the directory, or meet |
| `conflict-below`: a file may be where a directory is | `src/metainfo.zig` | red | 1: (no end) |
| `roots`: one root for files of different lengths | `src/metainfo.zig` | red | 1: libtorrent's test torrents: what is accepted means the same there |
| `zero-root`: a root of zeros | `src/metainfo.zig` | red | 1: libtorrent's test torrents: what is accepted means the same there |
| `siblings`: a file with entries beside it | `src/metainfo.zig` | red | 1: (no end) |
| `hybrid-length`: the halves of a hybrid may differ in length | `src/metainfo.zig` | red | 1: the halves of a hybrid have to agree |
| `hybrid-path`: the halves of a hybrid may differ in names | `src/metainfo.zig` | red | 1: the halves of a hybrid have to agree |
| `hybrid-place`: the halves of a hybrid may differ in alignment | `src/metainfo.zig` | red | 1: (no end) |
| `hybrid-count`: version 2 may have more files | `src/metainfo.zig` | red | 1: the halves of a hybrid have to agree |
| `hybrid-no-padding`: padding of no length | `src/metainfo.zig` | red | 1: the halves of a hybrid have to agree |
| `hybrid-tail`: pieces of nothing but padding | `src/metainfo.zig` | red | 1: the halves of a hybrid have to agree |
| `links`: symbolic links become empty files | `src/metainfo.zig` | red | 1: libtorrent's test torrents: what is accepted means the same there |
| `v2-padding`: padding in a file tree | `src/metainfo.zig` | red | 1: libtorrent's test torrents: what is accepted means the same there |
| `layer-root`: a piece layer is not checked against the root | `src/metainfo.zig` | red | 2: libtorrent's test torrents: what is accepted means the same there; piece layers from elsewhere are taken only if they are right |
| `layer-length`: a piece layer of any length | `src/metainfo.zig` | red | 2: damaged torrents: refused or consistent, whatever memory there is; libtorrent's test torrents: what is accepted means the same there |
| `layer-unknown`: a piece layer that belongs to no file | `src/metainfo.zig` | red | 1: one rule of version 2 broken at a time |
| `check-v1`: a hybrid's version 1 hashes are not looked at | `src/metainfo.zig` | red | 1: the halves of a hybrid have to agree |
| `check-v2`: version 2 hashes are not looked at | `src/metainfo.zig` | red | 5: BEP 52's reference creator: the same bytes out of the same files, and every piece checks; a bad piece from two peers accuses nobody, and comes from one alone the next time; a peer that is slow with a piece it is to deliver alone does not hold it up; and 2 more |
| `check-unknown`: a piece without a known hash is good | `src/metainfo.zig` | red | 1: piece layers from elsewhere are taken only if they are right |
| `tracker-text`: any characters in a tracker's URL | `src/metainfo.zig` | red | 2: magnet links; what cannot become a torrent |
| `magnet-twice`: two version 1 hashes in one link | `src/magnet.zig` | red | 1: magnet links |
| `magnet-multihash`: any kind of multihash | `src/magnet.zig` | red | 1: magnet links |
| `create-short`: a file that became shorter | `src/create.zig` | red | 1: what cannot become a torrent |
| `create-pad`: no padding behind the last file | `src/create.zig` | red | 1: BEP 52's reference creator: the same bytes out of the same files, and every piece checks |
| `store-links`: directories may be symbolic links | `src/store.zig` | red | 1: links in the way are not followed |
| `store-kind`: what is opened may be anything | `src/store.zig` | red | 1: (no end) |
| `store-length`: a file with more behind its end is right | `src/store.zig` | red | 1: pieces copied from one store to another make the same files |
| `store-truncate`: files are emptied when a download goes on | `src/store.zig` | red | 3: a FIFO in the way is not waited for; links in the way are not followed; pieces copied from one store to another make the same files |
| `wire-long`: messages of any length | `src/wire.zig` | red | 1: messages whose length is wrong are refused, and the longest right ones are not |
| `wire-block`: blocks of any length are asked for | `src/wire.zig` | red | 1: messages whose length is wrong are refused, and the longest right ones are not |
| `wire-hashes`: any number of hashes in an answer | `src/wire.zig` | red | 1: messages whose length is wrong are refused, and the longest right ones are not |
| `swarm-self`: a connection to oneself | `src/swarm.zig` | red | 1: a connection to oneself, to another torrent, and a second one |
| `swarm-crossed`: both crossed connections are closed | `src/swarm.zig` | red | 1: two that connect to each other at once keep one connection |
| `swarm-bitfield-length`: a bitfield of any length | `src/swarm.zig` | red | 1: what breaks the protocol ends the connection |
| `swarm-bitfield-spare`: bits behind the last piece | `src/swarm.zig` | red | 1: what breaks the protocol ends the connection |
| `swarm-bitfield-late`: a bitfield at any time | `src/swarm.zig` | red | 1: what breaks the protocol ends the connection |
| `swarm-have`: a piece that does not exist | `src/swarm.zig` | red | 1: what breaks the protocol ends the connection |
| `swarm-unasked`: data nobody asked for is no offence | `src/swarm.zig` | red | 1: what breaks the protocol ends the connection |
| `swarm-check`: pieces are stored unchecked | `src/swarm.zig` | red | 5: a bad piece from two peers accuses nobody, and comes from one alone the next time; a peer that is slow with a piece it is to deliver alone does not hold it up; a peer that sends wrong data is found out and left; and 2 more |
| `swarm-solo`: a bad piece is fetched from several again | `src/swarm.zig` | red | 2: a bad piece from two peers accuses nobody, and comes from one alone the next time; a piece that failed its check is not for a peer that has just come |
| `swarm-culprit`: whoever sent the last block is to blame | `src/swarm.zig` | red | 2: a bad piece from two peers accuses nobody, and comes from one alone the next time; a peer that is slow with a piece it is to deliver alone does not hold it up |
| `swarm-request-end`: requests over the end of a piece | `src/swarm.zig` | red | 1: what breaks the protocol ends the connection |
| `swarm-choked`: choked peers are served | `src/swarm.zig` | red | 2: blocks are served as asked, and only to those whose turn it is; no more are served than there are slots, whatever they say about their interest |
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
| `address-mapped`: a mapped address is another host | `src/address.zig` | red | 2: public addresses are the same ones to the DHT and to http_sentinel; the answer |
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
| `utp-half`: strangers may take all the places | `src/utp.zig` | red | 2: strangers cannot take all the places, nor all the memory; strangers who only begin do not keep others out |
| `utp-syn`: a connection is there before the other side has shown its address | `src/utp.zig` | red | 1: the packets of BEP 29 |
| `utp-end`: data behind the end | `src/utp.zig` | red | 1: the packets of BEP 29 |
| `utp-from`: packets from any address | `src/utp.zig` | red | 4: nobody answers; strangers cannot take all the places, nor all the memory; strangers who only begin do not keep others out; and 1 more |
| `utp-sack`: the mask begins one packet early | `src/utp.zig` | red | 2: loss, reordering, duplicates and a full system: everything arrives once and in order; three that came later: sent again at once, and only what is missing |
| `utp-extension`: extensions longer than the packet | `src/utp.zig` | red | 1: any packets in any order |
| `utp-patience`: a peer without room is given up | `src/utp.zig` | red | 1: a full receiver is waited for |
| `utp-give-up`: silence is waited for without end | `src/utp.zig` | red | 1: nobody answers |
| `utp-guess`: a number near the right one shows an address | `src/utp.zig` | red | 1: the packets of BEP 29 |
| `dht-own-id`: an identity that does not fit the address | `src/dht.zig` | red | 1: BEP 42: identities and addresses |
| `dht-enforce`: any identity gets into the table | `src/dht.zig` | red | 1: answers to a search are checked |
| `dht-verify`: signatures are not checked | `src/dht.zig` | red | 3: BEP 44: signatures and targets; answers to a search are checked; storing items: BEP 44's rules |
| `dht-salt`: the salt is not signed | `src/dht.zig` | red | 1: BEP 44: signatures and targets |
| `dht-from`: an answer from anywhere | `src/dht.zig` | red | 1: the packets of BEP 5 |
| `dht-tid`: an answer to no question | `src/dht.zig` | red | 1: answers to a search are checked |
| `dht-private-node`: outsiders name nodes in this network | `src/dht.zig` | red | 2: nodes of this machine and its network are for those who allow them; what others say is bounded, and not believed |
| `dht-private-peer`: outsiders name peers in this network | `src/dht.zig` | red | 1: answers to a search are checked |
| `dht-found-target`: a plain item that is not the one asked for | `src/dht.zig` | red | 1: answers to a search are checked |
| `dht-found-signed`: an item signed by someone else | `src/dht.zig` | red | 1: answers to a search are checked |
| `dht-found-forged`: an item with a wrong signature is found | `src/dht.zig` | red | 1: answers to a search are checked |
| `dht-found-old`: an older item replaces a newer one that was found | `src/dht.zig` | red | 2: a network: peers and items are found by everyone; answers to a search are checked |
| `dht-token`: any token is right | `src/dht.zig` | red | 1: the packets of BEP 5 |
| `dht-token-old`: a token is right for one period only | `src/dht.zig` | red | 1: a network: peers and items are found by everyone |
| `dht-secret`: tokens are right for ever | `src/dht.zig` | red | 1: the packets of BEP 5 |
| `dht-put-old`: an older item replaces a newer one | `src/dht.zig` | red | 1: storing items: BEP 44's rules |
| `dht-put-forged`: an item with a wrong signature is kept | `src/dht.zig` | red | 1: storing items: BEP 44's rules |
| `dht-cas`: compare and swap without comparing | `src/dht.zig` | red | 1: storing items: BEP 44's rules |
| `dht-items`: one host fills the store | `src/dht.zig` | red | 1: storing items: BEP 44's rules |
| `dht-torrents`: one host names all the torrents | `src/dht.zig` | red | 2: announcements have limits, for all and for each host; one party has one voice and one share, however many addresses of IPv6 it has |
| `dht-peers`: any number of peers of a torrent | `src/dht.zig` | red | 1: announcements have limits, for all and for each host |
| `dht-peers-host`: one host with any number of ports | `src/dht.zig` | red | 1: announcements have limits, for all and for each host |
| `dht-rate`: answers without end | `src/dht.zig` | red | 1: what others say is bounded, and not believed |
| `dht-read-only`: a read-only node answers | `src/dht.zig` | red | 1: the packets of BEP 5 |
| `dht-ro`: a read-only node is asked whether the question is its own | `src/dht.zig` | red | 1: storing items: BEP 44's rules |
| `dht-queries`: questions that nobody answers stay | `src/dht.zig` | red | 1: who is in the table |
| `dht-again`: the first nodes are asked once | `src/dht.zig` | red | 1: a network: peers and items are found by everyone |
| `dht-reping`: a lost packet excludes a node | `src/dht.zig` | red | 1: who is in the table |
| `dht-vote`: one other node says what this one's address is | `src/dht.zig` | red | 1: what others say is bounded, and not believed |
| `dht-takeover`: an identity can be taken over | `src/dht.zig` | red | 1: who is in the table |
| `dht-host`: one host with many identities | `src/dht.zig` | red | 1: who is in the table |
| `swarm-dht-private`: peers of a private torrent are told of the DHT | `src/swarm.zig` | red | 1: peers are told of the DHT node, and never those of a private torrent |
| `dht-loopback`: the network names nodes on this machine | `src/dht.zig` | red | 1: nodes of this machine and its network are for those who allow them |
| `dht-local`: nodes with private addresses need no permission | `src/dht.zig` | red | 1: nodes of this machine and its network are for those who allow them |
| `dht-room`: long answers to anyone | `src/dht.zig` | red | 2: the packets of BEP 5; whoever may not have asked gets no more than was sent |
| `dht-hold`: nobody is asked whether the question is theirs | `src/dht.zig` | red | 4: a network: peers and items are found by everyone; the packets of BEP 5; two nodes with IPv6; and 1 more |
| `dht-hold-each`: one address fills the room for questions | `src/dht.zig` | red | 1: whoever may not have asked gets no more than was sent |
| `dht-hold-late`: questions are kept for ever | `src/dht.zig` | red | 1: whoever may not have asked gets no more than was sent |
| `dht-each`: long answers without end once an address has answered | `src/dht.zig` | red | 1: whoever may not have asked gets no more than was sent |
| `dht-proof-time`: what an address has proved is good for ever | `src/dht.zig` | red | 1: whoever may not have asked gets no more than was sent |
| `dht-pad`: a read-only node's questions are short | `src/dht.zig` | red | 1: whoever may not have asked gets no more than was sent |
| `address-public`: shared addresses are public | `src/address.zig` | red | 1: public addresses are the same ones to the DHT and to http_sentinel |
| `slot-kept`: a peer that wants nothing keeps its slot | `src/swarm.zig` | red | 3: a host with many connections leaves a slot to another; a peer that reads nothing cannot fill the memory; no more are served than there are slots, whatever they say about their interest |
| `unread-cancel`: requests taken back are answered whether that is read or not | `src/swarm.zig` | red | 1: a peer that reads nothing cannot fill the memory |
| `unread-choke`: interest is answered whether that is read or not | `src/swarm.zig` | red | 1: a peer that reads nothing cannot fill the memory |
| `known-pieces`: pieces are begun whose hash is not known | `src/swarm.zig` | red | 3: a hybrid known by its version 1 hash is connected to again for its hashes; any messages in any order: nothing wrong is stored, nothing leaks, nothing is stuck; from the hash alone: metadata, then piece layers, from peers |
| `hash-rest`: all files are looked through for each message | `src/swarm.zig` | red | 1: small messages are cheap with many pieces or files whose hashes are not known |
| `party-64`: each address of a network is another party | `src/address.zig` | red | 1: one party has one voice and one share, however many addresses of IPv6 it has |
| `party-local`: a local network is one party | `src/address.zig` | red | 1: one party has one voice and one share, however many addresses of IPv6 it has |
| `bidi`: marks that turn Arabic text | `src/path.zig` | red | 1: paths that leave the directory, or meet |
| `utp-half-own`: one host takes all the places of those who only begin | `src/utp.zig` | red | 2: any packets in any order; strangers who only begin do not keep others out |
| `utp-half-full`: the first who begin keep the places | `src/utp.zig` | red | 1: strangers who only begin do not keep others out |
| `utp-half-newest`: the newest of those who only begin goes | `src/utp.zig` | red | 1: strangers who only begin do not keep others out |
| `sizes-list`: lists grow a little at a time | `src/bencode.zig` | red | 1: what is read takes no more memory than it needs |
| `stall-kept`: who reads nothing keeps its slot until the next round | `src/swarm.zig` | red | 1: who does not read what it asked for gives its slot to one who does |
| `stall-round`: who reads nothing is chosen again | `src/swarm.zig` | red | 1: a slot is lost by not reading, not by reading slowly, and comes back with reading |
| `stall-moved`: who reads slowly is taken for one who does not read | `src/swarm.zig` | red | 1: a slot is lost by not reading, not by reading slowly, and comes back with reading |
| `slot-host`: how many slots a host has does not matter | `src/swarm.zig` | red | 1: a host with many connections leaves a slot to another |
| `pex-local`: a peer from outside may name private addresses | `src/swarm.zig` | red | 1: a peer from outside names no address of our own network |
