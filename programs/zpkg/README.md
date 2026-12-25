# zpkg

zpkg builds, signs, serves, installs and rolls back packages for Zigix, whole-system updates
included, with The Update Framework (TUF) 1.0.37 as its only trust scheme.

Status: unaudited; not in the forge's table of promoted libraries. Pure Zig, no C, no dependencies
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

Run on 25 Dec 2026, on macOS (arm64) with the forge's Zig 0.17.0-p2:

| Run | Result | Judged by |
|---|---|---|
| `zig build test` | 42 of 42, from a fresh cache | RFC 8032 section 7.1 vectors; OpenSSL's signature over CPython's canonical JSON; a GNU tar 1.35 archive; 63 hostile archives by CPython; semver.org's precedence examples; ext2 and ext4 images by e2fsprogs. The rest are zpkg's own tests: client, power cuts, 20,000 fuzz rounds |
| `tools/tuf-conformance.sh WORKDIR` | 119 of 119 | theupdateframework/tuf-conformance v2.5.0 |
| `tools/end-to-end.py WORKDIR OPENSSL GNU_TAR` | 41 of 41 | OpenSSL verifies the signatures, GNU tar reads and rewrites the packages; over HTTP on the loopback |
| `zig build fuzz -- 300` | 14,529,000 rounds, clean | No panic, no leak, nothing written outside: archives, manifests, root metadata, JSON, keys, versions, dates, link targets, state slots, disk images |

The power-cut tests cut a simulated disk. **Zigix itself has not run any of this yet**: `zpkg` and `zpkg-init` build
for x86_64 and aarch64 Zigix, and the loaders' part is tested on images only.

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
- Repairing the filesystem. Zigix's ext4 has no journal: after a power cut run `e2fsck` before `zpkg gc`.
- Windows.
