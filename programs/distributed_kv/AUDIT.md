# Audit of distributed_kv

26 December 2026. The program as it was at commit ce959542 did not do what its README said and was built anew. The
new code was attacked by its author, then read and attacked by somebody else, who found what the author had not seen;
what is written since then was again checked by its author only. Zig 0.17.0 with the forge's patch, Linux x86_64; the
tests on macOS (aarch64) too.

**Verdict:** it does what the README says, within the limits there. Not promoted.

## What was wrong before

All but the last line was shown on the original.

- A single node said yes to a `set` and never carried it out. Several nodes did not send each other their entries, and
  a leader committed what nobody else had.
- One packet of anybody could end a node. Votes counted for nodes that are not in the cluster; one node could vote
  twice in a term; committed entries could be removed.
- A log one byte short was not read at all, one with a flipped byte freed memory twice. The term was not kept.
- One idle connection kept everybody else out, and no client was ever answered.
- A CAS entry with a wild length was read out of bounds.
- By reading: no fsync before an answer, and errors of the log were passed over.

## How the new code was checked

| | |
|---|---|
| Unit tests | 52, `zig build test`; with 150 simulated clusters and 1,500 without time |
| Clusters in simulated time | `attack cluster`: 2,137,358 with 10.6 million crashes, 607,432 syncs that failed and 579,535 last writes that were damaged later; 124 million requests |
| Without time, any message at any moment | `attack disorder`: 55,859,694 |
| Damaged logs | `attack log`: 2,838,111 logs, cut, overwritten or with bytes behind them |
| A peer that lies | `attack liar`: 5,652,042 rounds: no crash, and what is committed here stays |
| Damaged messages and requests | `attack bytes`: 5,884,746 rounds of 100 |
| A real port | `attack port`: strangers, clients that never read, damaged frames; an honest client was served 1,839,560 times, in 96 ms at the most |
| Real processes | `tools/kill.py`: 12 clusters of 3 or 5 nodes for four minutes each, 1,208 kills and 416 pauses; 805,259 operations, all linearizable as judged by [Porcupine](https://github.com/anishathalye/porcupine) |
| Another implementation | `tools/other_client.py`: the encryption and the requests again, in Python with `cryptography`; its bytes are in a test |
| Mutations | 84 of 84 red ([MUTATIONS.md](MUTATIONS.md)) |

The attacks ran in ReleaseSafe for 30 minutes, on the program as it is here but for the time that a stranger has, which
became an option of the library. The real processes were this program.

Whether the judges see anything: Porcupine refuses falsified histories, and those of a server that answers reads
from its own copy (4 of 4). A leader that reads without asking the others, and requests carried out twice, it did not
see in runs of 25 s; the simulator sees both.

## What was found in the new code on the way

- A read could show a key that had ended, when the leader's clock was behind that of the one before.
- Clients with the key could take all connections, so that the other nodes had none; silent ones stayed for ever.
- Answers of one turn were not counted: clients could make a node use much more memory than its limit.
- A connection to another node that was cut off could take minutes to come back.

## What the second reader found

All of it was shown with programs, on real disks, networks and processes, and is mended unless it says otherwise.
The simulator could see hardly any of it; it can now, where the last column names it.

| | Now | Seen by |
|---|---|---|
| After a sync that failed, a restart believed what only the system's memory held; confirmed writes were lost later | the last batch is written again before it counts | simulator, a disk that fails once |
| A follower whose last entry was damaged never got it back, and leader and follower sent messages without a pause | the leader takes back what it believed | simulator |
| A node with an older copy of its log loses confirmed writes | **stays**: a node can't know. It is refused where the same leader still leads | test |
| Nodes with different lists of nodes had two leaders | they don't speak to each other, and a new node ends; groups that never meet **stay** two clusters | test, four processes |
| One jump of the leader's clock moved the time in the log for ever | the leader's clock counts within five seconds of the others'; with one node, or when most jump, it **stays** | simulator |
| With a full disk each start left another file, and after 1,000 there was no start | an unfinished copy is removed | test |
| Values of 1 MiB were sent again at each heartbeat, so that slower networks carried nothing else | once, until an election's time without a sign | test; 4, 8 and 20 Mbit/s |
| After a break of the network nodes found each other minutes later | a connection whose bytes nobody acknowledges is made anew | a break of 56 s: 1.2 s |
| `LogFull` for a write that had been carried out | answered from the session; what is uncertain ends as `Timeout` | simulator |
| A start took minutes on a torn value full of false headers | a header has its own checksum | test |
| With 256 files for the process clients left none for the other nodes | the number of clients follows the limit | test |
| An entry that a version can't read ended every node | it is not taken | test |
| Many long lists cost a leader its office | one long list in a turn, single keys first | test: others wait 125 ms, before 1.9 s |

## What stays

- The limits in the README: the log is never shortened, the nodes are fixed, a node without its log, or with an older
  one, can't come back.
- Who has the peers' key can do anything to the cluster.
- A client that is not answered for long may have its session forgotten after 10,000 others: then it is told
  `SessionLost`, and can't know whether its last write was carried out.
- The node is one thread, and waits for the disk with it.
- Strangers can hold up new connections: 64 may wait, and the oldest goes first.

## What was not checked

- Disks that say yes to a flush too early. Cuts of the power were played through by the second reader, on ext4, xfs and
  btrfs, with the program as it was before the changes above.
- Networks between real machines: all processes ran on one, some with a slow or broken network between them.
- Bandwidth and connections are not in the simulator, nor nodes with different lists of nodes.
- macOS: only the tests were run there. Zig 0.16: nothing was built with it.
