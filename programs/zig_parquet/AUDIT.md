# Audit of zig_parquet

26 December 2026, by a session that did not write the code, from commit `14ea9efb`. Zig 0.17.0 with
the forge's patches, x86_64 Linux. No program of this repository uses the library.

## Read

All of `src/`, asking what somebody can do who writes the file, or the values that are written.

## Found and mended

| | What | Mended |
|---|---|---|
| shown | `zparquet pages` with a UUID column whose bound has fewer than 16 bytes: a panic in `ReleaseSafe`, and in `ReleaseFast` up to 16 bytes from behind the bound in the output. The file has 116 bytes | Written as base64 |
| shown | A decimal without bytes, in a value or a bound: `Bounds.mayHold` read outside of it | It is 0 |
| shown | The writer left decimals without bytes out of its bounds, though they are read as 0: a filter could pass over their rows | They count as 0 |
| shown | An Arrow file whose index and message disagree about the length of the metadata: the values were read from a shifted place | `InvalidMetadata`. 343 files of arrow-testing and `vectors/` read as before |
| shown | 200 columns that are the same page, 10 KB: 12.9 GB for the first row | `Rows` stops at 2 GiB, or at another limit |
| shown | One row that does not end for minutes: 4,000 columns of nothing in a list (136 KB), very long names (16 MB), an Arrow field with 65,536 entries of metadata (525 KB) | They count toward `row_max`: 1.5 s at most |
| shown | An Arrow file of 22 KB whose index names one dictionary 200 times: 24 s to open | Refused, 0.2 s |
| shown | Levels that contradict those of the columns around them gave nulls | `ColumnsDisagree` |

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache, Zig 0.17.0-p2 and 0.16.0 | 118 of 118 |
| Made-up Parquet files, compared with what they were made from and with pyarrow 27.0.0, 2,400 s | 1,404,661, all the same |
| The same with one number bent | 351,372 refused by both, 183,174 the same, 72,920 refused only here, 15,873 only by pyarrow, none with other rows |
| Arrow files and streams of pyarrow, 900 s after the last change | 191,009, all the same |
| The same with one number bent | 525,447 refused by both, 482,469 the same, 29,134 refused only here, 43,689 only by pyarrow, none with other values |
| `zig build fuzz`, 14 seeds, 900 s each | 5,804,336 rounds, 1,063,006 files still read, 1,042,668 of them written anew and read again, no failure |
| `tools/mutate.py` | 354 of 356 noticed, see `MUTATIONS.md` |
| `zig-lens --strict` | clean |

Pyarrow alone refuses bit-packed runs and deltas that have more than their page needs, and unions whose
offsets go back. A longer run before the last change of the Arrow reader found the lengths that disagree. It
also had batches of metadata version 4 in files of version 5, where pyarrow shows values that were not
written; they are read here as they were written.

## What to know

- Reading all of a file can take many times as long as its size suggests: chunks, pages and batches can lie
  over each other, and each is checked for itself. `README.md` says so. The caller has to set the limit.
- What `DELTA_BYTE_ARRAY` gives can grow by the square of its size. That is the format's; a batch has a limit.
- Bounds and Bloom filters are what the file says. A wrong file can hide rows from a reader that uses them.

## Not looked at

The scripts in `tools/`, the benchmark, encryption (refused), and big-endian machines.
