# zmonitor_ui

`zmonitor_ui` is a system monitor as a window, and the parsers of what it shows: how busy the
processors, the memory and the disk are, which programs run, and a way to end one's own. It makes
no system calls; the program that uses it reads `/proc` and sends the signals.

```zig
var win: zmonitor_ui.Window = undefined;
try win.init(allocator, host);               // Host: look(*Sample), end(pid, started, force), uid
// client.App.init(..., &win.ui, win.options()), then every zmonitor_ui.window.period ms:
win.tick();
if (win.quit) ...
```

```sh
zig build test                          # parsers, samples, the window, golden frames
zig build test -Dupdate-goldens=true    # rewrite goldens/ (PNG and manifest); look at the PNGs
python3 -I tools/mutate.py <zig> <empty dir>   # MUTATIONS.md
```

Builds and tests with Zig 0.16 and 0.17.

## What it does

- **Ending a program** is asked every time, with Cancel for Enter, and offered only for one's own, or
  to root for anyone's; never for the first program, on which all others hang. It is asked to end
  (`SIGTERM`); if it is still there six seconds later, a second question offers to make it
  (`SIGKILL`).
- **Which program** is meant is its number and when it started, so that one which got the number of
  another is never ended in its place.
- **Shares** of a processor are of the time between two samples, two seconds apart; a program with
  several threads can have more than 100 %.
- **What a system does not count is not shown as nought**: without processor time that column is not
  there and the card says so, and where only reserved memory is known its column is headed
  "Reserved".
- **Names** are the programs' own choice: they are parsed so that none can pass for another field,
  and shown with control characters spelled out.

Click a column's head to sort by it, once more for the other way round. Arrows, Page Up and Down, Home
and End move; Delete is the button.

## How it is tested

The parsers read what Linux 6 wrote of real processes, one of them a program in a file named
`a) R 1 (b`, against what `ps` said of the same. The window is driven over a pretend system, where
programs come, go and change numbers at random: no signal without a yes to the question on the
screen.

## Not there

- No tree of who started whom, no single threads, no network.
- The list goes to and fro as shares change if it is sorted by them.
