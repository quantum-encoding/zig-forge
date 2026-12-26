# zig_parquet

Reads and writes Apache Parquet files and Arrow IPC streams and files, in Zig without C or
other packages: a library, and the command line tool `zparquet`. It does not turn one into the
other.

The library has no input or output of its own. It takes the caller's allocator, reads from
memory or through a function that reads at an offset, writes to a `std.Io.Writer`, and compiles for freestanding targets
(64 bits, little endian).

## Library

```zig
const parquet = @import("zig_parquet");

const source: parquet.Source = .memory(bytes); // or .{ .size = n, .from = .{ .reader = ... } }
var file: parquet.File = try .open(gpa, &source, .{});
defer file.deinit();

// One column of one row group, a batch at a time.
var c = try file.column(group, leaf, .{ .batch = 4096 });
defer c.deinit();
while (try c.next()) |b| {
    // b.def and b.rep are the levels of all entries, b.values those that are not null.
    for (b.values.int64) |v| ...
}

// Rows, put together from the levels, each written as a JSON object.
var rows: parquet.Rows = try .init(gpa, &file, group, null, .{});
defer rows.deinit();
while (try rows.next(writer)) try writer.writeByte('\n');
```

`file.schema` has the columns with their types and levels, and `file.meta` is the footer as it
is in the file.

### Leaving things out

```zig
// Least and greatest values of a column chunk, nulls and NaN. Values are bytes, as PLAIN has
// them, but strings without their length.
const low = std.mem.asBytes(&@as(i64, 1000));
if (!(try file.bounds(group, leaf)).mayHold(low, null)) continue; // nothing from 1000 on

// The same for single pages, if the file has an index, and then only the pages wanted.
if (try file.pages(group, leaf)) |found| {
    var index = found;
    defer index.deinit();
    // index.pages[i] has first_row, rows and bounds
    if (index.mayHold(i, low, null)) var c = try file.columnPages(group, leaf, &index, i, i + 1, .{});
}

// Whether one value may be there. Reads 32 bytes.
if (try file.bloom(group, leaf)) |b| if (!try b.mayHold(parquet.Bloom.hash("name"))) continue;

// Rows from one in the middle on, by the page index where there is one.
var rows: parquet.Rows = try .initFrom(gpa, &file, group, null, row, .{});
```

Bounds are only given where the format defines how the values compare, and where the file says
that it has them in this order; the older `min` and `max` only for signed numbers and booleans.
NaN is no bound, and both zeros are equal. All of this is what the file says of itself. A file
that lies hides values or, with a wrong page index, gives the wrong rows, without an error.

### Writing

```zig
var w: parquet.Writer = try .init(gpa, out, &.{
    .{ .name = "schema", .num_children = 2 },
    .{ .name = "id", .type = .int64, .repetition = .required },
    .{ .name = "name", .type = .byte_array, .repetition = .optional, .logical_type = .string },
}, .{ .column = .{ .codec = .zstd } });
defer w.deinit();
try w.append(0, .{ .len = 3, .def = null, .rep = null, .values = .{ .int64 = &.{ 1, 2, 3 } } });
// Three entries, the second null: definition level 0, and no value.
try w.append(1, .{ .len = 3, .def = &.{ 1, 0, 1 }, .rep = null, .values = .{ .byte_array = &.{ "a", "c" } } });
try w.endGroup(); // as often as wanted: a row group is in memory until it ends
try w.finish(null);
```

Batches are the ones that the reader gives, so nested columns take definition and repetition
levels. There is nothing yet that makes levels from rows. `appendGroup` copies a row group of
another file.

### Arrow IPC

```zig
var s: parquet.ipc.Stream = try .init(gpa, reader, .{}); // any std.Io.Reader
defer s.deinit();
while (try s.next()) |batch| {
    const a = &batch.columns[0]; // by s.schema().fields[0]
    for (a.values(i64), 0..) |v, i| if (!a.isNull(i)) ...;
}

var f: parquet.ipc.File = try .open(gpa, &source, .{}); // batches in any order
defer f.deinit();
const batch = try f.batch(arena, 3);

var w: parquet.ipc.Writer = try .init(gpa, out, s.schema(), .{ .format = .file, .codec = .zstd });
defer w.deinit();
try w.batch(&batch);
try w.finish();
```

An `arrow.Array` is its buffers and children as the format has them, checked against each other,
and functions for strings, lists, unions, runs and dictionaries. If a file is in memory and not
compressed, the buffers are parts of it. To write, fill in arrays by hand; `Array.check` says
whether one is good, and the writer asks it.

## What it reads

- Physical types: all. Logical types: all of the format's LogicalTypes.md; GEOMETRY,
  GEOGRAPHY, VARIANT and BSON come as the bytes that they are. An annotation that
  does not fit its physical type is left out.
- Encodings: PLAIN, dictionary, RLE, BIT_PACKED levels, DELTA_BINARY_PACKED,
  DELTA_LENGTH_BYTE_ARRAY, DELTA_BYTE_ARRAY, BYTE_STREAM_SPLIT and ALP.
- Compression: Snappy, gzip, Zstandard, LZ4_RAW, and LZ4 with Hadoop's framing or without.
- Data pages of both versions, their checksums, and nested columns: lists and maps in the
  present form and the older ones that LogicalTypes.md describes.
