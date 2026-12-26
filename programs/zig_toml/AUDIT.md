# Audit of zig_toml

26 December 2026, by a session that did not write the code, from commit `14ea9efb`. Zig 0.17.0 with
the forge's patches, x86_64 Linux.

## Read

`src/toml.zig`, `src/lib.zig` and `build.zig`, asking what somebody can do who writes the document.
The demo, the benchmark and the programs that use the parser were not looked at.

## Found and mended

| | What | Test |
|---|---|---|
| shown | In an array, a value followed by neither a comma nor the bracket was freed twice | a value that is in an array is freed once |
| shown | A key was not freed if there was no memory for the list of its parts | nothing is lost when there is no memory |
| shown | Headers, dotted keys and inline values had 512 levels each, and inline tables with dotted keys 512 times 512 | headers, dotted keys and inline values have one depth together |
| shown | A carriage return alone ended a line and a comment, so that `# x<CR>b = 1` set `b`; other parsers refuse the document | a carriage return alone ends no line |
| shown | `+.5`, `-.5` and `0_1` were numbers | a number has digits before its point |
| shown | `[a.b.c]` below a table `b` made by dotted keys was refused, though the specification has it as an example | a header below a table of dotted keys |
| shown | `[a.b]` was accepted after `[a]` had set `b.d` in it, if an earlier header had gone through `b` | the same |
| shown | A document with picked keys took time by the square of their number, 31 s for 882 KB; with a secret in the hash 0.06 s | each document has a secret of its own for its keys |

The last but two changes an anchor's error: `a.b = 1` and then `[a.b]` is `DuplicateKey`, no longer
`DuplicateTable`.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache, Zig 0.17.0-p2 and 0.16.0 | 134 of 134 |
| toml-test for TOML 1.0.0, in the tests | 208 valid with the right values, 509 invalid refused |
| `tools/partner.py`, six seeds, 1,200 s each, `ReleaseSafe` with an allocator that checks | 36.4 million documents: 5,745,530 read by both, all the same; 30,640,367 refused by both; no crash, no leak |
| The `.toml` files of this repository, 44 | read as before |
| 94 changes of the code, one at a time | 92 compiled, 68 noticed |
| `zig-lens --strict` | clean |

Where only one of the two reads a document, it was an integer that `i64` does not hold (10,645), or the
second 60 or the year 0 (58), which `tomllib` cannot represent. The seeds ran before the hash got its
secret; a shorter run followed.

Of the 24 changes that no test notices, each switches off a check whose cases another one refuses: the end of
the document (`peek` gives a 0 there, which nothing takes), lengths that the caller has checked, inline
tables that the next step refuses, surrogates that the encoder refuses.

## Time and memory

Documents of 2 MB made to be hard (many tables, arrays, keys, deep headers, long numbers), `ReleaseFast`:
0.5 s and 153 MB at most, with writing the tree out.
