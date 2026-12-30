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

## Tests

`zig build test` runs the tests. [docs/TESTING.md](docs/TESTING.md) has every run, who judged it, and what was tried
inside Zigix.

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
