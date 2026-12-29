# zmonitor_ui

`zmonitor_ui` is a system monitor as a window, and the parsers of what it shows: how busy the
CPUs, the memory, the disks and the network are and were in the last two minutes, how warm the CPUs
are, which programs run, and a way to end one's own. It makes
no system calls; the program that uses it reads `/proc` and sends the signals.

```zig
var win: zmonitor_ui.Window = undefined;
try win.init(allocator, host);               // Host: look(*Sample), end(pid, started, force), uid
// client.App.init(..., &win.ui, win.options()), then every zmonitor_ui.window.period ms:
win.tick();
if (win.quit) ...
```

```sh
zig build test                          # parsers, samples, curves, the window, golden frames
zig build picture -- DIR                # every page over a pretend system, as PNGs
zig build picture -Doptimize=ReleaseSafe -- cost    # what a second of each page costs
zig build test -Dupdate-goldens=true    # rewrite goldens/ (PNG and manifest); look at the PNGs
python3 -I tools/mutate.py <zig> <empty dir>   # MUTATIONS.md
```

Builds and tests with Zig 0.16 and 0.17.

## What it does

- **Six pages**, by the keys 1 to 6, the arrows or a click: all at one look, CPUs, memory, disks,
  network, programs.
- **Curves** are of rates between two samples, one a second. None shows a peak that was not
  measured, and a time in which nobody looked is a gap.
- **Only what has changed is drawn again**, and the window says what it costs itself, if it is told
  its own number (`Host.pid`).
- **The files** are Linux's `/proc/stat`, `meminfo`, `diskstats`, `net/dev`, and one that a system may
  have besides: `/proc/vitals`, a name and a value to a line. `at_ns N` is when its counts were taken;
  for each CPU `cpuN.lock_wait_ns` is a count since boot, and `cpuN.khz`, `cpuN.celsius` and
  `queue`, or `cpuN.queue`, are as they are now.
- **Ending a program** is asked every time, with Cancel for Enter, and offered only for one's own, or
  to root for anyone's; never for the first program, on which all others hang. It is asked to end
  (`SIGTERM`); if it is still there six seconds later, a second question offers to make it
  (`SIGKILL`).
- **Which program** is meant is its number and when it started, so that one which got the number of
  another is never ended in its place.
- **Shares** of a processor are of the time between two samples, a second apart; a program with
  several threads can have more than 100 %.
- **What a system does not count is not shown as nought**: without processor time that column is not
  there and the page says so, and where only reserved memory is known its column is headed
  "Reserved".
- **Names** are the programs' own choice: they are parsed so that none can pass for another field,
  and shown with control characters spelled out.

Click a column's head to sort by it, once more for the other way round; or by keys: Left and Right
choose the column, Space turns it round. Up, Down, Page Up and Down, Home and End move; Delete is the button.

## How it is tested

The parsers read what Linux 6 wrote of real processes, one of them a program in a file named
`a) R 1 (b`, against what `ps` said of the same. The window is driven over a pretend system, where
programs come, go and change numbers at random: no signal without a yes to the question on the
screen.

## Not there

- No tree of who started whom, no single threads.
- The list goes to and fro as shares change if it is sorted by them.
