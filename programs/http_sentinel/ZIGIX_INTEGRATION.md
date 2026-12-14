# Running HTTP Sentinel on Zigix

Status of the effort to run the pure-Zig HTTP Sentinel client as a Zigix
userspace program, and the plan for the Zigix-side work that remains.

## The key architectural finding

The original assumption (see the `recon` target comment in `build.zig`) was that
running on Zigix would require writing a **freestanding `std.Io` vtable** to
replace `std.os.linux`. That is *not* the shortest path.

Zigix already implements the **Linux syscall ABI** — including the `syscall`
instruction that `std.os.linux` emits on x86_64 (`kernel/arch/x86_64/syscall_entry.zig`),
Linux syscall numbers, and the Linux calling convention. It also has a real
from-scratch TCP/IP stack with BSD socket syscalls, `clone`/`futex` threads,
anonymous `mmap`, and DHCP/DNS. That is enough to run a **stock
`std.http.Client` over `std.Io.Threaded`** with *no custom vtable at all* — the
client is compiled `os_tag = .linux, abi = .none, link_libc = false` and run as
an ordinary static ELF whose syscalls Zigix already services.

So the integration is: **build the client as a Linux-ABI userspace ELF and run
it on Zigix**, not "port the client to a bespoke OS backend."

## What is proven today (milestone 1: plaintext HTTP)

`zig build zigix` produces `zig-out/bin/zigix-sentinel-demo` — a statically
linked, no-`PT_INTERP`, no-dynamic-deps x86-64 ELF (`src/zigix_demo.zig`) that
drives `HttpClient` through a **single-threaded** `std.Io` (matching Zigix's
BSP-only scheduler) via the new `HttpClient.initWithIo` seam.

Because the binary is literally Linux syscalls, it was smoke-tested on host
Linux and completed a full plaintext GET (`status=200`, real body bytes). The
**client side of milestone 1 is therefore correct**; any failure on Zigix now
isolates cleanly to a kernel gap below rather than to the client.

The 213 syscall sites the client pulls in were extracted from the recon build.
Every one of them maps to a syscall Zigix's dispatch table already implements
(`kernel/proc/syscall_table.zig`): the socket family (41/42/44/45/…), `futex`
(202), `clone` (56), `mmap`/`munmap` (9/11), `openat`/`read`/`write`/`close`,
`clock_gettime` (228), `getrandom` (318). Nothing the client needs is `ENOSYS`.

## Client-side upgrades made in this pass

1. **`HttpClient.initWithIo(allocator, io)`** (`src/http_client.zig`) — dependency
   inject the `std.Io` handle instead of always constructing a `std.Io.Threaded`
   internally. Ownership is tracked (`io_threaded: ?*…`) so `deinit` never tears
   down an Io it does not own. `init` is unchanged for existing callers.
2. **Trust anchors without a filesystem** — `setCaBundlePem(pem)` parses PEM
   `CERTIFICATE` blocks from memory (`src/ca.zig`) and makes them the only trust
   anchors; `setCaBundle(bundle)` does the same for a ready `Bundle`. Both set
   the client's validation time, which is what stops `std.http.Client` from
   scanning the system trust store on the first HTTPS request (it scans, and
   then *replaces* the configured bundle, whenever that time is unset — the old
   `setCaBundle` was silently discarded this way). `setCertValidationTime` still
   pins the time explicitly. The test `setCaBundlePem: an HTTPS request never
   reads the filesystem trust store` (`src/tier1_anchors.zig`) runs an HTTPS
   request through an `std.Io` whose file and directory opens all fail and
   count, and asserts zero attempts; its control test shows the same probe does
   see the scan when no bundle is set.
