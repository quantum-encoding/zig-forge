# zsettings_ui

`zsettings_ui` is a desktop's settings as a window, read-only but for the user's own: a zui window with
its pages at the left. It makes no system calls; the program that uses it reads what the system says of
itself and writes the user's file.

```zig
var win: zsettings_ui.Window = undefined;
try win.init(allocator, host);          // Host: look, room, save
// client.App.init(..., &win.ui, win.options()). After every event win.turn(), every second win.tick().
```

```sh
zig build test                          # parsers, the settings file, the window, golden frames
zig build test -Dupdate-goldens=true    # rewrite goldens/ (PNG and manifest); look at the PNGs
python3 -I tools/mutate.py <zig> <empty dir>   # MUTATIONS.md
```

## Pages

- **Date and time**: the date, the time and the zone, and the clock in 24 or 12 hours.
- **Sound**: whether a device that is plugged in or pulled out is heard.
- **Disks**: each one that is mounted, how much is free, and a bar that is red from nine tenths on.
- **About**: version, architecture, processor, memory, uptime.

What cannot be read is left out.

## The user's settings

`$HOME/.config/zigix.conf`, a `name = value` in each line; `#` begins a comment. `src/prefs.zig` reads and changes
it, for other programs of the desktop too. A line it does not know stays as it is.

| name | values |
|---|---|
| `clock` | `24h`, `12h` |
| `plug-sounds` | `yes`, `no` |
