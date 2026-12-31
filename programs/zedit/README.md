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

## Tests and details

`zig build test` runs the tests.

- [How it is tested, and against what](docs/TESTING.md)
- [Layers](docs/LAYERS.md)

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
