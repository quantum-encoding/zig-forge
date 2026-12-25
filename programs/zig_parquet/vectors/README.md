# Where these files come from

`data.zig` lists them with the SHA-256 of their rows, as `zparquet cat` prints them, or with the
error. `tools/goldens.py` writes it, and says which files get in and who vouches for the rows.

## data/, bad_data/

Copies from https://github.com/apache/parquet-testing (Apache License 2.0), directories of the
same names, commit dd09f3582a7aa86ad6cc6d8445972c845b7b9698. Of the files that this library
should read, those up to 20,000 bytes and `alp_extended.zstd.parquet`; and two encrypted ones,
to be refused. `bloom_filter.xxhash` has lost its ending `.bin`, which this repository ignores.
`git checkout` of that commit and `cmp` show that they are unchanged.

## written/

Written by `tools/generate.py DIR 5 60` with pyarrow 27.0.0 and DuckDB 2.0.1: the types,
encodings, codecs and page versions that these can write. Files up to 12,000 bytes.

## arrow/

Copies from https://github.com/apache/arrow-testing (Apache License 2.0), commit
5a26d35785ff8761e56d79eebff971f6f737e18c. The directories with a version are those of
`data/arrow-ipc-stream/integration`, streams and files up to 12,000 bytes; `fuzz` has files of
`data/arrow-ipc-stream` and `data/arrow-ipc-file` up to 8,000 bytes that once broke Arrow C++.
`arrow.zig` lists them with the SHA-256 of their rows, or the error. `tools/goldens_arrow.py`
writes it, and compares them with the checkout. The rows are those of the JSON that lies beside
them there, and those that pyarrow 27.0.0 reads.

## damaged/

Files of the directories above with a few bytes changed, found by `tools/pick.zig` and
`tools/pick.py`: for each place in the source that refuses input a small file that gets there.
The names are the source file, the line at that time and a number. pyarrow refuses each of
them, too, or reads the same rows.
