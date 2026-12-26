# Audit of zig_xlsx

26 December 2026, by a session that did not write the code, from commit `49ec5694`. Zig 0.17.0 with
the forge's patches, x86_64 Linux. No program of this repository links the library.

## Read

All of `src/`, asking what somebody can do who writes the workbook, and where a value can get lost or
land in another place without a word.

## Found and mended

| | What | Mended |
|---|---|---|
| shown | A row whose only cell is in column XFD got 16,383 blanks: 41 KB gave 2.0 GB of memory and 655 MB of JSON | At most 32 Mi blanks, `TooLarge` |
| shown | One long shared string in many cells: 42 KB gave 1.6 GB of JSON | At most 1 GiB of text |
| shown | A part was unpacked again for every sheet that names it | At most 2 GiB unpacked |
| shown | Text with entities took time in the square of its length, number formats times cell styles | In proportion |
| shown | A string or cell that opens inside a text: a panic, and a read out of bounds in the wasm module | What was open before is dropped |
| read | Lengths in the zip directory were added in 16 bits: an overflow | Added in `usize`; a red test |
| shown | CDATA was dropped, or its tail became the text | Read |
| shown | Rows out of order, or without a number, landed at wrong numbers | They land where the reference says |
| shown | The boolean `true` read as false; a shared index with spaces, or with no string, as an empty cell | Read; no string is an error |
| shown | A cell's reference was not seen after 32 attributes, over a line end or behind `q:r`: another column | Seen |
| shown | UTF-16 read as no rows; bytes that are not UTF-8 were copied into the JSON | Read; an error |
| shown | Parts were looked for under fixed names, and targets with `.` or `..` not found | Found through the relationships |
| shown | Two entries of one name, and an end record inside the comment: other readers read other data | Refused |
| shown | The converter gave a damaged or missing sheet as an empty one, and leaked when memory ran out | An error; no leak |
| read | When memory ran out while the workbook was read, sheets could be left out | An error; every allocation is made to fail in a test |
| shown | The program ended with 0 after every error, wrote to standard output if `-o` could not be opened, did not notice a full disk or an unknown `-s`, and wrote one key twice with `--headers` | See `README.md` |
| shown | Dates past the year 9999 in the 1904 system | Stay numbers |
| shown | A part that breaks off read as a shorter one | An error |

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache, Zig 0.17.0-p2 and 0.16.0 | 70 of 70 |
| The tests of `src/attack_tests.zig` on the old source | 17 of the first 18 fail |
| `tools/compare.py`, 8 seeds, 60 s each after the last change | 59,878 workbooks, all as openpyxl 3.0.9 reads them |
| `zig build fuzz`, 6 seeds, 600 s each | 4,018,225 workbooks, 906,817 of them read, no failure |
| `zig build wasm-test`, Node 22 | 6 of 6 |
| `tools/mutate.py` | 42 of 45 noticed, see `MUTATIONS.md` |
| `zig-lens --strict` | clean |

The fuzz run was made before the last two changes: of two number formats with one id the later counts,
as in openpyxl, and the compiler-dependent mapping of errors in `convert.zig`.

## What to know

- A part of 512 MiB that is full of values still takes several times as much memory. Who reads files of
  strangers should limit the memory of the process.
- `compare.py` leaves out what openpyxl is known to read differently: styles anywhere but in
  `xl/styles.xml`, elements with unknown attributes, and two cells of one reference.

## Not looked at

The decompressor (`zig_inflate`), and values against Excel itself.
