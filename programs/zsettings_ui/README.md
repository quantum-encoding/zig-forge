# zsettings_ui

`zsettings_ui` is a desktop's settings as a window: a zui window with
its pages at the left. It makes no system calls; the program that uses it reads what the system says of
itself, writes the user's file, and asks the system for what is the machine's.

```zig
var win: zsettings_ui.Window = undefined;
try win.init(allocator, host);          // Host: look, room, save, ask, account
// client.App.init(..., &win.ui, win.options()). After every event win.turn(), every second win.tick().
```

```sh
zig build test                          # parsers, the settings file, the window, golden frames
zig build test -Dupdate-goldens=true    # rewrite goldens/ (PNG and manifest); look at the PNGs
python3 -I tools/mutate.py <zig> <empty dir>   # MUTATIONS.md
```

## Pages

- **Date and time**: the date, the time and the zone, and the clock in 24 or 12 hours.
- **Time zone**, **Keyboard**: the machine's, for all its users. The page asks for a change; whether it may be made
  is for the system to find out, and `win.answered` says what became of it.
- **Display**: how large everything is drawn: as it suits the screen, or 100, 200 or 300 percent, from the next login on.
  It says when that is too large for the display, where the display's size is known.
- **Appearance**: the bar as a dock or a taskbar, and the theme, dark or light; both at once, in all that is open. What
  there is to choose is what `zcomp_panel` and `zui.theme` have.
- **Sound**: whether a device that is plugged in or pulled out is heard.
- **Network**: each card's address, or that it is not connected; the gateway and the DNS server.
  A machine without a card is told apart from a system that does not say.
- **Disks**: each one that is mounted, how much is free, and a bar that is red from nine tenths on.
- **Users**: who has an account. One can be added or removed, and the user's own password changed: for all three the page only asks the
  system, which wants a password on a screen of its own. Removing asks first and says that the home folder goes, too.
- **About**: version, architecture, processor, memory, uptime.

What cannot be read is left out; a network card or its address is said to be unavailable.

## The user's settings

`$HOME/.config/zigix.conf`, a `name = value` in each line; `#` begins a comment. `src/prefs.zig` reads and changes
it, for other programs of the desktop too. A line it does not know stays as it is.

| name | values |
|---|---|
| `clock` | `24h`, `12h` |
| `plug-sounds` | `yes`, `no` |
| `bar` | `dock`, `taskbar`; anything else is `dock` |
| `theme` | `dark`, `light`; anything else is `dark` |
| `display-scale` | `auto`, `1`, `2`, `3`; anything else is `auto` |

`prefs.fitting` is the scale to use on a screen: the wanted one, or the largest below it that leaves 640 by 400.
