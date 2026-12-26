# distributed_kv

A small key-value store on one to fifteen machines that agree by Raft: `kv-server`, `kv-client` and a Zig library,
for data that fits in memory and a log of limited length that is never shortened.

What was confirmed is on the disk of a majority. Every request takes effect once, at one moment between question
and answer, reads included (linearizable), as long as no more than a minority is away or slow; without a majority
there are no answers.

## Limits, before you use it

- **The log only grows.** There are no snapshots. At `--max-log` (256 MiB) the cluster takes no more writes, and
  reads too are refused when a key with a TTL has ended since the last entry. The way on is a larger `--max-log` on
  all nodes. The log and the data are both held in memory, and the whole log is read at each start.
- **The nodes are fixed** when the cluster is made. None can be added, removed or replaced.
- **Give all nodes the same list of nodes.** Nodes with different lists don't speak to each other, and a new one that
  meets another list ends. But two groups that never meet, such as 1 and 3 with the list 1, 2, 3 beside 2 and 4 with
  the list 1, 2, 4, are two clusters, each with a leader of its own.
- **A node that has lost its log must not come back** with `--init` under its number: it would forget what it promised.
  Run on with the others.
- **Nor may it come back with an older copy of its log**, from a backup or a snapshot of the machine: with that,
  confirmed writes can be lost and nobody notices. Only when the same node still leads that led before is it seen;
  then the node with the old copy ends. Don't back up `raft.log`; read the keys with a client.
- A log damaged before its end stops its node. One cut short by a crash is mended, and the rest is kept as
  `raft.log.damaged-N`. A last write that was confirmed and is damaged later looks the same as one cut short: then this
  node has forgotten it, or a vote that it gave, and the others must have it.
- A node ends when its disk refuses a write or is full. It can be started again when the disk is well.
- TTLs end by the clock of the leading node, held within five seconds of what the others' clocks allow. One wrong
  clock among three or more moves nothing. If the only node's clock, or that of most, jumps ahead, the time in the log
  jumps along and can't go back: keys with a TTL set after that stay until the clocks get there.
- A value of 1 MiB needs a connection that carries it within the client's time limit; slower ones only take longer.
- Everybody with the client key may do everything. IPv4 addresses only.

## Use

```sh
zig build -Doptimize=ReleaseSafe

# one node, on this machine only
kv-server --id 1 --data ./n1 --init
kv-client set greeting hello
kv-client get greeting

# three machines; both keys are files of 32 characters or more that only the owner can read, and differ
kv-server --id 1 --data /var/lib/kv --init --listen 10.0.0.1:7000 --peer 2=10.0.0.2:7000 --peer 3=10.0.0.3:7000 \
          --peer-key peer.key --client-key client.key
kv-client --node 10.0.0.1:7000 --node 10.0.0.2:7000 --node 10.0.0.3:7000 --key client.key cas greeting 0 hello
```

`--init` makes a new node, once; afterwards leave it out. `kv-server --help` and `kv-client --help` name the rest.
`kv-client` ends with 0 (done), 1 (no such key, or another version), 2 (wrong use) or 3 (no answer: it may have been
done or not).

Without keys only addresses 127.x.x.x are taken. With them everything on the network is encrypted and authenticated:
X25519 with the shared key in HKDF-SHA256, then ChaCha20-Poly1305 (`src/secure.zig`). Who has the peers' key is
trusted: Raft does not protect from a node that lies.

As a library: `@import("distributed_kv")` has `Node`, `Client`, and the parts below.

## Parts

| File | |
|---|---|
| `src/raft.zig` | Raft without I/O or clock: elections with pre-vote, replication, reads confirmed by a majority |
| `src/wal.zig` | the log file: batches with checksums |
| `src/kv.zig` | what the entries make: keys, versions, ends, sessions of clients |
| `src/replica.zig` | the three together: durable first, then messages, then answers |
| `src/node.zig`, `net.zig`, `disk.zig`, `secure.zig`, `wire.zig` | sockets, files, encryption, encoding |
| `src/client.zig` | finds the leader, asks again, and is carried out once |
| `src/sim.zig` | whole clusters in simulated time, on bad networks and disks |

## Tests

`zig build test`. `zig build attack` builds the simulator, the fuzzers and the clients for real processes
(`tools/attack.zig`, `tools/history.zig`, `tools/kill.py`, `tools/judge`). See [AUDIT.md](AUDIT.md) and
[MUTATIONS.md](MUTATIONS.md). Zig 0.17.0 with the forge's patch.
