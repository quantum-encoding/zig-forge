# zig_archive

Reads and writes tar archives (ustar, pax, GNU), cpio archives (newc, the format of initramfs)
and ZIP archives (with ZIP64 and Zstandard), and makes files from them safely. In Zig, without
C or other packages. `zarchive` is a small command line tool on top.

The formats have no input, output or clock of their own. They work on the caller's
`std.Io.Reader` and `std.Io.Writer`, take the caller's allocator, and compile for freestanding
targets. Only `extract` works on files, through `std.Io`.

```zig
const archive = @import("zig_archive");

var r: archive.tar.Reader = .init(gpa, input, .{});
defer r.deinit();
while (try r.next()) |entry| {
    // entry.name is what the archive says. Before anything is made with it:
    var buf: [archive.names.path_max]u8 = undefined;
    const path = try archive.names.clean(&buf, entry.name);
    try r.stream(output); // or read(buf), and skipHole() for sparse files
}

var w: archive.tar.Writer = .init(gpa, output, .{ .format = .pax });
defer w.deinit();
try w.add(.{ .name = "hello", .mtime = .{ .sec = now } }, "contents");
try w.begin(.{ .name = "large", .size = size }); // and then write(...) until there are `size`
try w.finish();
```

`archive.cpio.Reader` and `Writer` work the same way. ZIP has its directory at the end, so its
reader takes a function that reads anywhere:

```zig
var z: archive.zip.Reader = try .init(gpa, .fixed(&bytes), .{}); // or .{ .ctx, .size, .readAt }
defer z.deinit();
if (try z.find("word/document.xml")) |entry| {
    const data = try z.readAlloc(gpa, entry, 16 << 20); // or zip.Contents.open and read(buf)
}

var w: archive.zip.Writer = .init(gpa, output);
defer w.deinit();
try w.add(.{ .name = "hello", .mtime = now }, "contents");
try w.begin(.{ .name = "large", .method = .zstd }, null); // write(...), and then
try w.end();
try w.finish("comment");
```

And to make files:

```zig
var x: archive.extract.Extractor = .init(gpa, io, dir, .{});
defer x.deinit();
try x.addTar(&r); // or addCpio, addZip
try x.finish();
```

- **tar, reading:** v7, ustar, pax with global records, GNU with long names and numbers in
  base 256, star; sparse files in all four forms that GNU tar writes. Extended attributes are
  in `entry.records`.
- **tar, writing:** ustar, pax or GNU. What GNU tar 1.35 writes in these formats comes out the
  same, byte for byte, but for names of more than 100 bytes in pax, where the header's prefix
  is used if it is enough.
- **cpio:** 070701 both ways, 070702 with its sums reading. `.trailing = .join` reads the
  joined archives of an initramfs.
- **ZIP:** stored, deflated and Zstandard (method 93) entries, ZIP64, data descriptors, names in
  UTF-8, in Info-ZIP's field for them and in code page 437; times of Unix, NTFS and MS-DOS.
  The writer takes contents that are all there, or a stream of unknown length.
- **names:** `clean` refuses absolute names, ".." and NULs, `linkStays` tells whether a
  symbolic link leads out of the directory.

## Making files

`extract` opens every directory relative to the one before it, without following a link, and
makes everything relative to such a handle. What is in the directory already, or put there
meanwhile, cannot lead it elsewhere.

- Files are created, never opened to be written over. A name that is taken is an error, or
  with `.existing = .replace` it is removed first. Directories are shared.
- Symbolic links are made at the end, and only those that stay below the directory
  (`.links = .any` makes all; nothing is extracted through them in either case).
- A hard link has to lead to a regular file below the directory.
- Devices, pipes and sockets are an error or skipped, never made. Setuid, setgid and sticky
  bits are dropped, owners are not set, and the umask applies.
- Entries, the depth of a name, bytes of one file and of all, names to be remembered, and how
  much larger than the archive the files get, are bounded; `extract.Options` has the numbers.

An error stops it. What was made before stays, the file in the making does not.

## zarchive

    zarchive list    [-v] FILE
    zarchive test    FILE
    zarchive extract [-C DIR] [--replace] [--skip-special] [--any-links]
                     [--max-size BYTES] [--max-ratio N] FILE
    zarchive create  FILE PATH...

It reads tar, cpio and ZIP, the first two also compressed with gzip, zstd or xz, whatever the
file is called. `create` goes by the name: .tar .tar.gz .tgz .tar.zst .cpio .cpio.gz .cpio.zst
.zip. It takes files, directories and symbolic links; owners are 0, and the names of a file
with several are separate files.

