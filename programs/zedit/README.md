# zedit

`zedit` is a modeless terminal text editor in pure Zig, like nano or micro: it edits several
UTF-8 files at a time, keeps every byte it does not understand, finds and replaces with POSIX
regular expressions, and saves so that a crash or a full disk does not cost any text.

It is one static binary with no C library on Linux (x86_64 and aarch64), made to run on Zigix,
and is built on [`zig_tui`](../zig_tui).

```sh
zig build                                       # zig-out/bin/zedit
zig build cross -Doptimize=ReleaseSafe          # zig-out/cross/{x86_64,aarch64}-linux-none/zedit, and macOS
zedit [--tab N] [--no-mouse] [--no-numbers] [+LINE[:COL]] FILE...
```

F1 or Alt+H shows the keys. The main ones: Ctrl+S save, Alt+S save as, Ctrl+O open, Ctrl+N new,
Ctrl+W close, Ctrl+Q quit; Ctrl+Z / Ctrl+Y undo and redo; Ctrl+C / X / V, Ctrl+K cut line;
Ctrl+F find, F3 or Alt+N again, Ctrl+R replace, Alt+R regular expressions, Alt+C any case;
Ctrl+G go to line:column. Shift with a movement selects; Alt+A does where Shift does not work.

## What it promises

- **Bytes are kept.** Invalid UTF-8, NUL, CRLF, lone CR and a missing final newline come back
  exactly as they went in. Nothing is added or trimmed on saving.
- **Saving.** A new file is written beside the old one, given its mode, owner, access control
  list and user attributes, synced, renamed over it, and the directory synced. Symbolic links
  are followed. Where that cannot work (a directory that cannot be written, a file with other
  hard links, an owner that cannot be kept, a mount point) the file is written in place, after a
  complete copy is durable in the recovery directory. A file that changed on disk, is marked
  read-only, or exists under the name given is asked about first.
- **Recovery.** Edits are recorded within 1 second of a pause, 5 seconds at most, in
  `$XDG_STATE_HOME/zedit` or `~/.local/state/zedit` (mode 0700). After a crash, opening the file
  offers them; so does starting without a file, for a text that had no name.
- **The screen.** No control byte from a file, a file name or a paste reaches the terminal.
  Controls show as `^X`, C1 controls and invisible or direction-changing characters as `<202E>`,
  bytes that are not UTF-8 as a red U+FFFD, flags as two letters, a skin tone as `+`. The status
  line names the code points under the cursor.
- **Colours and indentation.** Zig, shell, C, JSON, TOML and Markdown are recognised by name or
  `#!` line and coloured in the terminal's own 16 colours. Tab, Enter and brackets follow the
  indentation the file already has (tabs, or spaces and how many).
- **Changes by other programs.** The file is looked at every 2 seconds and when the terminal gets
  the focus. A change is announced; F5 loads it as an edit that Ctrl+Z takes back.
- **Large files.** The first screen comes before the file is loaded; loading, searching and
  replacing run in slices, and Esc stops them. Saving does not yet: it holds the editor until done.
- **Hostile input.** A cluster is cut at 1,024 code points; patterns, prompts and undo steps are
  bounded; matching is linear in the text (no backtracking). Text more than 64 KiB into a line
  scrolls by bytes rather than columns (the status line then says `b`).

## Not supported

- Colouring of anything but the six languages above. The colouring is lexical: of several
  here-documents on one shell line the first is followed, Markdown emphasis and HTML comments
  count within one line, and a line is coloured up to 64 KiB. Far (over 64 MiB) into a file the
  state is guessed from the lines just above.
- Soft wrapping: long lines scroll sideways. Bidirectional reordering and shaping.
- Encodings other than UTF-8; the bytes are kept but show as U+FFFD.
- Regular expressions: back-references in the pattern, matches across lines, equivalence classes.
- Reading the terminal's clipboard (OSC 52 paste). Copies go to it up to 74,994 bytes; paste
  with the terminal's own paste key.
- A configuration file, macros, split windows, plugins.
- Recovery records of a text over 4 GiB when the whole text has to be recorded.
- macOS is cross-compiled only; it has not been run. Zigix itself has not been tried yet.

## Layers

