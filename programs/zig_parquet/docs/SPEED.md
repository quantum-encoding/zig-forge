# Speed of zig_parquet

Reading whole files, one thread, 4 million values in each (a million rows of five columns in the
mixed ones), the best of five rounds. Measured on 25 December 2026 on a Google Cloud
c4d-standard-8 (AMD EPYC 9B45, Debian 12) with `zig build bench -Doptimize=ReleaseFast
-Dcpu=x86_64_v3` and `taskset -c 2 python tools/speed.py BENCH DIR`. A second run was within 5%.

| File | MB | zig_parquet | pyarrow 27.0.0 | DuckDB 2.0.1 |
|---|---|---|---|---|
| int64 plain | 32.0 | 2.1 ms | 2.5 ms | 8.1 ms |
| int64 dictionary | 5.1 | 4.2 ms | 4.4 ms | 8.7 ms |
| int64 dictionary, 10% null | 5.2 | 13.4 ms | 14.8 ms | 18.0 ms |
| int64 delta | 3.6 | 5.7 ms | 4.5 ms | 7.7 ms |
| double split | 32.0 | 6.2 ms | 4.2 ms | 11.3 ms |
| strings dictionary | 5.1 | 4.4 ms | 37.4 ms | 8.5 ms |
| strings plain | 46.3 | 6.8 ms | 34.2 ms | 18.2 ms |
| lists of int32 | 5.5 | 7.2 ms | 11.4 ms | 16.3 ms |
| mixed, snappy | 14.1 | 13.6 ms | 33.5 ms | 18.0 ms |
| mixed, zstd | 8.2 | 24.5 ms | 29.9 ms | 24.6 ms |
| mixed, gzip | 9.2 | 103.8 ms | 45.6 ms | 43.6 ms |
| mixed, lz4 | 14.1 | 13.5 ms | 26.4 ms | 20.4 ms |

It is faster than both with strings, lists, Snappy and LZ4, and slower with gzip, where it takes
2.3 times as long, and than pyarrow with DELTA_BINARY_PACKED and BYTE_STREAM_SPLIT. The three do
not do the same: pyarrow builds arrays of whole columns, zig_parquet gives batches that are gone
with the next one, and DuckDB adds the values up. Writing and Arrow IPC were not measured.