## What is refused

An archive that programs read differently is refused, not interpreted: `error.Ambiguous`,
`BadHeader` or `BadRecord`. That is stricter than GNU tar, libarchive and CPython:

- links, directories, devices and pipes whose header announces data (pax allows links that
  have their contents with them; such archives cannot be read);
- two long names, or two sets of pax records, for one entry, and a long name together with a
  `path` record;
- `path`, `linkpath`, `size` and `GNU.sparse.*` as global records;
- sparse files whose header has not the magic that belongs to them, whose map has ended and is said
  to go on, or whose records are not all there or do not agree: GNU tar and others then find
  different entries;
- a prefix in a header of GNU's or without a magic, which only some programs put before the name;
- `path`, `linkpath` or `size` as an empty record, and anything but zeros behind the records of an
  entry, where CPython reads on;
- cpio archives that have both entries with a sum (070702) and without: GNU cpio passes over those
  that are not of the first one's kind;
- names with something behind a NUL, records and numbers with anything but what belongs there;
- an archive without its end mark (`allow_missing_end` takes it), and anything but zeros
  behind it (`.trailing = .leave` stops there).

And of ZIP archives:

- those with entries that share bytes, with each other or with the directory;
- entries where the local header, or the descriptor behind the data, says something else than
  the directory: method, sizes, CRC-32, name, Info-ZIP's other name, or the flags for
  encryption and UTF-8;
- those where Info-ZIP's other name is not a way to read the bytes of the name: some programs go by
  the one, some by the other;
- those with two end records or two directories to choose from, or two of the same extra field
  where it matters;
- contents whose size or CRC-32 is wrong, or with more behind them;
- anything behind the archive (`allow_trailing` takes it). Something before it is fine, as in
  programs that unpack themselves.

The local header is read when an entry is opened, as `extract` does with each, directories too. A list of
`entries` alone is what the directory says.

A name that is there twice is an error from `find`. `unlisted` tells how many bytes before the
directory belong to no entry; the directory does not mention those, and some programs that read
from the front would.

For tar, memory is bounded by `Limits`: names and records of one entry take at most 1 MiB, a map of a
sparse file 2^20 parts. Contents are never held. The library does not bound how large
the contents are: a sparse file may claim 2^63 bytes of zeros. `extract` does. For ZIP,
`zip.Options` bounds the directory and the window of Zstandard.

## Not supported

- Compression of tar and cpio within the library. Put `zig_inflate` or `zig_zstd` before or
  after, as `src/main.zig` does.
- ZIP from a pipe, encrypted, in several files, or with other methods than 0, 8 and 93;
  changing an archive; Unix owners in ZIP.
- Extracting on Windows, and extended attributes, owners and devices anywhere.
- Writing sparse files as such: their holes are written as zeros.
- tar in several volumes, and pax with `hdrcharset`: names are bytes.
- cpio in the old binary and octal formats, and writing 070702.

## Tests

`zig build test` runs the tests, and compiles the library for three freestanding targets.
Where the archives in `vectors/` are from: `vectors/README.md`. What was broken to see the
tests fail: `MUTATIONS.md`. The tests named "guarded" have every buffer beside a page that
faults when touched.

These need other programs (Linux; GNU tar 1.35):

- `tools/interop.sh`: CPython, libarchive, Go, Info-ZIP, 7z, GNU tar and GNU cpio read what is
  written here.
- `tools/extract.sh`: `zarchive` makes the same files as GNU tar, GNU cpio, unzip and bsdtar,
  and these the same from archives of `zarchive`.
- `tools/kernel.sh`: a Linux kernel in QEMU unpacks an initramfs written here.
- `tools/judge.py`, `tools/judge.go` and `tools/dump.zig` list an archive in the same form, to
  compare.

`zig build fuzz -Doptimize=ReleaseSafe` builds a fuzzer: `fuzz SECONDS SEED FILE...`, and with
`-x DIR` before the seconds it extracts.

Run on 25 December 2026 on x86_64 Linux with Zig 0.17.0-p2: 283 comparisons with other programs
of what is written, and 43 of what is extracted, all the same; CPython and Info-ZIP read a ZIP
archive of 4.3 GB with 70,002 entries (`tools/make.zig large`); Linux 6.1 unpacked its
initramfs as written. Fuzzing without a finding: 571,264 damaged tar and cpio archives,
116,480 of ZIP, and 209,600 extracted. The unit tests also pass with Zig 0.16.0, and on
macOS (arm64).
