# zpkg

zpkg builds, signs, serves, installs and rolls back packages for Zigix, whole-system updates
included, with The Update Framework (TUF) 1.0.37 as its only trust scheme.

Status: audited on 25 Dec 2026, see [AUDIT.md](AUDIT.md) for what that covers; not yet in the forge's table of promoted libraries. Pure Zig, no C, no dependencies
outside this repository. Why it is built this way, and against whom: [DECISIONS.md](DECISIONS.md).

| Program | For |
|---|---|
| `zpkg` | The machine: `init`, `update`, `install`, `remove`, `upgrade`, `rollback`, `list`, `search`, `verify`, `status`, `confirm`, `activate`, `gc` |
| `zpkg-repo` | The publisher: `keygen`, `pack`, `root`, `publish`, `timestamp`, `check`, `status`; `public`, `propose`, `sign` for keys kept apart |
| `zpkg-init` | The first process on Zigix: links the running generation and restarts a machine whose update nobody confirms (Linux targets only) |
| `tuf-client` | The TUF conformance suite's client, for tests |

The module `zpkg` (`src/root.zig`) is the core. It has no I/O of its own: the caller supplies
allocator, filesystem, fetcher and time. `src/boot.zig` and `src/ext4.zig` run in a boot loader.

## Use

```sh
zig build                                   # zig-out/bin
zpkg-repo keygen keys/root.key              # likewise targets, snapshot, timestamp
zpkg-repo pack DIR out --name hello --version 1.0.0 --arch x86_64
touch keys/THROWAWAY && python3 -I tools/throwaway-root.py zpkg-repo repo keys -- --name test   # real roots: below
zpkg-repo publish repo --keys keys out/hello-1.0.0-x86_64.zpk

zpkg init 1.root.json                       # once: the root this machine trusts
zpkg --repo https://example.org/repo install hello
zpkg upgrade; zpkg rollback
```

**The targets key on a machine of its own.** The server has the snapshot and timestamp keys, the signer has the targets key,
its own copy of the root, and the list it signed last. It believes nothing the server says:

```sh
zpkg-repo propose repo list out/hello-2.0.0-x86_64.zpk                     # server: no key
zpkg-repo sign list signed --keys keys --root root.json --last last \
    hello-2.0.0-x86_64.zpk                                                 # signer: shows what is new
zpkg-repo publish repo --keys online --targets signed                      # server
```

`sign` shows the new packages and signs only with `--yes` and the digest it has shown. It refuses a list in which something signed before is missing or different, in which there is
anything but packages, or with a new package of which the signer has no copy. **Get that copy, or its digest, from
somewhere other than the server**: `pack` makes the same bytes from the same files. Keep `signed`: it is the next `--last`.
A list is good for 90 days; `zpkg-repo status` fails from 21 days before that on. Run it after each `timestamp`, which also
renews the snapshot. 
**The root.** `zpkg-repo public` writes the half of a key that may leave its machine. `root` makes a draft from those, `sign-root`
adds one signature on each root key's own machine, `publish --root` takes the result. `--halves` are the signer's own `.pub`
files, never the server's: a draft with other root or targets keys is refused. A next root has the keys and the threshold of
the one before unless told otherwise, and `sign-root` shows each difference. After a change of the targets key, the next `sign`
needs `--last-root`, the root that the last list was signed under, and a copy of every package: the old key may have signed for
somebody else. `status` says what the new keys have not signed yet; `timestamp` mends that for the online keys. If the old key
was stolen together with the online keys, replace all three, and go on from a clean copy of the repository: machines may
have seen higher version numbers, which only new snapshot and timestamp keys make them forget.

```sh
zpkg-repo root repo draft --keys halves --name stable --threshold 2        # server: no secret
zpkg-repo sign-root draft one --key root-a.key --halves mine --first --other testing.json   # shows it; again with --yes DIGEST
zpkg-repo sign-root one two --key root-b.key --halves mine --first --other testing.json     # on another machine
zpkg-repo publish repo --root two                                          # server
```

Installed programs are under `/run/zpkg/current`. A package made with `--system` takes effect at the next
start, and stays only after `zpkg confirm`, which also tells the kernel (`/dev/trial`) that the trial is over.

**`/etc`.** A file that you have changed stays as it is; the new version goes beside it as `NAME.zpkg-new`. While `zpkg status` says
that configuration is not finished, leave `/etc` alone. What you change there then is copied to `/var/lib/zpkg/saved` before it is
replaced, and zpkg prints where. The copies stay until you delete them.

**A full disk.** `zpkg gc` deletes every generation but the current one and the one before it, and what interrupted
operations left. After a power cut run `e2fsck` first: deleting on a damaged disk can destroy files in use. Where the kernel can tell, `gc`
refuses on a disk that is not known to be sound; `zpkg gc --even-if-damaged` deletes all the same.

