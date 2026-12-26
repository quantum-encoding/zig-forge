# Audit of zig_docx

26 December 2026, by a session that did not write the code, from commit `49ec5694`. Zig 0.17.0 with
the forge's patches, x86_64 Linux. `cosmic-duck-os` links the library, and `zig_pdf_generator` uses
its sources.

## Read

The readers (`zip`, `xml`, `docx`, `styles`, `numbering`, `rels`, `xlsx`), the Markdown reader and
writer, `docx_writer`, `word_diff`, `redline`, `ffi` and `main`, asking what somebody can do who
writes the document, and where text can get lost without a word.

## Found and mended

Shown means that a file made the old program do it.

| | What | Mended |
|---|---|---|
| shown | Three million empty comments: stack overflow | The XML reader takes no stack per element |
| shown | 65,536 references to one picture: a panic | One name per picture, counted in 32 bits |
| shown | `<si>` or `<c>` inside a text of an `.xlsx`: a panic | What was open before is dropped |
| shown | Markdown: a list item 256 spaces in, `<!-->`, a table of 70,000 columns: a panic or abort | Read as what they are |
| shown | A list label, link target, note or shared string of 1 MB used thousands of times: out of memory at 6 GB | 256 MiB of repeated text, `TooLarge` |
| shown | Time in the square of the input: text with entities, styles, numbers, relationships, and in Markdown `{--`, `[a](`, `[a]{`, `\*`, distinct links | In proportion |
| shown | A link target with an entity in its scheme passed as harmless, and cmark made a `javascript:` link of it | Refused |
| shown | Typed text, list labels and picture names came out as live HTML, links, or in MDX as code | Escaped; what only changes the look stays |
| shown | A document that breaks off read as a shorter one; UTF-16 as an empty one | An error; read |
| shown | The program ended with 0 after an error with a `.docx`, `.xlsx` or `.pdf` | It ends with 1 |
| shown | Bytes that are not UTF-8, or U+FFFF, in Markdown gave a `.docx` that is not XML | U+FFFD |
| shown | The C library leaked what it had read when a document failed, and when memory ran out | Freed; every allocation is made to fail in a test |
| shown | `.xlsx`: rows out of order in wrong places, a missing shared string as an empty cell, `true` not `TRUE` | Placed by number; an error; read |
| shown | An entry's name in front of its data could differ from the directory's: other readers read other data | Refused |
| read | An attribute after the 32nd was not seen; two end records in a zip; pictures past the limit were left out | Seen; refused; `TooLarge` |
| found by `judge.py` | GitHub's Markdown takes a backslash after a bare address for a part of it, which made the `<` after it live again | `<` is `&lt;`, and `](` is `]\(` |
| found by `judge.py` | A line break in a link's text ended the link | A space |
| found by `fuzz` | `ZipWriter.addFile` leaked a name when memory ran out | Freed |

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache, Zig 0.17.0-p2 and 0.16.0 | 172 of 172 |
| `zig build fuzz`, 8 seeds, 500 s each | 3,990,210 files, 1,673,614 of them converted, no failure |
| `tools/judge.py`, 6 seeds, 500 s each | 138,232 documents: the text as pandoc 2.17 reads it, nothing live for cmark-gfm; one document differed, see below |
| The same Markdown read by `remark-mdx` 3.1.1 | no expression, tag, import or foreign address |
| `tools/mutate.py` | 85 of 90 noticed, see `MUTATIONS.md` |
| `zig build wasm-test`, Node 22 | 8 of 8 |
| `zig build test` in `zig_pdf_generator` | 346 of 346 |
| `zig-lens --strict` | clean (4 gating findings before) |

## What to know

- Four spaces typed at the start of a paragraph make it a line of code in Markdown. Nothing runs, but
  a link in it shows as typed and backslashes can be seen. `judge.py` leaves such documents out.
- `{{name}}` typed in Word reads `\{\{name}}` in the Markdown.
- A part of 256 MB takes several times as much memory when read. Who reads files of strangers should
  limit the memory of the process.

## Not looked at

`anthropic`, `claude_code`, `chunker`, `fra` and `pdf` beyond their calls from `main` and `ffi`; Word
itself; `tests/redline_golden.sh`, which needs macOS.
