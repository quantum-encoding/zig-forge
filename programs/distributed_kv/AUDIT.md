# Audit of distributed_kv

26 December 2026. The program as it was at commit ce959542 did not do what its README said and was built anew. **The
new code was written and attacked by the same author**: whoever wants to rely on it should have it read by another.
Zig 0.17.0 with the forge's patch, Linux x86_64; the tests on macOS (aarch64) too.

**Verdict:** it does what the README says, within the limits there. Not promoted before someone else has read it.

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
| Unit tests | 34, `zig build test`; with 150 simulated clusters and 1,500 without time |
| Clusters in simulated time | `attack cluster`: 1,839,804 with 7.9 million crashes, 460,052 of them in the middle of a write; 184 million requests |
| Without time, any message at any moment | `attack disorder`: 57,968,725 |
| Damaged logs | `attack log`: 5,170,349 logs, cut, overwritten or with bytes behind them |
| A peer that lies | `attack liar`: 8,128,416 rounds: no crash, and what is committed here stays |
| Damaged messages and requests | `attack bytes`: 8,482,475 rounds of 100 |
| A real port | `attack port`: strangers, clients that never read, damaged frames; an honest client was served 2,249,043 times, in 13 ms at the most |
| Real processes | `tools/kill.py`: 12 clusters of 3 or 5 nodes for four minutes each, 1,285 kills and 407 pauses; 875,449 operations, all linearizable as judged by [Porcupine](https://github.com/anishathalye/porcupine) |
| Another implementation | `tools/other_client.py`: the encryption and the requests again, in Python with `cryptography`; its bytes are in a test |
| Mutations | 57 of 57 red ([MUTATIONS.md](MUTATIONS.md)) |

The attacks ran in ReleaseSafe for 30 minutes. After they began, only how `node.zig` records its largest queue changed.

Whether the judges see anything: Porcupine refuses falsified histories, and those of a server that answers reads
from its own copy (4 of 4). A leader that reads without asking the others, and requests carried out twice, it did not
see in runs of 25 s; the simulator sees both.

## What was found in the new code on the way

- A read could show a key that had ended, when the leader's clock was behind that of the one before.
- Clients with the key could take all connections, so that the other nodes had none; silent ones stayed for ever.
- Answers of one turn were not counted: clients could make a node use much more memory than its limit.
- A connection to another node that was cut off could take minutes to come back.

## What stays

- The limits in the README: the log is never shortened, the nodes are fixed, a node without its log can't come back.
- Who has the peers' key can do anything to the cluster.
- A client that is not answered for long may have its session forgotten after 10,000 others: then it is told
  `SessionLost`, and can't know whether its last write was carried out.
- The node is one thread, and waits for the disk with it.
- Strangers can hold up new connections: 64 may wait, and the oldest goes first.

## What was not checked

- Real loss of power, and disks that say yes to a flush too early.
- Networks between real machines: all processes ran on one.
- macOS: only the tests were run there. Zig 0.16: nothing was built with it.
