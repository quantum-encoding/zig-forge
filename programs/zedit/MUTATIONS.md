# Mutation tests

The results below are for the text buffer, undo and Unicode (milestone 1). The list in
`tools/mutations.json` also has the regular expressions, saving, recovery and the editor; their
results are added when the full list has been run.

Each mutation in `tools/mutations.json` breaks one rule in the source; `tools/mutate.py` runs
the whole suite against it in a copy outside the repository and records which tests turned red.
A mutation that does not compile counts as a failure of the tool, not as caught.

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <scratch dir>      # from programs/zedit
```

| mutation | file | result | tests red |
|---|---|---|---|
| `gb3`: CR and LF are two clusters | `src/unicode.zig` | red | 2: GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces; words: movement and double click |
| `gb6`: Hangul L does not join a vowel | `src/unicode.zig` | red | 1: GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces |
| `gb8`: Hangul LVT does not join a trailing consonant | `src/unicode.zig` | red | 1: GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces |
| `gb9a`: spacing marks start a cluster | `src/unicode.zig` | red | 1: GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces |
| `gb9b`: a prepended mark stands alone | `src/unicode.zig` | red | 1: GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces |
| `gb9c`: Indic conjuncts are split | `src/unicode.zig` | red | 1: GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces |
| `gb9c-linker`: any extender links a conjunct | `src/unicode.zig` | red | 1: GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces |
| `gb11`: joined emoji are split | `src/unicode.zig` | red | 1: GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces |
| `gb12`: every pair of regional indicators joins | `src/unicode.zig` | red | 1: GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces |
| `utf8-overlong`: overlong three-byte forms decode | `src/utf8.zig` | red | 2: Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; decode agrees with std.unicode on every sequence of one to three bytes and every 4-byte boundary |
| `utf8-surrogate`: surrogates decode | `src/utf8.zig` | red | 2: Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; decode agrees with std.unicode on every sequence of one to three bytes and every 4-byte boundary |
| `utf8-max`: values above U+10FFFF decode | `src/utf8.zig` | red | 2: Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; decode agrees with std.unicode on every sequence of one to three bytes and every 4-byte boundary |
| `utf8-c0`: 0xC0 and 0xC1 start a sequence | `src/utf8.zig` | red | 2: Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; decode agrees with std.unicode on every sequence of one to three bytes and every 4-byte boundary |
| `utf8-back`: backwards, a sequence longer than its lead says is accepted | `src/utf8.zig` | red | 2: Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; property: cluster boundaries are the same found forwards and backwards on random text |
| `text-newlines-cut`: a cut piece keeps all its newlines | `src/text.zig` | red | 2: property: 20000 random edits, undos and redos match a plain array, lines included; running out of memory at any allocation leaves the text and the history as they were |
| `text-extend-gap`: a piece grows over bytes that do not follow it | `src/text.zig` | red | 1: property: 20000 random edits, undos and redos match a plain array, lines included |
| `text-piece-cross`: sequences crossing a piece are not put together | `src/text.zig` | red | 3: GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces; Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; property: cluster boundaries are the same found forwards and backwards on random text |
| `text-piece-cross-back`: the same, backwards | `src/text.zig` | red | 3: GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces; Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; property: cluster boundaries are the same found forwards and backwards on random text |
| `text-heap`: new pieces all get the same priority | `src/text.zig` | red | 1: property: 20000 random edits, undos and redos match a plain array, lines included |
| `text-crlf-end`: the end of a CRLF line is after its CR | `src/text.zig` | red | 1: property: 20000 random edits, undos and redos match a plain array, lines included |
| `text-cluster-cap`: no limit on a cluster | `src/text.zig` | red | 1: hostile clusters: a million combining marks and flags cost a bounded step |
| `text-delete-rollback`: a deletion that runs out of memory loses the text | `src/text.zig` | red | 1: running out of memory at any allocation leaves the text and the history as they were |
| `doc-typing-group`: every key is its own undo step | `src/document.zig` | red | 1: typing is one undo step until the group closes; saving closes it |
| `doc-save-group`: typing after a save joins the step before it | `src/document.zig` | red | 1: typing is one undo step until the group closes; saving closes it |
| `doc-redo-kept`: a new edit keeps the old redo steps | `src/document.zig` | red | 2: property: 20000 random edits, undos and redos match a plain array, lines included; running out of memory at any allocation leaves the text and the history as they were |
| `doc-undo-order`: a group's changes are undone first to last | `src/document.zig` | red | 1: many changes in one group undo together |
| `doc-oom-text`: a failed edit does not put the deleted text back | `src/document.zig` | red | 1: running out of memory at any allocation leaves the text and the history as they were |
| `doc-crlf-detect`: the line ending is always LF | `src/document.zig` | red | 1: the line ending to insert is the first line's |

28 mutations, 28 red.
