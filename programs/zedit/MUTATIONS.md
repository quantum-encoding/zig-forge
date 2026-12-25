# Mutation tests

Each mutation in `tools/mutations.json` breaks one rule in the source; `tools/mutate.py` runs the
suites it names in a copy outside the repository and records which tests turn red. A mutation
that does not compile counts as a failure of the tool, not as caught.

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <scratch dir>      # from programs/zedit
```

Recorded 25 December 2026 with Zig 0.17.0 (the forge's patched toolchain): 76 mutations,
76 red. They were run in one pass and then two short ones, after the first pass left six
not caught:

- `re-program-cap` and `view-tab` showed missing tests, which were added (a pattern just over the
  limit; a tab in the middle of a line).
- `re-leftmost` and `journal-saved` showed code that repeated a check made elsewhere. The repeats
  were removed and the mutations aimed at the check that remained.
- `search-cancel` and `save-hardlink` did not compile and were rewritten.

The mutations of the code those changes touched (`regex.zig`'s matching rules, `journal.zig`)
were run again afterwards.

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
| `utf8-overlong`: overlong three-byte forms decode | `src/utf8.zig` | red | 2: Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; decode agrees with std.unicode on every pair of leading bytes and every boundary value after them |
| `utf8-surrogate`: surrogates decode | `src/utf8.zig` | red | 2: Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; decode agrees with std.unicode on every pair of leading bytes and every boundary value after them |
| `utf8-max`: values above U+10FFFF decode | `src/utf8.zig` | red | 2: Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; decode agrees with std.unicode on every pair of leading bytes and every boundary value after them |
| `utf8-c0`: 0xC0 and 0xC1 start a sequence | `src/utf8.zig` | red | 2: Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; decode agrees with std.unicode on every pair of leading bytes and every boundary value after them |
| `utf8-back`: backwards, a sequence longer than its lead says is accepted | `src/utf8.zig` | red | 2: Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; property: cluster boundaries are the same found forwards and backwards on random text |
| `text-newlines-cut`: a cut piece keeps all its newlines | `src/text.zig` | red | 2: property: 8000 random edits, undos and redos match a plain array, lines included; running out of memory at any allocation leaves the text and the history as they were |
| `text-extend-gap`: a piece grows over bytes that do not follow it | `src/text.zig` | red | 1: property: 8000 random edits, undos and redos match a plain array, lines included |
| `text-piece-cross`: sequences crossing a piece are not put together | `src/text.zig` | red | 3: GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces; Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; property: cluster boundaries are the same found forwards and backwards on random text |
| `text-piece-cross-back`: the same, backwards | `src/text.zig` | red | 3: GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces; Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways; property: cluster boundaries are the same found forwards and backwards on random text |
| `text-heap`: new pieces all get the same priority | `src/text.zig` | red | 1: property: 8000 random edits, undos and redos match a plain array, lines included |
| `text-crlf-end`: the end of a CRLF line is after its CR | `src/text.zig` | red | 1: property: 8000 random edits, undos and redos match a plain array, lines included |
| `text-cluster-cap`: no limit on a cluster | `src/text.zig` | red | 1: hostile clusters: a million combining marks and flags cost a bounded step |
| `text-delete-rollback`: a deletion that runs out of memory loses the text | `src/text.zig` | red | 1: running out of memory at any allocation leaves the text and the history as they were |
| `doc-typing-group`: every key is its own undo step | `src/document.zig` | red | 1: typing is one undo step until the group closes; saving closes it |
| `doc-save-group`: typing after a save joins the step before it | `src/document.zig` | red | 1: typing is one undo step until the group closes; saving closes it |
| `doc-redo-kept`: a new edit keeps the old redo steps | `src/document.zig` | red | 2: property: 8000 random edits, undos and redos match a plain array, lines included; running out of memory at any allocation leaves the text and the history as they were |
| `doc-undo-order`: a group's changes are undone first to last | `src/document.zig` | red | 1: many changes in one group undo together |
| `doc-oom-text`: a failed edit does not put the deleted text back | `src/document.zig` | red | 1: running out of memory at any allocation leaves the text and the history as they were |
| `doc-crlf-detect`: the line ending is always LF | `src/document.zig` | red | 1: the line ending to insert is the first line's |
| `re-longest`: the first match end is taken, not the longest | `src/regex.zig` | red | 2: 3000 random patterns: matches as CPython finds them exhaustively and grep -oE; groups as sed -E; lines: anchors, CRLF, bytes that are not UTF-8, plain text, case |
| `re-leftmost`: a later start can win | `src/regex.zig` | red | 1: 3000 random patterns: matches as CPython finds them exhaustively and grep -oE; groups as sed -E |
| `re-word`: \\b holds everywhere | `src/regex.zig` | red | 1: 3000 random patterns: matches as CPython finds them exhaustively and grep -oE; groups as sed -E |
| `re-dot-bytes`: `.` matches a byte that is not UTF-8 | `src/regex.zig` | red | 1: lines: anchors, CRLF, bytes that are not UTF-8, plain text, case |
| `re-group-rule`: groups take as little as they can | `src/regex.zig` | red | 1: 3000 random patterns: matches as CPython finds them exhaustively and grep -oE; groups as sed -E |
| `re-crlf`: the CR of a CRLF is part of the line | `src/regex.zig` | red | 1: lines: anchors, CRLF, bytes that are not UTF-8, plain text, case |
| `re-program-cap`: no limit on a compiled pattern | `src/regex.zig` | red | 1: patterns that are refused, and why |
| `re-fold`: ignoring case does nothing to a range | `src/regex.zig` | red | 2: 3000 random patterns: matches as CPython finds them exhaustively and grep -oE; groups as sed -E; lines: anchors, CRLF, bytes that are not UTF-8, plain text, case |
| `search-empty`: an empty match right after a match counts | `src/search.zig` | red | 1: 3000 random patterns: matches as CPython finds them exhaustively and grep -oE; groups as sed -E |
| `search-cancel`: stopping a replacement keeps what was done | `src/search.zig` | red | 1: a cancelled replace leaves the text as it was |
| `save-no-sync`: the new file is renamed without fsync | `src/save.zig` | red | 2: a crash at every operation, whatever the disk kept: the recorded text is there; every operation failing in every way: the file is whole, or damaged with a good copy |
| `save-mode`: the mode is not kept | `src/save.zig` | red | 2: a crash at every operation, whatever the disk kept: the recorded text is there; every operation failing in every way: the file is whole, or damaged with a good copy |
| `save-hardlink`: a file with other links is replaced | `src/save.zig` | red | 3: a crash at every operation, whatever the disk kept: the recorded text is there; every operation failing in every way: the file is whole, or damaged with a good copy; refusals: directories, changed files, files that should not exist, no copy possible |
| `save-race`: a write by another program during ours goes unnoticed | `src/save.zig` | red | 1: somebody writing the file while we write ours is noticed |
| `save-changed`: a file changed since it was read is overwritten | `src/save.zig` | red | 1: refusals: directories, changed files, files that should not exist, no copy possible |
| `save-order`: in place, the old part is overwritten before there is room for the new | `src/save.zig` | red | 1: every operation failing in every way: the file is whole, or damaged with a good copy |
| `save-backup-first`: writing in place starts without a durable copy | `src/save.zig` | red | 2: a crash at every operation, whatever the disk kept: the recorded text is there; every operation failing in every way: the file is whole, or damaged with a good copy |
| `save-link`: a symbolic link is replaced by a file | `src/save.zig` | red | 2: every operation failing in every way: the file is whole, or damaged with a good copy; refusals: directories, changed files, files that should not exist, no copy possible |
| `save-temp`: a failed save leaves its temporary file | `src/save.zig` | red | 3: a crash at every operation, whatever the disk kept: the recorded text is there; every operation failing in every way: the file is whole, or damaged with a good copy; somebody writing the file while we write ours is noticed |
| `journal-dirsync`: a journal whose name is not durable counts | `src/journal.zig` | red | 1: a crash at every operation, whatever the disk kept: the recorded text is there |
| `journal-checksum`: damaged records are used | `src/journal.zig` | red | 1: fuzz: damaged journals never crash the editor and never invent text |
| `journal-bounds`: an edit outside the text is applied | `src/journal.zig` | red | 1: fuzz: damaged journals never crash the editor and never invent text |
| `journal-saved`: the record of a save is ignored | `src/journal.zig` | red | 1: a crash at every operation, whatever the disk kept: the recorded text is there |
| `journal-lock`: the lock is not taken | `src/journal.zig` | red | 1: a second editor on the same file neither recovers nor disturbs the first one's journal |
| `journal-undo`: undoing is not recorded | `src/document.zig` | red | 2: a crash at every operation, whatever the disk kept: the recorded text is there; every operation failing in every way: the file is whole, or damaged with a good copy |
| `view-c0`: control characters reach the screen | `src/view.zig` | red | 1: nothing in a file or its name reaches the screen as a control |
| `view-c1`: C1 controls reach the screen | `src/view.zig` | red | 1: nothing in a file or its name reaches the screen as a control |
| `view-bidi`: characters that reverse text are hidden | `src/view.zig` | red | 1: nothing in a file or its name reaches the screen as a control |
| `view-tab`: a tab is always as wide as a tab stop | `src/view.zig` | red | 1: a tab reaches to the next stop, wherever it begins |
| `view-tone`: a skin tone takes two columns of its own | `src/view.zig` | red | 1: nothing in a file or its name reaches the screen as a control |
| `ed-paste-cr`: a CRLF cut between two pieces of a paste becomes two lines | `src/editor.zig` | red | 2: CRLF files stay CRLF; a line that differs is marked; a long paste is one undo step, its pieces and split CRLFs joined |
| `ed-paste-group`: each piece of a paste is its own undo step | `src/editor.zig` | red | 1: a long paste is one undo step, its pieces and split CRLFs joined |
| `ed-quit-asks`: quitting does not ask about unsaved text | `src/editor.zig` | red | 1: several texts: open twice is once, unsaved ones are asked about |
| `ed-goal`: moving up and down forgets the column | `src/editor.zig` | red | 1: up and down keep the column through short lines, tabs and wide characters |
| `ed-exists`: saving under another name overwrites unasked | `src/editor.zig` | red | 1: save as, new files, names that cannot be opened |
| `ed-osc52`: any length is sent to the terminal's clipboard | `src/editor.zig` | red | 1: copy, cut, paste; the terminal's clipboard gets base64 |
| `syn-zig-escape`: an escaped quote ends a string | `src/syntax.zig` | red | 4: C: comments and strings over several lines, directives, numbers; JSON: every token of a document, as std.json.Scanner has it; TOML: keys, tables, dates, strings over several lines; and 1 more |
| `syn-zig-line-string`: `\\\\` lines are not strings | `src/syntax.zig` | red | 1: Zig: every token of this program's sources, as std.zig.Tokenizer has it |
| `syn-json-key`: keys are coloured as values | `src/syntax.zig` | red | 1: JSON: every token of a document, as std.json.Scanner has it |
| `syn-c-comment`: a block comment ends with its line | `src/syntax.zig` | red | 1: C: comments and strings over several lines, directives, numbers |
| `syn-heredoc-word`: a here-document never ends | `src/syntax.zig` | red | 1: shell: quotes and here-documents over several lines |
| `syn-fence-length`: any fence closes a longer one | `src/syntax.zig` | red | 1: Markdown: headings, fences, code, links, emphasis |
| `syn-invalidate`: an edit leaves later lines' states as they were | `src/syntax.zig` | red | 1: the state of any line is the same worked out alone, in steps, and after edits |
| `syn-indent`: spaces are always taken four at a time | `src/syntax.zig` | red | 1: indentation: what the file does, else what the language usually does |
| `ed-colour-observer`: the editor does not tell the colours of edits | `src/editor.zig` | red | 1: colours: on screen, after edits above, and deep in a file |
| `ed-journal-observer`: the editor does not tell the journal of edits | `src/editor.zig` | red | 2: a text without a name survives a crash too; after a crash the text is offered: used, deleted, or left for later |
| `ed-outdent-group`: outdenting many lines takes many undos | `src/editor.zig` | red | 1: indentation: found in the file, repeated, one more after a bracket, one less before it |
| `ed-bracket`: a closing bracket stays at its line's depth | `src/editor.zig` | red | 1: indentation: found in the file, repeated, one more after a bracket, one less before it |
