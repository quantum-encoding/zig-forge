# zterm_ui

`zterm_ui` is a terminal as a window: a zui widget that draws the screen zterm_plex's emulator
holds, and turns keys, wheel and mouse into what the program in the terminal reads. It has no
pseudo-terminal and makes no system calls but for the emulator's clock; the program that uses
it moves the bytes.

```zig
var win: zterm_ui.Window = undefined;
try win.init(allocator, ctx, busy);          // `busy`: does a program other than the shell run?
// client.App.init(..., &win.ui, win.options()), then in its loop:
win.view.feed(printed);                      // from the pseudo-terminal
win.view.out.items; win.view.sent(n);        // to it: keys, mouse, answers
if (win.view.resized) { ... }                // TIOCSWINSZ, then set it to false
if (win.newTitle()) |t| try app.setTitle(t);
if (win.quit) ...                            // closed, and the user was asked if need be
win.view.wait();                             // when to call win.view.refresh()
```

```sh
zig build test                          # encodings, behaviour and golden tests
zig build test -Dupdate-goldens=true    # rewrite goldens/ (PNG and manifest); look at the PNGs
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig <empty dir>   # MUTATIONS.md
```

Builds and tests with Zig 0.16 and 0.17.

## What it does

- **Keys** as xterm sends them, with every modifier, in both cursor key modes. The anchor is
  ncurses' own entry for `xterm-256color` (`src/testdata/xterm-keys.txt`, from `infocmp -x`);
  zig_tui's input parser reads every sequence back.
- **Mouse** for programs that ask (DEC 9, 1000, 1002, 1003; SGR or the old encoding). The wheel
  goes to them, is arrow keys on the alternate screen, and else scrolls the history.
- **History**: 5000 lines, by wheel or Shift+Page Up and Down. The view stays on the lines being
  read while more are printed; typing returns to the bottom.
- **Drawing**: 8 by 18 pixel cells in the bundled mono font; box drawing and blocks by program
  (zraster `boxdraw`), so lines meet; 16, 256 and true colours; bold struck twice, dim,
  underline, strikethrough, inverse, hidden; the cursor as block, line or bar, hollow without
  the keyboard. Only rows that changed are repainted.
- **Synchronized output** (DEC 2026) is held back, for 200 ms at most.
- **Closing** asks, with Cancel as the default, while a program runs.

## What it refuses

- The clipboard (OSC 52) is not a program's to set or read. One that asks is told it is empty.
- Pictures are not drawn, and none are kept in memory.
- What was typed and sent is wiped from the buffer; it may be a password.

## Not there yet

Selecting text and copy and paste; italics (the bundled font has none); blinking.

`goldens/screen.vt` is the screen of the goldens as a program prints it, so that another test can
show the same in a real terminal and compare.
