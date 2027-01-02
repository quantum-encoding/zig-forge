# zedit_ui

`zedit_ui` is a text editor as a window: a zui widget that shows a document and edits it, and the window
around it that opens, saves, finds and asks. The text, its undo history, the search and the way a file is
saved are [`zedit`](../zedit)'s, the same code as in the terminal. It makes no system calls: the program
that uses it gives it a file system and the time.

```zig
var win: zedit_ui.Window = undefined;
try win.init(allocator, host, .{ .fs = zedit.os.fs(), .state_dir = dir, .seed = seed }, home);   // Host: another, remembered, remember, now
win.ui.resize(720, 520);                     // the size it begins with, for a question
win.open(path);                              // or win.openLeft(names in the state folder)
// client.App.init(..., &win.ui, win.options()), then in its loop:
if (win.quit) ...                            // closed, and the user was asked if need be
if (win.newTitle()) |t| try app.setTitle(t); // once the window is shown
if (win.area.did_copy) ...                   // false again, then app.offerText();
win.on_copy = f;                             // f(win, fd): write win.area.copied to fd, close it
if (win.area.want_paste) ...                 // false again, then app.requestText(a pipe's end)
win.pasted(text);                            // what came through the pipe
win.wait(now); win.tick(now);                // when to call it, and the call
win.stopping();                              // before the program ends without being asked
```

```sh
zig build test                          # rows, editing, files, the window, golden frames
zig build test -Dupdate-goldens=true    # rewrite goldens/; then tools/pack_goldens.py, and look at them
zig build speed -Doptimize=safe         # how long a key takes, by size and kind of text
python3 -I tools/mutate.py <zig> <empty dir>   # MUTATIONS.md
```

Builds and tests with Zig 0.17.

## What it does

- **Nothing is lost.** Saving writes a new file beside the old one, with its mode, owner and attributes, flushes it and
  gives it the old one's name; a link is followed. Where that cannot be done, the file is written over after a whole
  copy is safe. If it fails, the old file is as it was, the text is still in the window, and the reason is said.
- **Questions.** Closing with unsaved changes: Save, Don't save, Cancel. Saving over a file that somebody else has
  changed: Keep mine, Load theirs (which can be undone), Cancel. Saving under a name that is taken: Replace, Cancel.
- **Unsaved text is kept** one second after the last key, or five after the first, in the state folder. If the program or the
  machine stops, it is offered when that file is opened again, or by the next window without a file.
- **The bytes stay.** Ends of lines (LF, CRLF), a last line without one and a byte order mark are kept. A new line, and
  what is pasted, gets the ends of lines that the first line has.
- **What does not show** is spelled out (`\x1B`, `\u{202E}`), as in a file's name.
- **Lines** are wrapped at blanks, or not, and then there is a bar for sideways. Eight sizes of text; line numbers.
  These choices are kept in `~/.config/ztext.conf` and hold for the next windows.
- **Finding** goes as it is typed, in any case of the letters, and round at the end. **Replacing** is one by one or all at
  once, which is one step to undo; what is typed for it is put in as it is.

Keys: arrows, Home, End, Page Up and Down, with Ctrl by words and to the ends, with Shift to select. Ctrl+Up and Down
scroll. Ctrl+A, C, X, V; Ctrl+Z, and Ctrl+Shift+Z or Ctrl+Y; Tab and Shift+Tab indent the selected lines. Ctrl+F finds,
Ctrl+R replaces,
F3 and Shift+F3 or Enter and Shift+Enter go on and back. Ctrl+G goes to a line. Ctrl+S saves, Ctrl+Shift+S under another
name, Ctrl+N opens another window, Ctrl+W closes. Ctrl+plus, minus and 0 are for the size. F10 opens the actions, the menu
key or Shift+F10 the menu of the text.

## Limits

- 64 MB is the largest file. A key takes as long in it as in a small one (`speed`).
- Only UTF-8 without NUL is opened. What the user may not write to is read only, and can be saved as another file.
- A line goes on in a new row after 8 KiB, also where lines are not wrapped, so that no key has to go through all of it.
- Characters that neither bundled font has, Chinese, Japanese and Korean among them, are boxes. Text that
  runs from right to left is shown from left to right.
- There are no colours for programs' texts.
- While a large file is being saved the window waits for the disk. If the machine stops just then, `.NAME.zedit-` and a
  number may stay beside the file; it can be deleted.

## How it is tested

- Rows against the text they are of, going forward and back from any place, for random texts.
- Random keys, clicks and drags against a plain list of bytes; what is drawn again is compared with drawing all of it.
- Saving on a pretend disk that fails at every step, and that loses power at every step, with every state it may be found in.
- The window by keys and clicks: each question, each answer, and what is then on the disk.
