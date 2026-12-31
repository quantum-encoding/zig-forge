# zig_port_scanner

`zig-port-scanner` shows which TCP ports of a host accept connections. Scan only machines that are yours or whose
owner has agreed.

```sh
zig build
./zig-out/bin/zig-port-scanner -p=1-1000 localhost
./zig-out/bin/zig-port-scanner -p=22,80,443 -t=500 192.168.1.1
```

| Option | |
|---|---|
| `-p=PORTS`, `--ports=PORTS` | One port, a range, or a list with commas |
| `-t=MS`, `--timeout=MS` | Time to wait for each port (1000) |
| `-j=N`, `--threads=N` | Ports at the same time (10, at most 100) |
| `-v`, `--verbose` | Shows each port as it is found |
| `-c`, `--closed` | Shows closed ports too |

A value follows its option with `=`. A port is `open`, `closed`, `filtered` (no answer in time) or `unknown`
(an error). The name of the service is taken from the port number, not from what answers.

The scanner makes complete TCP connections, so the other side can see and log them. It does not scan UDP.

`zig build test-unit` runs the tests that need no network; `zig build test` runs all.
[docs/CHANGELOG.md](docs/CHANGELOG.md) lists the versions.
