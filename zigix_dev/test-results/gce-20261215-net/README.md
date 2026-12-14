# Zigix GCE Acceptance Test Results — 2026-12-15, network client path and user-memory checks

Captured by `tools/gce-acceptance-test.sh` against the tree in which a stock
`std.http.Client` resolves a hostname and fetches over HTTP and HTTPS, and in
which the kernel checks the memory it reads and writes for a process. Built
with Zig 0.16.0 on a workstation; images carry Mozilla's CA list
(`ZIGIX_CA_BUNDLE`) and http_sentinel's three client binaries
(`ZIGIX_EXTRA_BINS`).

| | arm64 | x86_64 |
|---|---|---|
| Machine | c4a-standard-4 (Neoverse-V2, Axion) | c4d-standard-4 (AMD Turin) |
| CPUs online / user code ran on | 4 / 4 | 4 / 4 |
| filesystem tests | 22/22 | 22/22 |
| ext4 tests | 8/8 | 8/8 |
| SIMD state (`[fpu-test]`) | PASS 8/8 | PASS 8/8 |
| poll + sockets (`[poll-test]`) | PASS 20/20 | PASS 22/22 |
| memory after fork (`[cow-test]`) | PASS 6/6 | PASS 6/6 |
| refused pointers (`[uaccess-test]`) | PASS 7/7 | PASS 7/7 |
| loopback TCP (127.0.0.1) | PASS | PASS |
| http_sentinel client, local server | PASS | PASS |
| HTTP by hostname (`http://example.com/`) | PASS, status 200 | PASS, status 200 |
| HTTPS (`https://example.com/`) | PASS, status 200 | PASS, status 200 |
| HTTP sequential | 30/30 | 30/30 |
| HTTP concurrent 5x8 | 40/40 | 40/40 |
| HTTP post-burst / post-reap | 10/10, 10/10 | 10/10, 10/10 |
| 90s sustained hammer | 1111/1112 | 1140/1140 |
| faults after load | 0 | 0 |
| verdict | PASS | PASS |

arm64 runs two fewer poll checks: it has no `pselect6`. The two internet rows
are reported by the script and not gated: they need a route out and a remote
site. The HTTPS fetch checks the server's certificate chain against the
bundle on the image, using the kernel's wall clock.

The arm64 boot log has one `[fault] Permission fault ... (write, RO)` line.
It is `[uaccess-test]` at work: the kernel ends a child that asks for a
result to be written into read-only memory.

## What the previous kernels did

`unfixed-kernels.txt` has the lines from boots of the kernels before the
fixes, running these tests.

- x86_64: `[cow-test]` 1/4. After `fork`, `read()`, `clock_gettime()` and
  `uname()` in the child wrote into the page still shared with the parent.
- aarch64: `[cow-test]` 5/6, a `read()` into a shared page of the program's
  own data was dropped. `[uaccess-test]` 2/5: `faccessat` and `chdir` followed
  a path pointer into the kernel image, `mmap(MAP_FIXED)` over the kernel
  image was accepted, and a pointer beyond the user range ended in a kernel
  data abort. After the kernel had ended one process for a write to read-only
  memory, it ended an unrelated web-server worker on the same CPU and the
  boot did not reach login.
- aarch64, found while fixing the above: a `read()` from a pipe into
  read-only memory ended the process while it held the lock all pipes share,
  and the next pipe call on any CPU hung. `[uaccess-test]` exercises it (the
  read-only `read()` check followed by sixteen pipe reads); a boot of the
  intermediate kernel stopped there and is not kept.
- Before the network changes neither arch could resolve a name with the stock
  client. x86_64 first failed opening `/etc/resolv.conf` (EBADF for a 32-bit
  `AT_FDCWD`); aarch64 had no `sendmmsg`. With those two fixed, the lookup
  hung on both after `sendmmsg` until UDP sockets got a local port, per-datagram
  receive with the sender's address, and `MSG_DONTWAIT`. HTTPS failed with
  `TlsInitializationFailed` while the client had no trust anchors.

Not shown failing first: the x86_64 read-only `read()` check (same code path
as the copy-on-write fix) and the UDP checks added to `[poll-test]`.
