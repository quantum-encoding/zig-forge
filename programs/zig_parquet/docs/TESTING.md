# How zig_parquet is tested

`zig build test` has the examples of the format's documents, pages put together by hand, and
the files of `vectors/`: from apache/parquet-testing, written by pyarrow and DuckDB, and
damaged ones. `vectors/data.zig` has the SHA-256 of the rows of each, or the error. A file only
got in where pyarrow reads the same rows or refuses it too, or where the rows were compared with
the description in the corpus. All of them are read again with batches and reads of other sizes,
with memory next to unreadable pages, cut short, and with each allocation failing, and are
written anew with seven sets of options and read. What the files say about their values, in
statistics, page indexes and Bloom filters, is compared with the values.

- `tools/generate.py` writes files with pyarrow and DuckDB, and `tools/compare.py` compares
  rows with what pyarrow reads. `tools/damaged.py` does so for damaged files.
- `tools/rewritten.py` writes files anew and asks pyarrow and DuckDB for the rows, and DuckDB
  with filters, for which it uses the bounds, indexes and Bloom filters. On 25 December 2026, 186
  files and seven sets of options: no row was other than in the original or missing, by pyarrow
  27.0.0 (1,225 files) and DuckDB 2.0.1 (1,136 files, 110,658 filters). The limits of DuckDB
  above are left out.
- `tools/compare_arrow.py` compares the rows of Arrow files with the JSON that arrow-testing has
  for them and with pyarrow; `tools/rewritten_arrow.py` lets pyarrow compare files written here
  with the originals. On 25 December 2026, of 182 integration files 348 comparisons agreed and
  none did not; 16 could not be made, for pyarrow 27.0.0 has no Python values for intervals of
  months and does not survive some unions. Of 260 files written anew in four ways, those that
  both sides read, 640 files, were equal.
- `zig build fuzz` builds the fuzzer, which damages files and reads them between guard pages.
  What can still be read is written, and read again.
- `tools/mutate.py` breaks the code in one place at a time: see MUTATIONS.md.
- `AUDIT.md` has what an audit by somebody else read, ran and found.
- `zig build bench` builds the measuring of speed: see [SPEED.md](SPEED.md).

The tests passed on x86_64 Linux with Zig 0.17.0 (the forge's) and 0.16.0. Built for macOS, all
but the check of the tool passed on macOS 27.3.1 on Apple silicon. For RISC-V, and without an
operating system, the library has only been compiled.
