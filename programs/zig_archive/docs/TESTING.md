# How zig_archive is tested

`zig build test` runs the tests, and compiles the library for three freestanding targets.
Where the archives in `vectors/` are from: `vectors/README.md`. What was broken to see the
tests fail: `MUTATIONS.md`. The tests named "guarded" have every buffer beside a page that
faults when touched.

These need other programs (Linux; GNU tar 1.35):

- `tools/interop.sh`: CPython, libarchive, Go, Info-ZIP, 7z, GNU tar and GNU cpio read what is
  written here.
- `tools/extract.sh`: `zarchive` makes the same files as GNU tar, GNU cpio, unzip and bsdtar,
  and these the same from archives of `zarchive`.
- `tools/kernel.sh`: a Linux kernel in QEMU unpacks an initramfs written here.
- `tools/judge.py`, `tools/judge.go` and `tools/dump.zig` list an archive in the same form, to
  compare.

`zig build fuzz -Doptimize=ReleaseSafe` builds a fuzzer: `fuzz SECONDS SEED FILE...`, and with
`-x DIR` before the seconds it extracts.

Run on 25 December 2026 on x86_64 Linux with Zig 0.17.0-p2: 283 comparisons with other programs
of what is written, and 43 of what is extracted, all the same; CPython and Info-ZIP read a ZIP
archive of 4.3 GB with 70,002 entries (`tools/make.zig large`); Linux 6.1 unpacked its
initramfs as written. Fuzzing without a finding: 571,264 damaged tar and cpio archives,
116,480 of ZIP, and 209,600 extracted. The unit tests also pass with Zig 0.16.0, and on
macOS (arm64).
