# The console as a terminal: QEMU runs, 2026-12-15

Local QEMU (the cloud VMs' device layout, `tools/qemu-uefi-*.sh`), 4 emulated CPUs.

| file | what |
|---|---|
| `before-arm64.txt`, `before-x86_64.txt` | zinit's `[tty-test]` on the kernel as it was (x86_64 with only the init-size fix, without which zinit did not start): 2/30 |
| `after-*.txt` | the same test on this branch, kernel and zinit built with Zig 0.16.0 and (`-zig017`) 0.17.0 |
| `driver-*.txt` | `tools/tty-drive.py compare`: zig-tui `--demo` typed into over Zigix's serial console, every screen against Linux running the same binary in a pty, for the same four builds |

The before runs predate two changes to the test: each check now prints `passed:` or
`FAILED:` (only the verdict line says `PASS` or `FAIL`, which is what scripts grep for), and
a check of TIOCSPGRP's permission rule was added (31 checks).

The echo lines (`a typed line, echoed: seen`, the line-editing ones with backspaces) are
the kernel's echo as it went out on the line.

Reproduce (a Linux host or VM; images from `deploy_gce_image*.sh build` with
`ZIGIX_EXTRA_BINS` holding zig-tui):

```sh
tools/tty-drive.py linux <zig-tui for this CPU> linux.json            # the oracle
tools/tty-drive.py linux --qemu-user <x86_64 zig-tui> linux-x86.json   # on an arm64 host
tools/tty-drive.py zigix aarch64 disk.raw zigix.json
tools/tty-drive.py compare linux.json zigix.json
```
