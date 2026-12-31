# Speed of zig_db

## Version 0.2.0 against 0.1.0

Same benchmark source, seven interleaved runs each, medians with the range in brackets. Intel
i7-11800H, Linux, ext4 on NVMe, load average about 2, ReleaseFast, Zig 0.17.0.

| | 0.1.0 | 0.2.0 |
|---|---|---|
| begin read, one get, end | 0.23 us [0.23 to 0.28] | **shared (default) 1.31 us** [1.26 to 1.53]; exclusive 0.32 us [0.31 to 0.35] |
| empty write transaction | 0.06 us | **shared 0.97 us** [0.96 to 1.1]; exclusive 0.14 us |
| random gets, one read transaction | 1.06M/s [0.95M to 1.06M] | 1.00M/s [0.95M to 1.06M] |
| range scan | 20.1M/s [14.5M to 20.3M] | 18.5M/s [18.2M to 19.8M] |
| sequential puts, 10k per commit | 1.22M/s [0.86M to 1.60M] | 1.42M/s [1.25M to 1.62M] |
| one put per commit, `fsync`, p50 | 2.09 ms [2.03 to 3.02] | 2.05 ms [2.02 to 2.10] |
| vector exact scan i8, 10k x 384, p50 | 1.47 ms | 1.51 ms |
| BM25, 3-term query, p50 | 0.22 ms | 0.21 ms |

Sharing the file costs about a microsecond per transaction, for the locks; `.exclusive` avoids
nearly all of it. Gets and scans have medians 6% and 8% lower, inside the spread of the runs. On macOS
(heavily loaded machine, five pairs) a shared read transaction took 3.6 us against 0.54, and a
commit with plain `fsync` 0.124 ms against 0.107 at the median. A writable open does two
`fsync`s and writes the pages of the last commit once more.

## Version 0.1.0 on macOS

Apple M5 Max, macOS 27.2, ReleaseFast, Zig 0.17.0, on a shared machine (load average 15 to
25 during the runs), APFS file in `$TMPDIR`. Darwin's `fsync` only hands data to the drive;
`F_FULLFSYNC` makes the drive flush its cache, and is what `commit()` uses by default.

| | |
|---|---|
| sequential puts, 10k per commit | 884k puts/s |
| random puts, 10k per commit | 860k puts/s |
| random gets, one read transaction | 523k gets/s (200k keys, 35 MiB file) |
| range scan | 13.9M entries/s |
| one put per commit, `F_FULLFSYNC` | 209 commits/s, p50 4.1 ms, p99 11.3 ms |
| one put per commit, `fsync` | 5019 commits/s, p50 0.11 ms, p99 2.0 ms |
| vector search, 10k x 384 dims, k = 10 | f32 p50 13.4 ms; i8 p50 4.8 ms |
| `compact` after deleting 90% of 200k keys | 65.8 to 8.4 MiB in 57 ms (`fsync`) |
| BM25, 20k docs x 60 words, 3-term query | p50 0.40 ms, p99 7.3 ms |

The crash-recovery soak (`zig build fuzz -- --seed 100000 --seeds 300 --ops 50000`):
15M operations, 1.17M commits, 145k power losses, 44k bit flips; 0 data loss, 0
undetected corruption (x86_64 Linux, 25 December 2026).