**A damaged package database.** `zpkg rollback` goes back to the generation before.

## What is checked, and by whom

Run on 25 Dec 2026, on Linux (x86_64) with the forge's Zig 0.17.0-p2:

| Run | Result | Judged by |
|---|---|---|
| `zig build test` | 187 of 187 on Linux (26 Dec), from a fresh cache; elsewhere the 8 about `/dev/trial` and `/proc` are skipped | RFC 8032 section 7.1 vectors; OpenSSL's signature over CPython's canonical JSON; a GNU tar 1.35 archive; 63 hostile archives by CPython; semver.org's precedence examples; ext2 and ext4 images by e2fsprogs. The rest are zpkg's own tests: client, edge cases, single rules, full disks, configuration that is due, power cuts, 400 random lives of a machine, 20,000 fuzz rounds; and an auditor's |
| `tools/tuf-conformance.sh WORKDIR` | 119 of 119 | theupdateframework/tuf-conformance v2.5.0 |
| `tools/end-to-end.py WORKDIR OPENSSL GNU_TAR` | 78 of 78 as a user, 77 of 77 as root (26 Dec) | OpenSSL verifies the signatures, GNU tar reads and rewrites the packages; over HTTP on the loopback; a tmpfs without blocks or without inodes |
| `zig build fuzz -- 120` | 2,151,000 rounds, clean | No panic, no leak, nothing written outside: archives, manifests, root metadata, JSON, keys, versions, dates, link targets, state slots, disk images |
| `tools/lives.py`, an auditor's | 80,145 lives, and 121,201 of one configuration file, clean (26 Dec, `199fd7b6`) | A disk of blocks that writes out of order, and a second implementation of what may be deleted |
| `tools/leftovers-real.py`, an auditor's | 1,488 lives, 8,092 power cuts, clean (26 Dec, `199fd7b6`) | A real ext4 under device-mapper, `e2fsck` |
| `zig build walk -- 240`, eight at once | 46,256 lives of a machine, clean (26 Dec) | Random operations on a simulated disk with power cuts, full disks and failed writes |
| `tools/differential.py JUDGE SECONDS` | Nothing taken that the other refuses; numbers in AUDIT.md | python-tuf, securesystemslib, CPython's tarfile, e2fsprogs |
| `tools/slow-server.py ZPKG WORKDIR` | Three requests, each over after 59 s | The single-threaded build for Zigix |

On 30 Dec 2026, after the signer's own machine and the drafted root: on Linux `zig build test` 202 of 202, `end-to-end.py`
164 of 164 as a user, `slow-server.py` 59 s each; on macOS 190 of 198, the 8 for Linux skipped, 139 of 139 without GNU tar and
the full disk, and conformance 119 of 119. `leftovers-real.py`, whose repository is made another way, has not run since.

The power-cut tests in `zig build test` cut a simulated disk.

### Inside Zigix

`tools/zpkg-test.py` in zigix-os boots Zigix under QEMU and does it all there: install over HTTP, a new kernel and
base system on trial, `confirm`, `rollback`, three starts nobody confirms and the fall back, and SIGKILL to QEMU in
the middle of upgrades, spread over the download and what comes after it. An update that is left alone has to
restart the machine by itself, and a confirmed one must not. With `--room-only` it fills the disk instead: an upgrade
has to say that there is no room and change nothing, and `gc` has to give all the room back. After a power cut in the
middle of `gc` the next one has to delete the rest. After such a cut run `e2fsck`; if it puts a file without a name into
`/lost+found`, delete that file. Without `--room-only` the disk is then damaged in one way after another, as listed
below. Run on 25 and 26 Dec 2026; x86_64 with KVM, aarch64 emulated:

| zigix-os | x86_64 | aarch64 |
|---|---|---|
| `65fb8aa6`, with zpkg `764bd882`: everything | 80 of 80, 6 cuts: 6 times the old system | 64 of 64, 2 cuts: 2 times the old system |
| the same: a full disk, then `gc`, and cuts in the middle of `gc` | 44 of 44, 6 cuts | 24 of 24, 2 cuts |
| `65fb8aa6`, with zpkg `199fd7b6`: everything, 2 cuts | 53 of 53, and 24 of 24 for the damage, in two runs | 64 of 64 |
| the same: many cuts | 144 of 144, 30 cuts: 30 old | 72 of 72, 12 cuts: 10 old, 2 new |
| `298a2eb`, with zpkg `c0abc977`: everything, 2 cuts | 64 of 64 | 64 of 64 |
| the same: 10 cuts | 88 of 88: 10 times the old system | 88 of 88: 10 times the old system |
| `729d6a9`, the same zpkg, an older kernel: everything, 2 cuts | 64 of 64 | 64 of 64 |
| the same: many cuts | 244 of 244, 43 cuts: 41 old, 2 new | 264 of 265, 42 cuts: 26 old, 16 new |
| `2d54344`, the same zpkg, a kernel before the write order below: everything, 2 cuts | 60 of 60 | 60 of 60 |
| `abf84f8`: 4 cuts, one right after the commit, one start from a damaged disk | 43 of 43 | 43 of 43 |
| `7efbfd2`: many cuts | 72 of 72, 24 cuts: 23 times the old system, once the new | 47 of 47, 10 cuts: 6 old, 4 new |

