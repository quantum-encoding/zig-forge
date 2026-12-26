# zig_docx mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [PATTERN]]` breaks a copy of the code in one place at a time
and runs the tests on it. It switches off the checks that refuse input (`if (...) return error.X`)
in `zip`, `xml`, `docx`, `xlsx`, `docx_writer` and `zip_writer`, and makes the changes listed in
`tools/mutations.txt`.

Run on 26 December 2026 with the forge's Zig 0.17.0-p2, Debug, x86_64 Linux: **85 of 90 were
noticed**, three of them because the tests no longer end (300 s). `zip`, `docx_writer` and
`md_parser` ran again after their last change.

The five that no test notices:

- `zip:90`, fewer than 22 bytes: no end record is found in them.
- `zip:107`, a directory that starts behind the end: its end is refused on the next line.
- `zip:218` and `zip:222`, the limits of 256 MB for one entry and 1 GB for all: a test would have to
  unpack that much.
- `zip_writer:56`, an archive of 4 GB or 65,535 entries: the same.
