# zig_delta

Makes and applies patches between two versions of a file, applies the patches of bsdiff 4, and
merges texts three ways as `git merge-file` does. In Zig, without C or packages from outside
this repository.

The library has no input, output or clock of its own. It takes the caller's allocator and
compiles for freestanding targets. The program `zdelta` makes it usable from a shell.

## Patches

```zig
const delta = @import("zig_delta");

const patch = try delta.diff(gpa, old, new, .{});

// Applying takes the patch in parts of any size, and reads the old file at any place.
var a: delta.Applier = try .init(gpa, old_file, .{ .expected = .{ .size = size, .hash = sha256 } });
defer a.deinit();
while (true) {
    const s = try a.apply(patch_part, out); // took s.in bytes, gave s.out
    if (s.done) break; // only now is the result right
}
```

- The old file is hashed before anything is taken from it, and the result before `done`.
- `expected` is what the result has to be, from somebody who is trusted, such as signed
  metadata. **Without it the patch itself says what is right**: that finds damage, not malice.
- Applying takes about 17 MiB, whatever the sizes are. `result_max` bounds the result.
- `delta.Bsdiff` applies patches that begin with `BSDIFF40`. They say nothing about the files
  they belong to, so give `expected` there above all.

[FORMAT.md](FORMAT.md) describes the format in full. `tools/reference.py` is a second
implementation of it. In short: the new file is made of parts of the old one that are nearly
the same, the differences to them, and new bytes. A model that looks at the old file predicts
the differences, which are mostly addresses that moved, and all goes through Zstandard.

## Merge

```zig
var r = try delta.text.merge(gpa, base, ours, theirs, .{ .style = .zdiff3, .ours = "main", .theirs = "topic" });
```

Styles `merge`, `diff3` and `zdiff3`; `.favor` for ours, theirs or both; marker size and
labels. `r.conflicts` is 0 if nobody has to look at it. Lines are compared by
`zig_core_utils/zdiff`.

## zdelta

```sh
zdelta diff OLD NEW PATCH
zdelta apply --sha256 HASH OLD PATCH NEW     # PATCH may be -, or one of bsdiff
zdelta apply --max-size BYTES OLD PATCH NEW  # 64 GiB without it
zdelta info PATCH
zdelta merge --diff3 OURS BASE THEIRS        # as git merge-file
```

`diff` applies each patch before it writes it. Results appear under their name only when they
are whole and right.

## Compared with others

Measured on 25 December 2026 on a rented VM (GCE e2-standard-4, x86-64, Debian 12), one program
at a time, once each, with `tools/compare.py zdelta CORPUS curl-src sqlite ripgrep go-arm64 node`;
zdelta built with `-Doptimize=ReleaseFast`. MiB is the peak of the whole process. Every result
was compared with the new file. zstd is 1.5.4, with `--long=31`; xdelta3 is 3.0.11 with `-e`.

| Files, size of the new one | With | Patch, bytes | Make, s | MiB | Apply, s | MiB |
|---|---|---:|---:|---:|---:|---:|
| curl 8.10.1 → 8.11.0, source as tar, 24.2 MB | zdelta | 205,134 | 3.6 | 228 | 0.50 | 11 |
|  | bsdiff 4.3 | 274,751 | 9.8 | 207 | 0.29 | 53 |
|  | zstd -19 --patch-from | 289,689 | 10.4 | 132 | 0.06 | 49 |
|  | xdelta3 -9 | 291,787 | 0.7 | 200 | 0.11 | 34 |
| sqlite3 3.47.0 → 3.47.1, x86-64, 1.9 MB | zdelta | 726,609 | 1.7 | 104 | 0.17 | 12 |
|  | bsdiff 4.3 | 753,107 | 1.8 | 20 | 0.25 | 12 |
|  | zstd -19 --patch-from | 682,354 | 1.8 | 56 | 0.02 | 11 |
|  | xdelta3 -9 | 840,251 | 0.8 | 148 | 0.07 | 11 |
| ripgrep 14.1.0 → 14.1.1, x86-64, 6.6 MB | zdelta | 1,397,252 | 6.7 | 133 | 0.83 | 13 |
|  | bsdiff 4.3 | 1,773,847 | 7.1 | 57 | 0.43 | 24 |
|  | zstd -19 --patch-from | 1,325,102 | 4.8 | 98 | 0.02 | 16 |
|  | xdelta3 -9 | 1,655,985 | 1.6 | 170 | 0.15 | 20 |
| `go` 1.23.3 → 1.23.4, ARM64, 12.9 MB | zdelta | 112,908 | 4.6 | 93 | 1.00 | 11 |
|  | bsdiff 4.3 | 220,504 | 5.4 | 112 | 0.13 | 30 |
|  | zstd -19 --patch-from | 667,940 | 8.0 | 110 | 0.03 | 28 |
|  | xdelta3 -9 | 950,546 | 1.4 | 192 | 0.13 | 26 |
| node 22.11.0 → 22.12.0, x86-64, 119.8 MB | zdelta | 6,605,533 | 79.1 | 819 | 8.96 | 18 |
|  | bsdiff 4.3 | 8,475,132 | 114.8 | 1008 | 2.83 | 238 |
|  | zstd -19 --patch-from | 10,086,630 | 87.9 | 319 | 0.26 | 230 |
|  | xdelta3 -9 | 11,972,111 | 17.5 | 248 | 1.64 | 86 |

