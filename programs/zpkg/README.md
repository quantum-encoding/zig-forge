# zpkg

zpkg builds, signs, serves, installs and rolls back packages for Zigix, whole-system updates
included, with The Update Framework (TUF) 1.0.37 as its only trust scheme.

Status: audited on 25 Dec 2026, see [AUDIT.md](AUDIT.md) for what that covers; not yet in the forge's table of promoted libraries. Pure Zig, no C, no dependencies
outside this repository. Why it is built this way, and against whom: [DECISIONS.md](DECISIONS.md).

| Program | For |
|---|---|
| `zpkg` | The machine: `init`, `update`, `install`, `remove`, `upgrade`, `rollback`, `list`, `search`, `verify`, `status`, `confirm`, `activate`, `gc` |
| `zpkg-repo` | The publisher: `keygen`, `pack`, `root`, `publish`, `timestamp`, `check` |
| `zpkg-init` | The first process on Zigix: links the running generation and restarts a machine whose update nobody confirms (Linux targets only) |
| `tuf-client` | The TUF conformance suite's client, for tests |

The module `zpkg` (`src/root.zig`) is the core. It has no I/O of its own: the caller supplies
allocator, filesystem, fetcher and time. `src/boot.zig` and `src/ext4.zig` run in a boot loader.

## Use

```sh
zig build                                   # zig-out/bin
zpkg-repo keygen keys/root.key              # likewise targets, snapshot, timestamp
zpkg-repo pack DIR out --name hello --version 1.0.0 --arch x86_64
zpkg-repo root repo --keys keys
zpkg-repo publish repo --keys keys out/hello-1.0.0-x86_64.zpk

zpkg init 1.root.json                       # once: the root this machine trusts
zpkg --repo https://example.org/repo install hello
zpkg upgrade; zpkg rollback
```

Installed programs are under `/run/zpkg/current`. A package made with `--system` takes effect at the next
start, and stays only after `zpkg confirm`.

## What is checked, and by whom

Run on 25 Dec 2026, on Linux (x86_64) with the forge's Zig 0.17.0-p2:

| Run | Result | Judged by |
|---|---|---|
| `zig build test` | 96 of 96, from a fresh cache | RFC 8032 section 7.1 vectors; OpenSSL's signature over CPython's canonical JSON; a GNU tar 1.35 archive; 63 hostile archives by CPython; semver.org's precedence examples; ext2 and ext4 images by e2fsprogs. The rest are zpkg's own tests: client, edge cases, single rules, power cuts, 400 random lives of a machine, 20,000 fuzz rounds |
| `tools/tuf-conformance.sh WORKDIR` | 119 of 119 | theupdateframework/tuf-conformance v2.5.0 |
| `tools/end-to-end.py WORKDIR OPENSSL GNU_TAR` | 50 of 50 | OpenSSL verifies the signatures, GNU tar reads and rewrites the packages; over HTTP on the loopback |
| `zig build fuzz -- 120` | 2,151,000 rounds, clean | No panic, no leak, nothing written outside: archives, manifests, root metadata, JSON, keys, versions, dates, link targets, state slots, disk images |
| `zig build walk -- 300` | 10,474 lives of a machine, clean | Random operations on a simulated disk with power cuts, full disks and failed writes |
| `tools/differential.py JUDGE SECONDS` | Nothing taken that the other refuses; numbers in AUDIT.md | python-tuf, securesystemslib, CPython's tarfile, e2fsprogs |
| `tools/slow-server.py ZPKG WORKDIR` | Three requests, each over after 59 s | The single-threaded build for Zigix |

The power-cut tests in `zig build test` cut a simulated disk.

### Inside Zigix

`tools/zpkg-test.py` in zigix-os boots Zigix under QEMU and does it all there: install over HTTP, a new kernel and
base system on trial, `confirm`, `rollback`, three starts nobody confirms and the fall back, and SIGKILL to QEMU in
the middle of upgrades, spread over the download and what comes after it. An update that is left alone has to
restart the machine by itself, and a confirmed one must not. Then the disk is damaged in one way after another, as
listed below. Run on 25 Dec 2026; x86_64 with KVM, aarch64 emulated:

