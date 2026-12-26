# Vectors

`tools/make_vectors.sh OLD_SQLITE3 NEW_SQLITE3 DIR` makes all but `merges.answers` and `zeros.*`, on Debian 12.
`SHA256SUMS` has the hashes of the inputs, of what the bzip2 files decode to, and of
`merges.answers`.

| Files | What | Made by |
|---|---|---|
| `sqlite.old`, `sqlite.new` | 60,000 bytes from offset 500,000 of the program `sqlite3` 3.47.0 and 3.47.1 | sqlite.org; public domain |
| `sqlite.bsdiff`, `from-tiny.bsdiff`, `to-tiny.bsdiff` | Patches between those, and with a file of one byte | bsdiff 4.3 (Debian 4.3-23) |
| `idle.bsdiff`, `too-idle.bsdiff`, `copies-more.bsdiff`, `adds-more.bsdiff` | Patches with 1,000 and 1,001 controls that give nothing, and with more than the result has | CPython's `bz2` |
| `sqlite.zdelta`, `from-empty.zdelta`, `to-empty.zdelta` | Patches in the format of FORMAT.md | `tools/reference.py`, a second implementation in Python, with zstd 1.5.4 |
| `zeros.zdelta`, `zeros.bsdiff` | From 1 MiB of zeros and from one byte `x` to 512 MiB of zeros | `zdelta diff`, and bsdiff 4.3 |
| `too-long-run.bz2`, `too-long.bz2` | Blocks longer than the level in front allows | CPython's `bz2`, and one byte changed |
| Other `*.bz2` | Runs of every length, all bytes, several blocks, nothing | bzip2 1.0.8 |
| `merges.answers` | 15 chosen and 150 made-up merges, each in seven ways | `git merge-file` 2.39.5, through `tools/make_merges.py` |

`tools/reference.py` was written from FORMAT.md's rules by the same author as the library. It
finds mistakes in the code, not in the design.

The programs come from

- https://www.sqlite.org/2024/sqlite-tools-linux-x64-3470000.zip,
  SHA-256 `f095fdef1e8ed44ac1fbbd0b102a689535df81d7edc09bb451db84f21f90ad5a`
- https://www.sqlite.org/2024/sqlite-tools-linux-x64-3470100.zip,
  SHA-256 `15801d15306bb474d43d3af8c67d88ccc41b85f6c2e51a2578fe335b7b919077`
