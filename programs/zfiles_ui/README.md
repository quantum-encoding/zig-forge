# zfiles_ui

`zfiles_ui` is a file browser as a window, and the runner of the jobs it starts: a zui window that
lists a folder and asks what has to be asked, and the steps that copy, move, trash and restore files
without losing one. It makes no system calls; the program that uses it lists folders and does each
step.

```zig
var win: zfiles_ui.Window = undefined;
try win.init(allocator, host, home, trash_files);   // Host: list, read, start, stop, terminal, edit, now
// client.App.init(..., &win.ui, win.options()). `start` gets a Job, to be done in a process of its
// own by a jobs.Runner over a jobs.Sys; what that reports goes back to
win.begun(i); win.failed(i, why); win.finished(stopped);
if (win.quit) ...
```

```sh
zig build test                          # names, records, jobs, the window, golden frames
zig build test -Dupdate-goldens=true    # rewrite goldens/ (PNG and manifest); look at the PNGs
python3 -I tools/mutate.py <zig> <empty dir>   # MUTATIONS.md
```

Builds and tests with Zig 0.16 and 0.17.

## What it does

- **Deleting** moves to the trash, `$HOME/.local/share/Trash` as the FreeDesktop.org Trash
  specification 1.0 has it, so other programs find it there. From the trash things are put back
  where they were, or deleted for good, which is asked every time, with Cancel for Enter. Nothing
  else is ever deleted for good.
- **Copying, moving, renaming** replace nothing: the last step of each is a rename that fails if the
  name is taken. A name taken as one pastes is asked about, one by one, before anything begins: keep
  both, replace, or skip, with Skip for Enter. What is replaced goes to the trash. A folder is never
  replaced.
- **A copy** has its name only when it is whole and on the disk. Until then it is
  `.unfinished-<number>` beside its place, and removed if the job fails, is stopped or dies.
- **Between disks** `mv` moves, which compares the copy before it removes the original. It is not
  stopped in the middle: Stop then takes effect after that file.
- **What goes wrong** is told in plain words: the disk is full, it failed, it cannot be written to.
  One item that cannot be done does not keep the rest from it.
- **Links** are copied, moved and trashed as links. Opening one goes where it leads.
- **Names** with control characters, direction marks or bytes that are no UTF-8 are shown spelled
  out (`\x1B`, `\u{202E}`), and a new name may not have them. So is the text in a file and what a
  program says.
- **The address** has a button for each folder; those that have no room are in the first, `…`. Ctrl+L or
  a click behind the last one makes it a text field, where Enter goes to what is typed or pasted. `~` is
  the home, `..` goes up by the names, and `\\x0A` and the like are read as they are shown.
- **Open in Terminal**, in the menu of a folder, on the empty part of the list and under Actions, gives
  the program that uses it the folder's path, as it is.
- **A new file** is asked for its name, with the cursor before `.txt`: another ending can be given instead. It is empty.
- **Text files** open in the text editor (`zedit_ui`), which the program that uses this starts. One that cannot be
  edited, for it is too large or may not be written to, opens here to read, the first 256 KiB, and the reason is said.
  Nothing else is run or handed to another program.

Keys: arrows, Page Up and Down, Home, End and first letters move; Shift extends and Ctrl+click adds.
Enter opens, Backspace or Alt+Up goes up, Alt+Home goes home. Ctrl+C, X, V copy, cut and paste, Ctrl+A
selects all, Delete trashes, F2 renames, Ctrl+N makes a folder, Ctrl+Shift+N a file, Ctrl+H shows hidden files, F5 reads the
folder again, Ctrl+Alt+T opens a terminal in it, and Ctrl+L
edits the address, where Ctrl+C copies it. The other button of the mouse opens the menu.

## How it is tested

- Trash records against the specification's own example and Python's `urllib.parse.quote`.
- Jobs on a pretend system of two disks, where every step in turn fails, is the last before the
  process dies, or is when the user says stop: each file that was there still is, whole; nothing is
  replaced or left half done; and what is in the trash has its record.
- The window by keys and clicks, thousands at random too: nothing goes for good without a yes, and
  what is repainted is what a whole repaint gives.

## Not there

- The trash is one, in the home: what is deleted on another disk is copied there. The specification
  has a trash for each disk as well.
- Copies and moves show which item they are at, not how much of it is done.
- No search, sorting by size or date, or dragging. Copied files are for this window alone.
- A folder is not watched: F5 reads it again.
- If the machine loses power in the middle of a copy, `.unfinished-<number>` stays and can be deleted.
