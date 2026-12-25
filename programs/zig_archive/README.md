# zig_archive

Reads and writes tar archives (ustar, pax, GNU) and cpio archives (newc, the format of
initramfs), in Zig without C or other packages.

The library has no input, output or clock of its own. It works on the caller's
`std.Io.Reader` and `std.Io.Writer` in one pass, takes the caller's allocator, and compiles
for freestanding targets.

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

`archive.cpio.Reader` and `Writer` work the same way.

- **tar, reading:** v7, ustar, pax with global records, GNU with long names and numbers in
  base 256, star; sparse files in all four forms that GNU tar writes. Extended attributes are
  in `entry.records`.
- **tar, writing:** ustar, pax or GNU. What GNU tar 1.35 writes in these formats comes out the
  same, byte for byte, but for names of more than 100 bytes in pax, where the header's prefix
  is used if it is enough.
- **cpio:** 070701 both ways, 070702 with its sums reading. `.trailing = .join` reads the
  joined archives of an initramfs.
- **names:** `clean` refuses absolute names, ".." and NULs, `linkStays` tells whether a
  symbolic link leads out of the directory.

## What is refused

An archive that programs read differently is refused, not interpreted: `error.Ambiguous`,
`BadHeader` or `BadRecord`. That is stricter than GNU tar, libarchive and CPython:

- links, directories, devices and pipes whose header announces data (pax allows links that
  have their contents with them; such archives cannot be read);
- two long names, or two sets of pax records, for one entry, and a long name together with a
  `path` record;
- `path`, `linkpath`, `size` and `GNU.sparse.*` as global records;
- names with something behind a NUL, records and numbers with anything but what belongs there;
- an archive without its end mark (`allow_missing_end` takes it), and anything but zeros
  behind it (`.trailing = .leave` stops there).

Memory is bounded by `Limits`: names and records of one entry take at most 1 MiB, a map of a
sparse file 2^20 parts. Contents are never held. The library does not bound how large
the contents are: a sparse file may claim 2^63 bytes of zeros.

## Not supported

- Compression. Put `zig_inflate` or `zig_zstd` before or after.
- Writing sparse files as such: their holes are written as zeros.
- tar in several volumes, and pax with `hdrcharset`: names are bytes.
- cpio in the old binary and octal formats, and writing 070702.
- Making files from an archive. This library only judges names.

## Tests

`zig build test` runs the tests, and compiles the library for three freestanding targets.
Where the archives in `vectors/` are from: `vectors/README.md`. What was broken to see the
tests fail: `MUTATIONS.md`. The tests named "guarded" have every buffer beside a page that
faults when touched.

These need other programs (Linux; GNU tar 1.35):

- `tools/interop.sh`: CPython, libarchive, GNU tar and GNU cpio read what is written here.
- `tools/kernel.sh`: a Linux kernel in QEMU unpacks an initramfs written here.
- `tools/judge.py` and `tools/dump.zig` list an archive in the same form, to compare.

`zig build fuzz -Doptimize=ReleaseSafe` builds a fuzzer: `fuzz SECONDS SEED FILE...`.

Run on 25 December 2026 on x86_64 Linux with Zig 0.17.0-p2: 102 comparisons with other
programs, all the same; Linux 6.1 unpacked its initramfs as written; 288,192 damaged archives
without a finding. The unit tests also pass with Zig 0.16.0, and on macOS (arm64).