- Statistics, page indexes, and Bloom filters.

- Arrow IPC: all types of the format 1.5, views and runs among them, dictionaries with additions
  and replacements, buffers compressed with LZ4 or Zstandard, both orders of bytes, and
  metadata of versions 4 and 5, also as before Arrow 0.15.

Not supported in reading: Brotli, LZO, encryption, and columns in other files. Each is an
error of its own, or `UnsupportedCodec`. So are tensors of Arrow. Size and geospatial statistics
are in `file.meta`, and nothing uses them.

## What it writes

- All physical and logical types, nested columns, and data pages of version 1 (default) or 2.
- Encodings: a dictionary while it makes a column smaller, then PLAIN; or by choice PLAIN, RLE
  for booleans, DELTA_BINARY_PACKED, DELTA_LENGTH_BYTE_ARRAY, DELTA_BYTE_ARRAY and
  BYTE_STREAM_SPLIT. Not ALP, which is a preview in the format.
- Compression: Zstandard (default), Snappy, gzip and LZ4_RAW.
- Statistics, page indexes, checksums, and Bloom filters by choice. Strings above 64 bytes are
  cut off in bounds. Files say how many NaN there are.
- Arrow IPC: the same as it reads, little endian, metadata version 5, and dictionaries before
  the batch that needs them.

Not supported in writing: tensors, encryption, sorting columns, size and geospatial statistics,
and the IEEE 754 order of columns. That the levels of columns in the same group of the schema
agree is the caller's part.

What DuckDB 2.0.1 makes of the files: `=` finds nothing in FLOAT16 columns and decimals of more
than 38 digits that have a Bloom filter, because it looks for FLOAT and DOUBLE there; for FLOAT16
the same was seen with a file by pyarrow. It does not read BYTE_STREAM_SPLIT of fixed-length
bytes or DELTA_LENGTH_BYTE_ARRAY of decimals.

## JSON

Decimals are strings, dates and times are ISO 8601, 64-bit integers are numbers with
all their digits, binary data is base64, NaN and infinity are the strings `"NaN"`,
`"Infinity"` and `"-Infinity"`, intervals are objects of months, days and milliseconds, and a map
is an array of `{"key":…,"value":…}`, because keys may repeat and need not be strings.
Durations are numbers.

## Files from strangers

Nothing in a file is taken for true. Sizes, offsets and counts are compared with what is
there, levels with the schema, and the columns of a row with each other.

- A footer above `footer_max` (64 MiB) is refused. It may take 33 times its size in memory.
- A page above `page_max` (256 MiB), compressed or not, is refused before memory is taken for
  it. Lower it if memory matters: a column holds one page, its dictionary (a page too, which
  takes up to eight times its size) and one batch.
- How many values a page says that it has costs nothing. But a small file can hold a great
  many rows, all the same: whoever reads all of them has to set a limit.
- Batches point into the page or the dictionary, so repeated strings are not copied.
- Arrow: metadata of a message up to 64 MiB, its body up to 1 GiB, also when decompressed, and
  dictionaries up to 1 GiB together; the options have other limits. A stream gets memory as its
  bytes arrive. The memory of dictionaries counts with their arrays. Here, too, a small batch
  can have any number of rows, if they are null or in runs.
- A row: views, runs, dictionaries and levels can show it the same values again and again. `Rows`
  and `arrow.writeRow` stop with `RowTooLarge` after 33,554,432 values, where 64 bytes of a
  string count as one more; `row_max` is another limit, and so is `--row-max` of the tool.
- All columns of a row group: `Rows` needs a page, a dictionary and a batch of each at the same
  time, and any number of columns can be the same bytes of the file. It stops with `MemoryMax`
  above 2 GiB; `Rows.initWith` and `--memory-max` take another limit. A program that opens many
  columns by itself has to count them itself.
- Column chunks, pages of an index and batches in the index of an Arrow file can lie over each
  other. To read all of a file can so take many times as long as its size suggests, and here, too,
  the reader has to set the limit. The dictionaries of an Arrow file, which `open` reads, have to
  be there once each, as the format says.
- `Array.check` does not look at indices into dictionaries. `lookup` does, and
  `arrow.Checker` for whole batches, looking at each array once.

It is stricter than Arrow C++ in some places. Files with wrong types in the Thrift structures,
missing required fields, or columns that disagree about their rows are refused here and read
there.

## Tool

```
zparquet schema FILE                     the columns, their types and levels
zparquet meta FILE                       the footer: row groups and column chunks
zparquet pages FILE                      the page index: rows, bounds and nulls of each page
zparquet cat [-s N] [-n N] [-c A,B.C] [--row-max N] [--memory-max N] FILE
                                         rows, one JSON object per line
zparquet check FILE                      decode everything, report the first error
zparquet rewrite [OPTIONS] FILE NEW      the same rows in a new file; --help has the options
```

`schema`, `cat`, `check` and `rewrite` also take Arrow streams and files, and know them by how
they begin.

## Tests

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
- `zig build bench` builds the measuring of speed: see below.

The tests passed on x86_64 Linux with Zig 0.17.0 (the forge's) and 0.16.0. Built for macOS, all
but the check of the tool passed on macOS 27.3.1 on Apple silicon. For RISC-V, and without an
operating system, the library has only been compiled.

## Speed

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
