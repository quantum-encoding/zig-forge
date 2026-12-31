# Source files of zfirewall

| | |
|---|---|
| `src/firewall.zig` | the filter: order of judgement, rule sets, `explain` |
| `src/packet.zig` | reading packets |
| `src/tcp.zig` | the TCP tracker, a pure function |
| `src/conntrack.zig`, `src/fragments.zig`, `src/limit.zig` | the fixed tables |
| `src/lang.zig`, `src/table.zig` | the language and what it compiles to |
| `src/describe.zig` | output for people |
| `src/main.zig`, `src/daemon.zig` | `zfw`, and its Linux TAP bridge |
| `src/replay.zig`, `tools/oracle.py`, `tools/walk.py`, `src/testdata/` | the comparisons with Linux |
| `src/audit_test.zig` | tests from the audit |
