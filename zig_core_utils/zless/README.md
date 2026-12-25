# zless

`zless` shows files and pipes on a terminal a screen at a time, forwards and backwards,
with the keys of less, without holding them in memory. Pure Zig, no libc on Linux.

    zless /var/log/pacman.log
    git log --color=always | zless -R

`zless --help` lists the options and keys: moving by rows, screens, lines and percent,
searching both ways with extended regular expressions, line numbers (`-N`), cut lines
(`-S`), colours (`-R`), following a growing file (`F`), marks, several files, resizing.

## Size

A file is read where it is looked at, in blocks of 16 KiB of which 64 are kept. What comes
through a pipe goes to a file without a name in `$TMPDIR` or `/tmp`, so one can go back in
it; that file can grow as large as the input. A pipe is read no further than the screen
needs. A stretch of 1 MiB without a newline is taken as several lines.

## What a text can do to the terminal

Nothing. Control characters are shown as `^X`, ESC as `ESC`, bytes that are no character
as `<XX>`, and characters that cannot be shown or that turn the direction of writing as
`<U+XXXX>`; so are those in names of files. With `-R` only sequences that set colours and
the like pass, made anew from their numbers; other whole sequences and the addresses of
links are left out. zless never starts another program and writes no file but its unnamed
one.

## As a module

`build.zig` exposes the module `zless` (`src/pager.zig`): the pager without a terminal. It
takes keys and draws into a `std.Io.Writer`; the caller supplies the text a piece at a
time, regular expressions and the size of the screen.

## Differences from less

- Not there: running commands (`!`, `|`, `#`, `v`, `LESSOPEN`, `LESSEDIT`), `s`, `:e`,
  `&` (filter), tags, brackets (`{` and its kin), `ESC-F`, search modifiers other than `!`
  and `^R`, a help screen (`h` shows one line), history, lesskey files, prompt strings
  (`-P`), and the options `-b -h -j -J -o -P -t -u -U -w -W -y -z -#`. In `LESS`, options
  zless does not have are passed over.
- `-r` does what `-R` does.
- When folding changes (`-S`, `-N`, a resize), the top row is the one that holds the same
  text, counted from the beginning of its line; less folds from that byte on.
- With `-S`, less moves sideways to a match that is cut off, or skips it. zless does not.
- After a search for lines that do not match, nothing is marked.
- Marks belong to the file they were made in.

## Tests

`zig build test` runs the module's tests and, on Linux, `test/behaviour.py` and a short
`test/compare_less.py`, which needs less and passes without it.

- `src/testdata/less.txt` holds 60 sessions of less 710: keys, and every screen with its
  marks (`tools/gen_vectors.py`). The module's tests replay them.
- `test/compare_less.py ZLESS --seconds 60` types random keys into both on a terminal in
  memory (`test/screen.py`) and compares all screens; `--replay SEED` shows one session.
  What it leaves out, and why, stands beside each exception in the script. On 25 Dec 2026,
  against less 710: 1052 sessions with four seeds, 0 differ.
- `test/behaviour.py ZLESS` checks resizing, slow pipes, following, interrupts, stopping,
  the state of the terminal afterwards, a file of 3 TiB, 300 MB through a pipe with the
  memory used, and that hostile text sends no command to the terminal: 112 checks, all
  pass.
