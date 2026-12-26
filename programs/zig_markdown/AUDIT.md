# Audit of zig_markdown

26 December 2026, by a session that did not write the code. Zig 0.17.0 with the forge's patches,
x86_64 Linux. No other program of the forge uses the library.

## Read

All of `src`, asking what somebody can do who writes the document: run a script in a reader's page,
write to a terminal, hide where a link goes, or cost more time and memory than the length allows.

## Found and mended

Each has a test that failed before.

| What | Mended |
|---|---|
| Terminal and text: some 4,000 invisible characters came out, though the README said that none do. Among them are the variation selectors 17 to 256, which can carry hidden text | What Unicode calls Default_Ignorable is left out, or shown in code; what scripts and emoji need stays |
| Terminal: an address was cut after 500 bytes, so `http://good.example:000…@evil.example/` did not show its host | The host, from the last `@` on, is always shown whole |
| `zmarkdown --raw-html=x`, `--color=x` and `--width=x` went on without the option and ended with 0 | An error, and 2 |

## Run

| What | Result |
|---|---|
| `zig build test`, empty caches, Zig 0.17.0-p2 and 0.16.0 | 28 of 28, and 9 runs of the program |
| `tools/spec.sh` | 652, 672, 23, 30 and 26: all |
| `tools/page.mjs`: raw HTML left out, escaped and sanitized, in jsdom, with DOMPurify | 1,552,500 documents before the mending and 933,000 after it, none bad |
| `tools/points.py`: 1,112,063 characters in 20 places | none comes out that should not |
| `tools/fuzz.zig` | 2,738,749 documents before, 1,486,877 after, no failure |
| `tools/scaling.zig`, and 110 other shapes in 7 kinds of output, at 250 KB and 2 MB | in proportion |
| Documents of 256 MiB, 17 shapes that grow most | no overflow; the largest output was 9 times the input |
| `tools/compare.py` with cmark 0.31.2 and cmark-gfm 0.29.0.gfm.13 | 426 of 6,540,000 and 7,831 of 4,270,000 differ in a way that is not on its list. Some 40 were read: places where cmark leaves its specification, or how addresses without marks end. None is about safety |
| `tools/mutate.py` | 117 of 120 noticed; see MUTATIONS.md |
| `zig-lens --strict` | clean |

## Good to know

- A thematic break of four bytes takes a line of the terminal: 75 times its length at 100 columns.
- A document may take 70 times its length in memory.
- `.filter`, `.keep` and `any_scheme` are not safe, as the README says.

## Not run

A real browser (jsdom follows the HTML standard's parser), macOS and Windows, and terminals: what
they do with the characters that stay was not looked at.
