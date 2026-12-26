# Mutation tests

Each mutation of `tools/mutations.txt` breaks one rule in a copy of the source and runs the tests.
One that does not compile is a mistake in the list, not a catch. Reproduce with:

```sh
WORKERS=2 python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR [mutation-id ...]
```

Recorded 26 Dec 2026 with Zig 0.17.0-p2 on Linux x86_64, in one run: 57 mutations, 57 red. An earlier run of 53 left
four alive that compiled: a read without a majority, a log not made durable at the start, terms that go back, and
bytes behind a request. A later one left the memory for answers. The tests they lacked were added.

| mutation | file | result | tests red |
|---|---|---|---|
| `vote-disk`: a vote is given and not written | `src/raft.zig` | red | 2: clusters without any order stay right; one vote in a term, on the disk before it is given |
| `vote-twice`: two votes in one term | `src/raft.zig` | red | 3: clusters in a bad world stay right; clusters without any order stay right; one vote in a term, on the disk before it is given |
| `vote-log`: a vote for who knows less | `src/raft.zig` | red | 2: clusters without any order stay right; no vote for a node that knows less |
| `send-first`: messages leave before the disk is done | `src/raft.zig` | red | 2: clusters in a bad world stay right; nothing leaves when the disk fails, and nothing ever after |
| `old-term`: entries of earlier terms are committed by count | `src/raft.zig` | red | 1: an entry of an earlier term is committed only with one of this term |
| `commit-end`: entries are committed that the leader didn't compare | `src/raft.zig` | red | 2: clusters in a bad world stay right; clusters without any order stay right |
| `match-last`: a follower says that it has more than was compared | `src/raft.zig` | red | 1: clusters in a bad world stay right |
| `read-round`: a leader reads without asking whether it still leads | `src/raft.zig` | red | 1: a read waits until a majority still follows |
| `read-start`: a new leader reads before it knows what is committed | `src/raft.zig` | red | 1: clusters in a bad world stay right |
| `prev-term`: entries are put behind others than the leader's | `src/raft.zig` | red | 3: clusters in a bad world stay right; clusters without any order stay right; what no member says changes nothing |
| `cut-always`: entries that are there already are written anew | `src/raft.zig` | red | 2: clusters in a bad world stay right; what no member says changes nothing |
| `majority`: half of the nodes is enough | `src/raft.zig` | red | 1: clusters in a bad world stay right |
| `quorum-check`: a leader without followers stays | `src/raft.zig` | red | 1: a leader that no majority answers gives up |
| `step-down`: the vote of an earlier term counts in the next | `src/raft.zig` | red | 2: clusters in a bad world stay right; three nodes, their clients, and one node away |
| `wal-crc`: checksums are not looked at | `src/wal.zig` | red | 2: a log damaged anywhere but in its last batch is not used, and stays as it is; a value that looks like the end of a log |
| `wal-behind`: damage in the middle is taken for the end | `src/wal.zig` | red | 1: a log damaged anywhere but in its last batch is not used, and stays as it is |
| `wal-cut`: what was cut short stays before the next batch | `src/wal.zig` | red | 2: a log cut anywhere gives what was whole, and keeps the rest beside it; clusters in a bad world stay right |
| `wal-opensync`: what is read after a crash is not made durable | `src/wal.zig` | red | 1: what a start reads is made durable before it is used |
| `wal-replace`: entries that replace others are refused | `src/wal.zig` | red | 6: a log cut anywhere gives what was whole, and keeps the rest beside it; a log damaged anywhere but in its last batch is not used, and stays as it is; after a cut the log goes on; and 3 more |
| `dedup`: a request sent again gets no answer | `src/kv.zig` | red | 2: a request sent twice is carried out once; clusters in a bad world stay right |
| `dedup-all`: a request sent again is carried out again | `src/kv.zig` | red | 2: a request sent twice is carried out once; clusters in a bad world stay right |
| `write-term`: another's entry counts as one's own | `src/replica.zig` | red | 1: clusters in a bad world stay right |
| `pass-time`: keys that have ended are shown | `src/replica.zig` | red | 1: clusters in a bad world stay right |
| `time-back`: time goes back with the leader's clock | `src/kv.zig` | red | 1: keys end by the time in the log, which never goes back |
| `prevote-leader`: a leader is replaced although it is heard | `src/raft.zig` | red | 1: who hears a leader doesn't help to replace it |
| `other-leader`: two leaders in one term are followed | `src/raft.zig` | red | 1: what no member says changes nothing |
| `entry-terms`: terms in a log go back | `src/raft.zig` | red | 1: what no member says changes nothing |
| `give-up-committed`: committed entries are replaced | `src/raft.zig` | red | 1: what no member says changes nothing |
| `term-limit`: a term that leaves no next one | `src/raft.zig` | red | 1: what no member says changes nothing |
| `match-known`: a follower has more than the leader | `src/raft.zig` | red | 1: what no member says changes nothing |
| `round-known`: an answer to a question not asked | `src/raft.zig` | red | 1: what no member says changes nothing |
| `log-limit`: a log without a limit | `src/raft.zig` | red | 1: a log has a limit |
| `failed-disk`: after a failed write the node goes on | `src/raft.zig` | red | 1: nothing leaves when the disk fails, and nothing ever after |
| `log-node`: another node's log | `src/wal.zig` | red | 1: a log belongs to one node of one cluster, and to one process |
| `log-members`: a log of another cluster | `src/wal.zig` | red | 1: a log belongs to one node of one cluster, and to one process |
| `log-salt`: a value can look like a batch | `src/wal.zig` | red | 1: a value that looks like the end of a log |
| `log-exists`: a new log over an old one | `src/disk.zig` | red | 1: a log belongs to one node of one cluster, and to one process |
| `log-lock`: two processes write one log | `src/disk.zig` | red | 1: a log belongs to one node of one cluster, and to one process |
| `sessions`: any number of sessions | `src/kv.zig` | red | 1: the session unused for longest is forgotten |
| `key-size`: keys of any size | `src/kv.zig` | red | 1: requests cut or changed anywhere are refused or are others |
| `value-size`: values of any size | `src/kv.zig` | red | 1: requests cut or changed anywhere are refused or are others |
| `request-rest`: bytes behind a request | `src/kv.zig` | red | 1: requests cut or changed anywhere are refused or are others |
| `frame-nonce`: a frame can be sent again | `src/secure.zig` | red | 5: a frame is read once, whole, in order, and only with the key; answers that nobody reads have a limit; clients leave room for the other nodes; and 2 more |
| `frame-direction`: one's own frames can be sent back | `src/secure.zig` | red | 2: a frame is read once, whole, in order, and only with the key; the same bytes as another implementation |
| `frame-length`: frames of any length | `src/secure.zig` | red | 1: a frame is read once, whole, in order, and only with the key |
| `shared-key`: any key will do | `src/secure.zig` | red | 3: a frame is read once, whole, in order, and only with the key; the same bytes as another implementation; three nodes, their clients, and one node away |
| `key-short`: short keys | `src/secure.zig` | red | 1: keys and addresses as people write them |
| `client-key`: clients use the nodes' key | `src/node.zig` | red | 1: three nodes, their clients, and one node away |
| `strangers`: who proves nothing keeps others out | `src/node.zig` | red | 1: strangers fill the port, and a client is served all the same |
| `held`: requests that had to wait are forgotten | `src/node.zig` | red | 1: strangers fill the port, and a client is served all the same |
| `keys-needed`: clients from anywhere without a key | `src/node.zig` | red | 1: without keys only this machine is spoken to |
| `peer-keys-needed`: nodes anywhere without a key | `src/node.zig` | red | 1: without keys only this machine is spoken to |
| `same-key`: clients can pass for nodes | `src/node.zig` | red | 1: without keys only this machine is spoken to |
| `client-room`: clients take the other nodes' places | `src/node.zig` | red | 1: clients leave room for the other nodes |
| `client-idle`: a client at work goes before a silent one | `src/node.zig` | red | 1: clients leave room for the other nodes |
| `answer-memory`: answers of one turn are not counted | `src/node.zig` | red | 1: answers that nobody reads have a limit |
| `stuck`: a dead connection to a peer is kept | `src/node.zig` | red | 1: a peer that takes nothing is called again |
