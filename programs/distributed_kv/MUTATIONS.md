# Mutation tests

Each mutation of `tools/mutations.txt` breaks one rule in a copy of the source and runs the tests.
One that does not compile is a mistake in the list, not a catch. Reproduce with:

```sh
WORKERS=2 python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR [mutation-id ...]
```

Recorded 26 Dec 2026 with Zig 0.17.0-p2 on Linux x86_64: 84 mutations, 84 red. In the full run before, one survived (a copy
that didn't fit stays) and one no longer matched the source (damage in the middle); a test and the line of the list
were mended, and both ran again. Earlier runs had found missing tests in the same way.

| mutation | file | result | tests red |
|---|---|---|---|
| `vote-disk`: a vote is given and not written | `src/raft.zig` | red | 2: clusters without any order stay right; one vote in a term, on the disk before it is given |
| `vote-twice`: two votes in one term | `src/raft.zig` | red | 3: clusters in a bad world stay right; clusters without any order stay right; one vote in a term, on the disk before it is given |
| `vote-log`: a vote for who knows less | `src/raft.zig` | red | 2: clusters without any order stay right; no vote for a node that knows less |
| `send-first`: messages leave before the disk is done | `src/raft.zig` | red | 2: clusters without any order stay right; nothing leaves when the disk fails, and nothing ever after |
| `old-term`: entries of earlier terms are committed by count | `src/raft.zig` | red | 1: an entry of an earlier term is committed only with one of this term |
| `commit-end`: entries are committed that the leader didn't compare | `src/raft.zig` | red | 2: clusters in a bad world stay right; clusters without any order stay right |
| `match-last`: a follower says that it has more than was compared | `src/raft.zig` | red | 2: clusters in a bad world stay right; clusters without any order stay right |
| `read-round`: a leader reads without asking whether it still leads | `src/raft.zig` | red | 1: a read waits until a majority still follows |
| `read-start`: a new leader reads before it knows what is committed | `src/raft.zig` | red | 1: clusters in a bad world stay right |
| `prev-term`: entries are put behind others than the leader's | `src/raft.zig` | red | 3: clusters in a bad world stay right; clusters without any order stay right; what no member says changes nothing |
| `cut-always`: entries that are there already are written anew | `src/raft.zig` | red | 3: clusters in a bad world stay right; clusters without any order stay right; what no member says changes nothing |
| `majority`: half of the nodes is enough | `src/raft.zig` | red | 2: clients leave room for the other nodes; clusters in a bad world stay right |
| `quorum-check`: a leader without followers stays | `src/raft.zig` | red | 1: a leader that no majority answers gives up |
| `step-down`: the vote of an earlier term counts in the next | `src/raft.zig` | red | 2: clusters in a bad world stay right; three nodes, their clients, and one node away |
| `wal-crc`: checksums are not looked at | `src/wal.zig` | red | 2: a log damaged anywhere but in its last batch is not used, and stays as it is; clusters in a bad world stay right |
| `wal-behind`: damage in the middle is taken for the end | `src/wal.zig` | red | 1: a log damaged anywhere but in its last batch is not used, and stays as it is |
| `wal-cut`: what was cut short stays before the next batch | `src/wal.zig` | red | 1: a log cut anywhere gives what was whole, and keeps the rest beside it |
| `wal-opensync`: what is read after a crash is not made durable | `src/wal.zig` | red | 2: a start writes the last batch again, and only then believes it; what a start reads is made durable before it is used |
| `wal-replace`: entries that replace others are refused | `src/wal.zig` | red | 9: a damaged end that can't be kept leaves nothing behind, and the log as it was; a log cut anywhere gives what was whole, and keeps the rest beside it; a log damaged anywhere but in its last batch is not used, and stays as it is; and 6 more |
| `dedup`: a request sent again gets no answer | `src/kv.zig` | red | 2: a request sent twice is carried out once; clusters in a bad world stay right |
| `dedup-all`: a request sent again is carried out again | `src/kv.zig` | red | 3: a request sent twice is carried out once; a write sent again is one entry, and is answered from a full log; clusters in a bad world stay right |
| `write-term`: another's entry counts as one's own | `src/replica.zig` | red | 1: a write whose place another took is not said to be done |
| `pass-time`: keys that have ended are shown | `src/replica.zig` | red | 1: clusters in a bad world stay right |
| `time-back`: time goes back with the leader's clock | `src/kv.zig` | red | 2: clusters in a bad world stay right; keys end by the time in the log, which never goes back |
| `prevote-leader`: a leader is replaced although it is heard | `src/raft.zig` | red | 1: who hears a leader doesn't help to replace it |
| `other-leader`: two leaders in one term are followed | `src/raft.zig` | red | 1: what no member says changes nothing |
| `entry-terms`: terms in a log go back | `src/raft.zig` | red | 1: what no member says changes nothing |
| `give-up-committed`: committed entries are replaced | `src/raft.zig` | red | 1: what no member says changes nothing |
| `term-limit`: a term that leaves no next one | `src/raft.zig` | red | 1: what no member says changes nothing |
| `match-known`: a follower has more than the leader | `src/raft.zig` | red | 1: what no member says changes nothing |
| `round-known`: an answer to a question not asked | `src/raft.zig` | red | 1: what no member says changes nothing |
| `log-limit`: a log without a limit | `src/raft.zig` | red | 2: a log has a limit; a write sent again is one entry, and is answered from a full log |
| `failed-disk`: after a failed write the node goes on | `src/raft.zig` | red | 2: an older copy of a log is refused where it shows; nothing leaves when the disk fails, and nothing ever after |
| `log-node`: another node's log | `src/wal.zig` | red | 1: a log belongs to one node of one cluster, and to one process |
| `log-members`: a log of another cluster | `src/wal.zig` | red | 1: a log belongs to one node of one cluster, and to one process |
| `log-salt`: a value can look like a batch | `src/wal.zig` | red | 1: a value that looks like the end of a log |
| `wal-again`: the last batch is not written again before it is believed | `src/wal.zig` | red | 2: a start writes the last batch again, and only then believes it; clusters in a bad world stay right |
| `wal-header-crc`: what looks like a header is one | `src/wal.zig` | red | 3: a log damaged anywhere but in its last batch is not used, and stays as it is; a start with a torn batch is short, whatever is in the batch; a value that looks like the end of a log |
| `wal-version`: a log of another version is no log | `src/wal.zig` | red | 1: a log belongs to one node of one cluster, and to one process |
| `aside-left`: a copy that didn't fit stays | `src/disk.zig` | red | 1: a damaged end that can't be kept leaves nothing behind, and the log as it was |
| `log-exists`: a new log over an old one | `src/disk.zig` | red | 1: a log belongs to one node of one cluster, and to one process |
| `log-lock`: two processes write one log | `src/disk.zig` | red | 1: a log belongs to one node of one cluster, and to one process |
| `sessions`: any number of sessions | `src/kv.zig` | red | 1: the session unused for longest is forgotten |
| `key-size`: keys of any size | `src/kv.zig` | red | 2: requests cut or changed anywhere are refused or are others; three nodes, their clients, and one node away |
| `value-size`: values of any size | `src/kv.zig` | red | 1: requests cut or changed anywhere are refused or are others |
| `request-rest`: bytes behind a request | `src/kv.zig` | red | 1: requests cut or changed anywhere are refused or are others |
| `frame-nonce`: a frame can be sent again | `src/secure.zig` | red | 7: a client says that a write failed only when it can't have been done; a frame is read once, whole, in order, and only with the key; answers that nobody reads have a limit; and 4 more |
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
| `no-files`: without files left a node asks again without a pause | `src/node.zig` | red | 1: without files left a node waits, and takes callers when there are some |
| `attempt`: each attempt has the time of the first | `src/client.zig` | red | 1: a large value gets through a slow way |
| `lost-match`: a follower that lost its end is believed to have it | `src/raft.zig` | red | 2: a follower that lost the end of its log gets it again; clusters in a bad world stay right |
| `older-log`: an older copy of a log is used | `src/raft.zig` | red | 1: an older copy of a log is refused where it shows |
| `lost-end`: a node that lost the end of its log is taken for one with an older copy | `src/wal.zig` | red | 2: a log cut anywhere gives what was whole, and keeps the rest beside it; wherever a start ends early, the next one knows that the end was lost |
| `lost-end-order`: the damaged end is cut off before anything says so | `src/wal.zig` | red | 1: wherever a start ends early, the next one knows that the end was lost |
| `lost-end-kept`: that the end was lost is forgotten at the next start | `src/wal.zig` | red | 2: after a cut the log goes on; wherever a start ends early, the next one knows that the end was lost |
| `other-list`: nodes with other lists of nodes are spoken to | `src/node.zig` | red | 1: nodes with different lists of nodes don't speak to each other |
| `places`: clients may take the files that other nodes need | `src/node.zig` | red | 1: with few files there are fewer clients, and room for the other nodes |
| `resend`: what is on its way is sent again at each heartbeat | `src/raft.zig` | red | 1: what is on a slow way is not sent again, and is a sign of life |
| `resend-never`: what was lost is never sent again | `src/raft.zig` | red | 2: clusters in a bad world stay right; what is on a slow way is not sent again, and is a sign of life |
| `receiving`: a long message is not a sign of life | `src/raft.zig` | red | 1: who still reads a long message of its leader doesn't stand for election |
| `receiving-leader`: a leader gives up on who is still reading | `src/raft.zig` | red | 1: what is on a slow way is not sent again, and is a sign of life |
| `own-clock`: a leader's clock that jumps is the time | `src/raft.zig` | red | 2: clusters in a bad world stay right; one clock that jumps doesn't move the time |
| `late-clock`: the latest clock is the time | `src/raft.zig` | red | 2: clusters in a bad world stay right; one clock that jumps doesn't move the time |
| `done-full`: a write that was done is refused when the log is full | `src/replica.zig` | red | 1: a write sent again is one entry, and is answered from a full log |
| `full-unsure`: a full log refuses what may be in it | `src/replica.zig` | red | 1: a write sent again is one entry, and is answered from a full log |
| `one-entry`: each attempt is an entry | `src/replica.zig` | red | 1: a write sent again is one entry, and is answered from a full log |
| `unreadable`: an entry nobody can read is taken | `src/replica.zig` | red | 1: an entry that this version can't read is not taken |
| `long-lists`: all long lists are answered at once | `src/replica.zig` | red | 1: long lists are answered in more than one turn |
| `client-unsure`: a write that may be done is said to have failed | `src/client.zig` | red | 2: a client says that a write failed only when it can't have been done; strangers fill the port, and a client is served all the same |
| `new-other-list`: a new node goes on that has another list of nodes | `src/node.zig` | red | 1: nodes with different lists of nodes don't speak to each other |
| `old-other-list`: one node with a wrong list ends all others | `src/node.zig` | red | 1: nodes with different lists of nodes don't speak to each other |
