# Audit of zig_bittorrent

26 December 2026, of commit 31c1cfaf, by someone who did not write it. The fixes named here are in
the commits before the one that adds this file. Zig 0.17.0 with the forge's patch, Linux x86_64.

**Verdict: promote, for exactly this:** torrent files and magnet links of versions 1 and 2 and hybrids, read and
written; the exchange with peers (`swarm`), uTP, tracker answers and a DHT node as cores without input or
output; `zbt` among machines of one's own. Not as a client for public swarms: see "What stays".

## What was checked, and how

| | |
|---|---|
| README | the first sentence and the limits against the source |
| Source | all of `src/` read, asking what the writer of a torrent, a peer, a tracker, a DHT node or a stranger at the port can do |
| Cost | `attack-cost`: torrents of 4 million pieces or 200,000 files, documents of up to 12 MiB made to need memory, and the messages that are dearest with them |
| Strangers among peers | `attack-swarm`: 7,433 rounds; an honest seed and an honest peer among up to twelve that say anything, some within all rules. The honest peer always got the torrent, after 52 s of their time at most; nothing wrong was stored, nothing unchecked was read, 8.8 MiB were held at most |
| DHT node | `attack-udp dht`: 78 million questions against a ledger of each address: none that had not answered got more bytes than came from it; 32 million announcements without a token given to that host were refused, none was kept |
| uTP | `attack-udp utp`: 469,000 rounds and 65 GiB between an honest pair over a line that loses, doubles and reorders, with strangers on connections of their own: what arrived is what was sent, and only the loss of seven packets in a row broke a connection, 12 times |
| The author's partners, new seeds | libtorrent 2.1.3. `tools/interop.py`: 62 of 62 exchanges. `tools/read_compare.py`: 723,000 damaged torrents; of those accepted here one was refused there, for the path of a padding file, which is not used here |
| Mutations | the author's 165 and 16 new ones: 181 of 181 red ([MUTATIONS.md](MUTATIONS.md)) |

The attacks ran in ReleaseSafe with 12 GB of memory at most.

## What was fixed

Each has a test, which turns red when the change is undone (`tools/mutations.txt`), except two: the speed of
requests for hashes, which `attack-cost` measures, and the count of connections at the port in `src/net.zig`.

- With a magnet link of version 2, four bytes from a peer cost 15 ms with 4 million pieces and 32 ms with 200,000
  files, in the one thread there is: every message looked at all of them. A request for hashes cost
  0.6 ms. Now 0.13, 0.02 and 0.03 ms.
- A peer that was unchoked and then said that it wanted nothing kept its slot and was not counted, so that
  any number could be served, whatever `upload_slots` said.
- Peers that asked and read nothing kept their slots, and a slot that became free went to whoever asked next.
  Strangers of one host could so keep an honest peer out: here the case `hostile` of `tools/interop.py`
  failed in the first run of all cases, and in 7 of 8 with only the first half of this mended. Now it
  passes in 9 of 9.
- Requests taken back, and interest said and unsaid, were answered without a limit to a peer that read
  nothing: 1 byte of memory for each 2 sent.
- uTP: half-open connections were first come, first served. One host could take all the places and keep
  everybody out who connected later. It has an eighth of them now, and the oldest makes room.
- Metadata of 8 MiB could take 778 MiB when read, now 353 MiB.
- IPv6: whoever has a network of 64 bits could pass for any number of hosts: at the port, in the DHT node's
  tables, and as votes for what this node's address is.
- Names may no longer hold U+061C, which turns text like the marks that were refused before.

## What stays

- A peer that is only idle keeps its connection for as long as it says something every three minutes. 200
  such hosts fill the port. `--closed` or `--key` is for that.
- Who connects first with another's peer id keeps that one out: ids are not secret in BitTorrent.
- Peers name addresses to each other (BEP 11), and `zbt` tries them. 500 are kept. Private ones only count from a peer
  that is in a private network itself, since 31 December 2026.
- A flood of uTP beginnings from made-up addresses, faster than a round trip for 50, still keeps others out.
- One torrent whose storage fails ends the whole `zbt`.
- Names that differ only in case, and marks without a width such as U+00AD, are accepted.
- The first message of a peer with all of 4 million pieces costs some 10 ms, once for each connection.

## What was not checked

- `../zig_noise` and `../http_sentinel`, below `--key` and trackers.
- `tools/create_compare.py` was not run again.
- Platforms other than Linux x86_64; the freestanding build was only compiled.
