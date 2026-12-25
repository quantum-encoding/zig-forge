# Moving the forge's other readers here

A plan. Nothing outside this directory was changed for it. In the order in which it is worth
doing; each step can be made and undone alone.

| Program | Has | Would use |
|---|---|---|
| `programs/zig_xlsx` | `src/zip.zig` (344 lines), read only | `zip.Reader` |
| `programs/zig_docx` | `src/zip.zig` (324), `src/zip_writer.zig` (210) | `zip.Reader`, `zip.Writer` |
| `zig_core_utils/zunzip`, `zzip` | `zunzip/src/zip.zig` (794), read and write | `zip`, `names`, perhaps `extract` |
| `zig_core_utils/ztar` | `src/format.zig` (791), parts of `src/extract.zig` | `tar` |
| `programs/zpkg` | `src/tar.zig` (260) | stays as it is |

## zig_xlsx, then zig_docx

Both hold the file in memory and read stored and deflated entries. With the library they also
get ZIP64, and its comparison of local headers with the directory. The steps:

1. `zip.zig` becomes a thin layer with the same functions (`openFromMemory`, `findEntry`,
   `extract`, `close`) over `zip.Reader.init(gpa, .fixed(&data), .{})`, `find` and `readAlloc`,
   so that no caller changes. `find` refuses two entries of one name. `zig_docx` refuses them
   when it opens the file: keep that check in the layer.
2. Each program gives `readAlloc` its largest entry as `max`. `zig_docx` also has a limit for
   all entries together, which stays in the layer. `zig_xlsx` has none and should get both.
3. Run the program's tests, and its archives by LibreOffice and Excel through both readers.
   What is refused only by the new one is to be looked at, one by one, before the switch. Set
   `allow_trailing` if such files turn up.
4. `zip_writer.zig`: `Writer.add` with `.method = .deflate`. The bytes will differ, so tests
   that compare whole files need new goldens. For the same bytes from run to run give no
   `mtime`: the date is then 1 January 1980.
5. `zig_docx` is linked by other repositories. Its row in `libs.toml`, and that of
   `zig_pdf_generator`, which imports it, need `programs/zig_archive`, `programs/zig_inflate`
   and `programs/zig_zstd` in `sources`, and the consumers' `release.toml` have to follow. Look
   at the size of the archive too, and at that of the WebAssembly of `zig_xlsx`: Zstandard
   comes along with `zip.zig`.

## zunzip and zzip

The library was written after `zip.zig` there and refuses all that it refuses, and more: it
compares descriptors, the flag for UTF-8 and Info-ZIP's other name as well. What the tools need and the library lacks:

- copying an entry without unpacking it (`copyRaw`), and local extra fields (`localExtra`,
  `keptFields`), with which `zzip` changes archives;
- writing extra fields of the caller's.

These belong into the library first, with tests, and then the tools' `zip.zig` can go. Their
messages and exit codes are compared with Info-ZIP's, so their own tests decide.

## ztar

Its reader follows GNU tar in going on after damage, in global state (`globals`) and in
messages about blocks. The library stops at the first error on purpose, and refuses what GNU
tar interprets. So the header's fields, pax records and sparse maps could be shared, but not
the loop around them. Worth it only when either is changed for another reason. Until then a
finding in one is to be looked for in the other.

## zpkg

Leave it. It takes one narrow form of ustar and refuses everything else, which is what a
package manager wants, and it is a quarter as long. Its tests can use this library as another
judge.
