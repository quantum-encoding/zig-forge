# zedit

`zedit` is the text-editing core of a modeless terminal editor in pure Zig: a text buffer with
undo and redo that keeps every byte of the file as it was, and movement by grapheme cluster,
word and line. The editor program itself (`zedit`) is the next milestone and is not here yet.

The core (`src/core.zig`, module `zedit_core`) makes no OS calls and needs no libc; the caller
passes the allocator. It compiles for `x86_64-freestanding` and `aarch64-freestanding`.

## What the buffer promises

- **Bytes are kept.** The buffer never interprets text except to count `\n`. Invalid UTF-8,
  NUL, CRLF, lone CR and a missing final newline come back exactly as they went in.
- **Large files.** The text is a piece tree over blocks that never change. Edits, "which line
  is this" and "where does line N start" take logarithmic time plus a scan of at most 64 KiB.
- **Undo is by reference.** Undoing a large deletion moves descriptors, not text. The last
  100,000 actions are kept.
- **All or nothing.** An edit that runs out of memory leaves the text and history unchanged.
- **Movement** follows UAX #29 extended grapheme clusters, Unicode 17.0.0. A byte that is not
  part of well-formed UTF-8 is a unit of its own. A cluster is cut at 1,024 code points, so a
  file made of combining marks cannot stall a key press.

## Build and test

```sh
zig build test            # everything below; Zig 0.17.0, the forge's patched toolchain
zig build freestanding    # the core for the two freestanding targets
python3 -I tools/mutate.py <zig> <scratch dir>      # MUTATIONS.md
python3 -I tools/gen_unicode.py <dir of UCD files> > src/unicode_tables.zig
```

| anchor | source | sha256 | result |
|---|---|---|---|
| Unicode `GraphemeBreakTest.txt` 17.0.0 | <https://www.unicode.org/Public/17.0.0/ucd/auxiliary/GraphemeBreakTest.txt> | `e2d134d2…1793ec` | 766 of 766 lines, forwards and backwards, whole and cut into 1- and 2-byte pieces |
| Markus Kuhn's `UTF-8-test.txt` (CC BY 4.0) | <https://www.cl.cam.ac.uk/~mgk25/ucs/examples/UTF-8-test.txt> | `b51cfe9a…49c8c6` | 22,593 units, 380 refused bytes: the same as CPython 3.14.10's decoder, both directions |

The full hashes are checked by the test suite. `GraphemeBreakTest.txt` is © Unicode, Inc.,
under the [Unicode License](https://www.unicode.org/license.txt).