In all five zdelta's patch is smaller than those of bsdiff and xdelta3: than bsdiff's by 4% to 49%.
**`zstd --patch-from` makes smaller ones for sqlite and ripgrep**, by 6% and 5%. Applying a zdelta
patch takes the least memory with large files, or as little as the best to within 2 MiB, and
**the most time in four of the five**: the model works through each byte that is part of a place with differences.

## Checked

On 25 December 2026, with the forge's Zig 0.17.0-p2:

| Run | Result | Judged by |
|---|---|---|
| `zig build test`, from a fresh cache | 33 of 33 on x86-64 Linux and ARM64 macOS; the core compiles for freestanding x86-64, ARM64 and RISC-V | Patches by bsdiff 4.3 and by `tools/reference.py`, files by bzip2 1.0.8, 165 merges by git 2.39.5 (`vectors/README.md`). Damaged input, with every buffer against a page that cannot be touched |
| `tools/compare.py`, the table above | All results right, bsdiff's patches applied by zdelta included | The files themselves |
| `tools/reference.py apply` on the whole sqlite3 patch | The same file | The second implementation |
| `tools/compare_merge.py ... random:9 60 2` | 35,182 merges, all the same | `git merge-file` 2.39.5 |
| `tools/compare_merge.py ... git.git 90 2`: files that both sides changed, in 539 merges of git's own history | 2,356 files, 59 of them not the same with default options; wherever both found no conflict, the text was the same | `git merge-file` 2.39.5 |
| `zig build fuzz`, `fuzz 90 SEED ...`, two seeds | 39,728 rounds: no panic, and no wrong result accepted | |
| `zig build partners`, `partners 45 SEED`, eight seeds (26 December) | 325,312 made-up bzip2 streams and bsdiff patches, none read otherwise; [AUDIT.md](AUDIT.md) | libbz2 1.0.8, and a model of bspatch that was itself compared with it |
| `tools/mutate.py` | 74 of 76 noticed | [MUTATIONS.md](MUTATIONS.md) |

The merges that differ come from the comparison of lines: git and GNU diff, whose way zdiff
goes, do not always find the same changes. That was looked into for the 44 that differed in an
earlier run: in each, `git diff` and GNU `diff` did not agree on the changes either.

Not run: Zigix, Linux on ARM64, and files of more than 120 MB, except for zeros.

## Not supported

- Making patches for bsdiff, and reading other formats (VCDIFF, courgette, git's pack deltas).
- Files larger than memory when a patch is made: it needs about seven times the old file, and up to
  100 MiB more (819 MiB for node above), and the old file must be smaller than 4 GiB. Applying
  has no such limit.
- Applying in place, over the old file.
- Looking into compressed files or archives: patches between those are about as large as the
  new file.
- Permissions, owners and names: `zdelta apply` makes a file with default permissions.
- bzip2 as a general decoder: one stream, no "randomised" blocks of bzip2 before 0.9.5.
- Merging binary files, renames and whole trees; `merge` drivers and attributes.
