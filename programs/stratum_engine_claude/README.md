# stratum_engine_claude

A Bitcoin mining client for the Stratum V1 protocol that hashes on the CPU, written to learn from: mining
Bitcoin on a CPU earns nothing. Experimental and unaudited: not for production or real mining accounts.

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
| `stratum-engine` | Mines for one pool, one thread per CPU |
| `stratum-engine-dashboard` | The same with a terminal dashboard; its fourth argument is a Bitcoin node (`127.0.0.1:8333`) whose mempool it shows |
| `stratum-proxy` | Accepts mining machines on port 3333 and shows them over a WebSocket on port 9999 (`--help` lists the options) |

Double SHA-256 is computed on 1, 8 or 16 nonces at a time, by what the CPU has (scalar, AVX2, AVX-512).
The connection to a pool is plain TCP, without TLS.

`src/execution` holds an exchange client over TLS and WebSocket, with its own test programs
(`zig build test-tls`, `test-exchange`, `test-exec`); they are experiments, not a trading system.

More: [usage](docs/USAGE.md), [architecture](docs/ARCHITECTURE.md), [SIMD](docs/SIMD_OPTIMIZATION.md),
[io_uring](docs/IO_URING_INTEGRATION.md).
