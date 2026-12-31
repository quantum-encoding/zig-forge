# stratum_engine_claude

A Stratum V1 client that hashes a Bitcoin pool's work on the CPU, written to learn from. It cannot mine: it puts zeros
where a block's Merkle root belongs and sends no shares to the pool. Experimental and unaudited.

The programs run on Linux only (they use io_uring). On macOS `zig build` succeeds but installs none of them.

```sh
zig build -Doptimize=ReleaseFast
./zig-out/bin/stratum-engine --benchmark      # hash rate of this CPU, no network
./zig-out/bin/stratum-engine --demo           # shows hashing, no network
./zig-out/bin/stratum-engine stratum+tcp://POOL:3333 WALLET.WORKER x
```

The build needs mbedTLS 3 and SQLite; the tests (`zig build test`) also need BearSSL.

| Program | What it does |
|---|---|
| `stratum-engine` | Logs in to one pool, takes its jobs and hashes them, one thread per CPU |
| `stratum-engine-dashboard` | The same with a terminal dashboard; its fourth argument is a Bitcoin node (`127.0.0.1:8333`) whose mempool it shows |
| `stratum-proxy` | Unfinished. Accepts mining machines on port 3333 and WebSocket clients on port 9999, but passes no work from a pool to the machines and no shares back (`--help` lists the options) |

## Hashing

Double SHA-256 is computed on 1, 8 or 16 nonces at a time. Which one is decided when the program is built, by the CPU it
is built for: `-Dcpu=x86_64_v3` gives AVX2, `-Dcpu=x86_64_v4` AVX-512, and without `-Dcpu` it is the CPU of the machine
that builds. A program built for AVX-512 does not run on a CPU without it.

The first 64 bytes of a block header are the same for every nonce of a job, so they are hashed once per job.
Threads start 1,000,000 nonces apart and each goes on through all of them, so they repeat each other's work.

## Output

Every 5 seconds a line of JSON goes to standard error:

```json
{"type":"stats","hashrate":1.20,"unit":"MH/s","accepted":0,"rejected":0,"uptime":5,"threads":16,"latency_us":0.00}
```

`accepted` counts the hashes under the job's target, not what a pool accepted. `rejected` and `latency_us` are always 0.

## Network

The connection to a pool is plain TCP, without TLS. A pool is given by name or IPv4 address.

`src/execution` holds an exchange client over TLS and WebSocket, with its own test programs
(`zig build test-tls`, `test-exchange`, `test-exec`), which connect to Coinbase or Binance. They are experiments, not a
trading system.