| zigix-os | x86_64 | aarch64 |
|---|---|---|
| `2d54344`, with zpkg `c0abc977`: everything, 2 cuts | 60 of 60 | 60 of 60 |
| `abf84f8`: 4 cuts, one right after the commit, one start from a damaged disk | 43 of 43 | 43 of 43 |
| `7efbfd2`: many cuts | 72 of 72, 24 cuts: 23 times the old system, once the new | 47 of 47, 10 cuts: 6 old, 4 new |

The rows below the first are of earlier versions of zpkg and of the test.

| Damage | What has to happen |
|---|---|
| The filesystem is marked as damaged | The loader writes nothing and starts the confirmed system |
| A state file has the blocks of another file | That file is untouched, the attempt is counted in the other state file |
| A state file is gone | The attempts are counted, then the confirmed system starts |
| An update's kernel cannot be started | The confirmed system starts at once |
| The loader hangs in a trial | The firmware restarts the machine within ten minutes, and the attempt was counted |
| The confirmed kernel is damaged | The system before it starts, and the state says so |
| Neither kernel can be started | The EFI partition's kernel starts |
| The newest state has an unknown version | The one before it counts, for the loader and for `zpkg` |

After each cut the machine started the old system or the new one, whole, and `zpkg verify` found every file as signed.

**After some cuts Zigix mounted the disk read-only**: 2 of 43 on x86_64 and 2 of 14 on aarch64, counting every run on
those kernels up to `abf84f8` and leaving out the damage done on purpose. Blocks of a file that was being written
were marked free (ledger DDB0B037). The system runs and is the old or the new one, but nothing can be installed or
confirmed until `e2fsck` has run from another system. After that, everything was as before.

`tests/vectors/SOURCES.md` has each vector's origin and SHA-256, [MUTATIONS.md](MUTATIONS.md) what turns red when a
check is removed.

## Not supported

- **Real keys and a public repository.** None exist. Every key here is a throwaway.
- Several repositories; TUF's map file (TAP 4); package scripts; delta updates; compressed packages.
- Archives other than the subset of ustar in DECISIONS.md section 5: no hard links, devices, GNU or pax
  extensions, set-user-ID files; paths longer than ustar holds.
- Publishing delegated targets: the client follows delegations, `zpkg-repo` does not write them.
- Signing with anything but Ed25519. The client refuses other keys; `src/tuf.zig` can verify ECDSA, RSA-PSS and
  ML-DSA when a caller's policy says so.
- Updating the boot loader, `zpkg-init` or the kernel on the EFI partition. There is no Secure Boot.
- Finding out that a clock has always been wrong. Expiry is judged by the system's clock.
- **Coming back by itself from every bad kernel on Zigix. Do not update the system of a machine that nobody can
  reach.** The firmware's watchdog covers a trial only until the loader calls ExitBootServices, and `zpkg-init`
  only once it runs, and while the kernel still runs processes and timers. A trial kernel that hangs, panics or
  halts outside that stays stopped until somebody restarts the machine. Each attempt was counted before it
  started: after three, the next start is the known-good system. Some aarch64 machines have a hardware watchdog
  that Zigix's kernel uses, which would restart them after a panic; that has not been tested with zpkg. This limit
  stays until the kernel restarts itself during a trial.
- Repairing the filesystem. Zigix's ext4 has no journal: after a power cut run `e2fsck` before `zpkg gc`.
- Writing to a disk that Zigix mounted read-only because a power cut damaged it. The generation still runs and
  `zpkg` says why it cannot write; `e2fsck` has to run from another system first.
- Host names inside Zigix: the tests there used an address.
- Building with Zig 0.16. Only what a boot loader takes, `src/boot.zig` and what it imports, builds with it.
- Windows.
