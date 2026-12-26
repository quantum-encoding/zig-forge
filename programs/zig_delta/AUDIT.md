# Audit of zig_delta

26 December 2026, by a session that did not write the code, from commit `3ea7c427`. Zig 0.17.0 with
the forge's patches, x86_64 Linux.

## Read

All of `src/`, asking what somebody can do who writes the patch, or one of the texts of a merge.

## Found

Nothing that reads or writes outside of memory or of the old file, accepts a wrong result, or takes
time out of proportion to its input and output. New are the partner fuzzer and `zdelta apply --max-size`.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache, Zig 0.17.0-p2 and 0.16.0 | 33 of 33 |
| `tools/partners.zig`, eight seeds | 325,312 cases, none differ: 243,984 bzip2 streams against libbz2 1.0.8, 81,328 patches of bsdiff against a model of bspatch |
| The model against bspatch 4.3 as its author published it | 1,500 patches, all the same |
| `tools/fuzz.zig`, four seeds, 150 s each | 306,845 rounds, no panic, no wrong result accepted |
| `zdelta diff` and `tools/reference.py apply` | 300 made-up pairs of files, all the same |
| `tools/compare_merge.py`, made-up texts | 77,798 merges, all as `git merge-file` |
| `tools/mutate.py` | 74 of 76 noticed; the two others are explained in `MUTATIONS.md` |
| `zig-lens --strict` | clean |

`tools/partners.zig` puts bzip2 blocks together from random tables, symbols and origins and gives them the
checksum of what libbz2 reads, so that they are read to the end. What libbz2 takes and this refuses are
tables with more codes than there can be, and the "randomised" blocks that the README names.

## Time and memory

With `ReleaseFast`, files of 4 MB made to be hard (zeros, short periods, Fibonacci words, random bits,
runs of growing length): `diff` 2.7 s and 106 MB at most, `apply` 0.7 s and 11 MB. Merging three texts of
200,000 one-letter lines: 7 s, `git merge-file` 2.4 s.

**A small patch can make a very large file**: 142 bytes make 512 MiB of zeros, in 5.4 s. The size stands in
the patch's header and is compared with `result_max` before anything else is done, but `result_max` is
2^62 unless it is set. Whoever takes patches from strangers should give `expected`, or `result_max`.
`zdelta apply` had no limit;
it has `--max-size` since, 64 GiB unless it is given, which counts with `--sha256` too.

## Not looked at

32-bit and big-endian targets, files of more than 512 MiB, and the lines' comparison itself, which is
`zig_core_utils/zdiff`.