The last two rows are of earlier versions of zpkg and of the test.

**The one check that failed** was a 43rd cut on aarch64 that could not be made: the disk was full. Every cut upgrade
can leave its download and what it had unpacked, about 100 MB here, and zpkg deleted that only when told to, with
`zpkg gc`. It said `download failed`. The system was whole; after `gc` the same upgrade went through on a copy of that
disk. Now zpkg says that the disk is full, and names `zpkg gc` and `e2fsck`; and where the system vouches for the disk, `install`
and `upgrade` begin by deleting such leftovers. No released kernel does that yet, so there it does nothing so far. It has
been tested on simulated disks, and by an auditor on Linux's ext4 with the kernel's word made up; not inside Zigix, where
only a full disk and `gc` have run.

| Damage | What has to happen |
|---|---|
| The filesystem is marked as damaged | The loader writes nothing and starts the confirmed system |
| A state file has the blocks of another file | That file is untouched, the attempt is counted in the other state file |
| A state file is gone | The attempts are counted, then the confirmed system starts |
| An update's kernel cannot be started | The confirmed system starts at once |
| The loader hangs in a trial | The firmware restarts the machine within ten minutes, and the attempt was counted |
| An update's kernel panics or hangs | The kernel restarts the machine; after three starts, the confirmed system (needs the kernel's guard, see "Not supported") |
| The confirmed kernel is damaged | The system before it starts, and the state says so |
| Neither kernel can be started | The EFI partition's kernel starts |
| The newest state has an unknown version | The one before it counts, for the loader and for `zpkg` |

After each cut the machine started the old system or the new one, whole, and `zpkg verify` found every file as signed.

**The filesystem after a cut** is judged by `tools/zpkg_judge.py` in zigix-os. It knows every line that `e2fsck -fn` may
print, and any other is a failure; on filesystems damaged on purpose it is right in 15 of 15 cases. In the rows
of `298a2eb` and `729d6a9` it found nothing worse than blocks and inodes that are taken and nobody's, and files with blocks past their
size, and Zigix never mounted the disk read-only.

Kernels before zigix-os `1780a3d` could mark blocks of a file that was being written as free. They mounted the disk
read-only after 2 of 43 cuts on x86_64 and 2 of 14 on aarch64, up to `abf84f8`. The system then still runs and is the
old or the new one, but nothing can be installed or confirmed until `e2fsck` has run from another system.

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
  reach.** Each start of an update is counted before it begins, and after three the confirmed system starts. What
  has to restart the machine is the firmware's watchdog until the loader calls ExitBootServices, then the kernel,
  and `zpkg-init` once it runs. The kernel does it only if it has a guard for trials, which writes lines that begin
  with `[trial]` into its log when an update starts. With an older one, a kernel that panics or hangs stays
  stopped until somebody restarts the machine. With the guard:
  - a panic restarts the machine after some seconds, a CPU that stands still after about 65;
  - a disk that has not answered for 60 seconds counts as a hang; a slow one that answers does not;
  - a kernel that goes round in circles but still takes its timer's interrupts is not noticed;
  - on aarch64 the CPUs look after each other. Without a hardware watchdog, a hang before the second CPU runs, or
    of all CPUs at once, is not noticed, and somebody has to restart the machine. Zigix uses a hardware watchdog if it
    finds one, but that has not been tested.
- A zpkg that was killed while it deleted, on a machine that stays on, followed by another program's writes and then a power
  cut before zpkg has run again: the other program's file can then share blocks with a deleted name that has come back. zpkg flushes
  its deletions before its own writes; it cannot do that for others.
- Repairing the filesystem. Zigix's ext4 has no journal: after a power cut run `e2fsck` before `zpkg gc`.
- Writing to a disk that Zigix mounted read-only because a power cut damaged it. The generation still runs and
  `zpkg` says why it cannot write; `e2fsck` has to run from another system first.
- Host names inside Zigix: the tests there used an address.
- Building with Zig 0.16. Only what a boot loader takes, `src/boot.zig` and what it imports, builds with it.
- Windows.
