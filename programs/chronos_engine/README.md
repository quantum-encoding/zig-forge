# chronos_engine

`chronos-ctl` gives every action of several agents or programs a number from one clock that only counts up,
so that you can tell which came first. Experimental and unaudited: not for production.

```sh
zig build
./zig-out/bin/chronos-ctl init
./zig-out/bin/chronos-ctl stamp agent-a
./zig-out/bin/chronos-ctl log agent-a run_tests SUCCESS "All passed"
```

A stamp is the time in UTC, the name of the agent and the tick: `…::agent-a::TICK-0000000003`. `log` prints
a stamp with an action, a status and details as one line of JSON.

| Command | |
|---|---|
| `init` | Creates the clock |
| `tick` | Shows the tick without changing it |
| `next` | Counts up and shows the new tick |
| `stamp AGENT` | Counts up and prints a stamp |
| `log AGENT ACTION STATUS [DETAILS]` | Counts up and prints an event as JSON |
| `reset --force` | Sets the clock back to 0: later stamps repeat earlier numbers |

The tick is kept in `/var/lib/chronos/tick.dat`, or in `/tmp/chronos-tick.dat` where that cannot be used.

## Other programs

On macOS the build also installs `chronos-stamp-macos` (one stamp for each call) and `chronos-run` (runs a
command and records the state it shows). On Linux it installs D-Bus and eBPF programs, which need libdbus-1,
libbpf and SQLite; `zig build extras` adds the earlier daemons and clients.

`zig build test` runs the tests, on Linux also `zig build test-conductor`. `zig build check-bindings` (Linux)
compares the hand-written bindings with the C headers.

## Known limits

- The nanoseconds of a stamp contain a plus sign (`…:23.+802728810Z`), which is not ISO 8601, and
  `PhiTimestamp.parse` drops the fraction of a second.
- `chronos-ctl` prints everything, stamps too, on standard error: redirect with `2>` to keep it.
- `chronos-stamp-cognitive` and `chronos-stamp-cognitive-direct` print the stamp on standard error, not on
  standard output.
- `chronos-stamp-cognitive-direct` does not find the kernel map it looks for.

More: [the daemon](docs/CHRONOS_DAEMON_ARCHITECTURE.md), [D-Bus](docs/DBUS_DEPLOYMENT.md).

Licence: MIT for non-commercial use; commercial use needs a licence, info@quantumencoding.io.