`src/core.zig` (module `zedit_core`) is the text buffer, undo, Unicode, regular expressions,
search, and the save and recovery protocols. It makes no OS calls: the caller passes allocators,
a file system (`src/fs.zig`) and random numbers; `zig build freestanding` compiles it for
`x86_64-freestanding` and `aarch64-freestanding`. `src/editor.zig` and `src/view.zig` turn events
into edits and cells; `src/os.zig` is the one file with system calls (libSystem on macOS).

The buffer is a piece tree over blocks that never change. An edit, "which line is this" and
"where does line N start" take logarithmic time plus a scan of at most 64 KiB; undoing a large
deletion moves descriptors, not text.

## Tests

```sh
zig build test                                             # everything but the terminal
python3 -I tools/e2e.py zig-out/bin/zedit /path/to/tmux    # in a real terminal emulator
python3 -I tools/mutate.py <zig> <scratch dir>             # MUTATIONS.md: 76 of 76 caught
```

| anchor | what is compared | result |
|---|---|---|
| Unicode `GraphemeBreakTest.txt` 17.0.0 [1] | cluster boundaries, forwards and backwards, text whole and cut into 1- and 2-byte pieces | 766 of 766 lines |
| Markus Kuhn's `UTF-8-test.txt` [2] | every code point and refused byte against CPython 3.14's decoder; the file on tmux's screen | 22,593 units, 380 refused bytes, all the same |
| CPython `re`, asked exhaustively for every span [3] | leftmost-longest matches of 3,000 random patterns | 3,000 of 3,000 |
| GNU grep 3.12 `-oE` [3] | the same patterns | 2,995; in the other 5 grep disagrees with CPython |
| GNU sed 4.10 `-E s///g` [3] | what groups `\1`, `\2` hold | 2,976 of 2,994; the 18 others are repeated groups that can match nothing or hold an anchor, where sed departs from the POSIX rule |
| `std.zig.Tokenizer` | colours of every token in 11 of this program's own source files and a page of odd cases | all tokens (over 30,000) |
| `std.json.Scanner` | colours of every token of a document | all tokens |
| tmux 3.8a | `tools/e2e.py`: screen, cursor, clipboard, terminal modes, files, `kill -9` | 14 of 14 scenarios, on the static x86_64 build and on the aarch64 one under qemu-user |
| Linux, by ptrace | the program killed at each system call while saving: plain file, symbolic link, hard link | 177 of 177, nothing lost |

The crash tests on a simulated disk (`src/save_test.zig`) stop at each of 343 operations over 12
scenarios and look at 4,752 states a disk could be in after a power cut (each name change kept
or not; unsynced data old, new, half written or zero). In every one the last recorded text is in
the file or recovered. 2,648 more runs fail each operation with each kind of error.

Fuzzed with random input on every `zig build test`: patterns and texts, the colouring of any bytes
in any state, damaged and forged
journals, keys with mouse and pastes on random bytes at random screen sizes, and every
allocation of a session failing in turn.

The shell, C, TOML and Markdown colouring is checked only against examples marked up by hand; no
outside reference was used for those four.

On a 1 GiB file of 15 million lines (`tools/large_file.py`, the static ReleaseSafe build, a 16-core
machine at a load of 36): first screen 37 ms, all loaded 5.1 s, to the end 5 ms, to the middle
line 7 ms, a word found almost a whole file away 1.6 s, everything cut 0.9 s, that undone 6 ms, saved
with fsync 5.7 s. Memory peaked at 2.5 GiB, the cut copy of the whole text included.

[1] <https://www.unicode.org/Public/17.0.0/ucd/auxiliary/GraphemeBreakTest.txt>, sha256
`e2d134d2c52919bace503ebb6a551c1855fe1a1faec18478c78fff254a1793ec`, © Unicode, Inc.,
[Unicode License](https://www.unicode.org/license.txt).
[2] <https://www.cl.cam.ac.uk/~mgk25/ucs/examples/UTF-8-test.txt>, sha256
`b51cfe9a8d2689c90b10a13a3624092d546e0837c6ff835b6e5d713c5749c8c6`, CC BY 4.0.
[3] `src/vectors/regex.golden`, written by `tools/gen_regex_golden.py`.