3. **`zigix` build target** (`build.zig`) — `os_tag=.linux, abi=.none, link_libc=false`,
   installable, with `-Dzigix-url`, `-Dzigix-arch`, `-Dzigix-ca-pem`
   (PEM bundle compiled into the binary; default ISRG Root X1) and
   `-Dzigix-cert-epoch-ns` (0, the default, uses the kernel's real-time clock).
   `src/zigix_demo.zig` is the runnable bring-up program; on `https://` it calls
   `setCaBundlePem` with the embedded bundle, so the image needs no CA files.

`zig build test` runs `tools/no_c_gate.zig`, which fails on any C binding, libc
link or C source under `programs/http_sentinel` and on a `PT_INTERP` or
`DT_NEEDED` in the `zigix` and `recon` ELFs.

## Kernel work completed (HTTPS entropy + wall clock)

The two HTTPS blockers below (#1, #2) are **implemented on both production
architectures** — AMD EPYC (x86_64) and Google Axion / Neoverse V2 (aarch64),
the two GCE targets. Both kernels build clean (`zig build -Darch=x86_64` and
`-Darch=aarch64 -Dcpu=neoverse_n2`).

- **x86_64 `getrandom`** → hardware DRBG via `RDRAND` (`kernel/arch/x86_64/cpurng.zig`),
  wired into `sysGetrandom`. RDRAND is a NIST SP 800-90 AES-CTR DRBG, so its
  output is used directly. Falls back to the old LCG only when CPUID reports no
  RDRAND, and warns once on that path.
- **x86_64 `clock_gettime`** → real wall clock from the CMOS RTC
  (`kernel/arch/x86_64/rtc.zig`), latched at boot in `main.zig` and reported as
  `boot_epoch + uptime` for CLOCK_REALTIME. CLOCK_MONOTONIC still uses ticks.
- **aarch64 `getrandom`** → the existing FEAT_RNG (`RNDR`/`RNDRRS`) `hwrng.zig`,
  which was present but unused; `sysGetrandom` had the same LCG bug and now draws
  from it (secure on Axion, which has FEAT_RNG; warns once otherwise).
- **aarch64 `clock_gettime`** was already correct (delegates to `rtc.getEpochTime()`).

**Runtime verification note:** these could not be booted to userspace in the
local sandbox — a stock QEMU boot (both TCG and KVM) faults in `lapic.init()`
writing LAPIC MMIO `0xFEE000F0`, which is unmapped in the HHDM under that config.
This fault is **pre-existing** (an unmodified kernel from before this work faults
byte-identically) and unrelated to these changes. The real targets are the GCE
disk images (AMD + Axion), where these kernels boot; verify there via
`deploy_gce_image.sh` / `deploy_axion.sh`.

## Zigix-side gaps — remaining

Everything here is kernel-side; the client is ready. Severity is relative to
running a *secure* HTTPS client.

### Blockers for HTTPS

| # | Gap | Status |
|---|-----|--------|
| 1 | **`getrandom` was a non-cryptographic LCG** on both arches | ✅ **Done** — x86_64 RDRAND DRBG (`cpurng.zig`); aarch64 FEAT_RNG (`hwrng.zig`). |
| 2 | **`clock_gettime` had no real wall clock** | ✅ **Done** — x86_64 CMOS RTC (`rtc.zig`); aarch64 already used its RTC. The client’s `setCertValidationTime` remains available as a pin/override. |
| 3 | **CA trust anchors** (packaging, not kernel) | ✅ **Done client-side** — the demo embeds a PEM bundle (`-Dzigix-ca-pem`) and passes it with `setCaBundlePem`; no filesystem scan (proved by test). Choose the bundle that covers the hosts the image must reach. |

### Reliability / correctness (fix before trusting it under load)

| # | Gap | Evidence | Impact | Fix |
|---|-----|----------|--------|-----|
| 4 | ✅ **Closed kernel-side** (zigix-os 677f870, forge 3de240a0, validated on c4d-standard-4 and c4a-standard-4) | `kernel/proc/poll.zig` | `poll`, `ppoll`, `select`, `pselect6` report real readiness and honour timeouts on x86_64; `ppoll` does so for sockets on aarch64 (no `pselect6` there yet). A signal does not interrupt a waiting poll (no `EINTR`); the ppoll/pselect6 signal mask is ignored. `getsockname`/`getpeername` work on aarch64. | — |
| 5 | **`setsockopt`/`getsockopt` are effectively stubs** | `kernel/proc/syscall_table.zig:2949,3005` | `TCP_NODELAY`, `SO_REUSEADDR`, timeouts silently no-op → latency/behavior surprises. | Honor at least `TCP_NODELAY`, `SO_REUSEADDR`, `SO_RCVTIMEO`/`SO_SNDTIMEO`. |
| 6 | **Small kernel socket buffers** (RX 4 KB/conn, recv staging 1472–4096 B) | `kernel/net/tcp.zig:35-45` | TLS records up to 16 KB need multiple `recv` iterations; large API responses stress the path. | Validate multi-recv correctness under TLS; consider larger per-connection buffers. |

### Throughput (later)

| # | Gap | Evidence | Impact | Fix |
|---|-----|----------|--------|-----|
| 7 | **Partly closed**: x86_64 runs user code on every CPU (kernel work serialised by one lock); `sched_getaffinity` still reports 1 CPU on both arches. Was: **SMP is single-core (BSP-only scheduling)** | `kernel/proc/scheduler.zig:112-113` (APs skip the timer tick — "SMP CoW race" workaround) | Threads time-slice on one core → concurrency, not parallelism. The batch/engine fan-out works but won’t scale. | Resolve the CoW race so APs can schedule application threads. Not needed for a single request; needed for the 200-way batch executor. |

## Recommended bring-up sequence

1. **Milestone 1 — plaintext HTTP on Zigix.** Copy `zigix-sentinel-demo` (built
   with a `http://` `-Dzigix-url`) onto a Zigix ext image and run it against a
   Zigix-local `zhttpd` or a LAN host. Client is proven; this validates the
   Zigix socket path end-to-end for a std program. Depends on **nothing** in the
   gap list.
2. **Milestone 2 — HTTPS handshake completes.** Fix RTC (#2) or rely on the
   pinned `setCertValidationTime`, and supply a CA bundle (#3). Expect a working
   TLS handshake. Security is still gated on #1.
3. **Milestone 3 — secure HTTPS.** Fix `getrandom` (#1). Now TLS is real. This is
   the point at which the AI-provider clients (Anthropic, Gemini, …) can make
   authenticated calls from Zigix.
4. **Milestone 4 — reliable & concurrent.** Fix `poll` readiness (#4),
   `setsockopt` (#5), socket buffers (#6); then SMP (#7) for the batch executor.

## Reproduce

```bash
cd programs/http_sentinel
zig build zigix -Dzigix-url="http://<host>/"      # milestone 1 binary
./zig-out/bin/zigix-sentinel-demo                 # runs on host Linux too (same ABI)
zig build recon                                   # re-map the std.os.linux surface
zig build test                                    # client regression suite
```
