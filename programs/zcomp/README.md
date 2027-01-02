# zcomp

`zcomp` is the core of zigix's compositor (GUI_SPEC §3.2, §3.3 in zigix-os): it serves the zwp
window protocol to clients, keeps the windows, decides focus and stacking, routes keyboard and
pointer, holds the clipboard, and composes damage-only frames for a `memory` backend and for
zigix's `/dev/gpu0`. It makes no system calls. The process that does (sockets, epoll, ioctls,
memfds) is `userspace/zcomp` in zigix-os. Why it is split there: `DECISIONS.md`.

The core, the client library and the demos are freestanding-safe; `zig build freestanding` (part
of `zig build test`) generates their code for x86_64- and aarch64-freestanding.

```sh
zig build test                          # unit, rule, property and golden tests + freestanding check
zig build test -Doptimize=ReleaseSafe   # the same; slower to build, much faster to run
zig build test -Dupdate-goldens=true && python3 -I tools/pack_goldens.py   # then look at the PNGs
zig build bench -Doptimize=ReleaseFast  # a dragged window, a window drawn whole, the menu
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig <empty dir>          # mutation tests
```

Builds and tests with Zig 0.16 and 0.17. Depends on `zraster`, `zfont`, `zwp` and `zui` (the
theme; the demos' widgets) by path.

## Modules

| module | what |
|---|---|
| `compositor` | `Compositor`: clients, windows, configure and commit, focus, input routing, clipboard, limits, damage, frame pacing |
| `platform` | what it needs for a client's memfd: seals and size, map read-only, close |
| `backend` | the backend interface, and `Memory` |
| `gpu` | the `/dev/gpu0` backend over a two-call `Device` (ioctl, sealed memory): two scanout buffers with ages, damage rectangles, flips, the hardware cursor |
| `input` | evdev records to events: packets, `SYN_DROPPED` and key-state resync, absolute ranges |
| `keymap` | the "us" layout: key code and modifiers to XKB keysym and text; `Options.layout` takes another from whoever runs zcomp |
| `access` | who may connect: the runtime directory's type, owner and mode; the peer's uid |
| `chrome` | the ground, borders, title bars, the list for Alt+Tab |
| `mark` | the Zigix Z beside the login box, which turns while a password is checked, and the end of that over a session's first frames; `mark/mark.zig` names the one of its ways to move that is used |
| `arrange` | where a maximised window or one in a half goes, and the order of Alt+Tab |

Four more modules for clients: `zcomp_client` (`client.zig`: one zui window over zwp, with the
configure, buffer and frame rules) `zcomp_demo` (`demo.zig`: the exit test's two
programs) `zcomp_login` (`login.zig`: the login screen, and the question before a setting of the machine is changed) and `zcomp_panel` (`panel.zig`: the bar of a
session, with a menu, programs, windows and the clock; `bar/` has what is in it and the styles that draw it). The last two show and ask, and
the program that runs them decides.

## Driving it

The process calls `addClient` (and `addPanel`, for the one connection that is the panel's),
`clientReadable`, `clientWritable`, `input`, `flipDone` and
`outputResized` as things happen, `tick` once per wake-up, and closes what `popClosed` names.
`deadline` is when `tick` is next needed if nothing happens: null while idle.

## Behaviour the protocol leaves to the compositor

- A window's first `configure` is 0×0: the client picks its size. After that the size changes
  only through a configure, one outstanding at a time; the edge opposite the dragged one stays.
- A click focuses and raises. A new window takes the focus and the top only from nobody or from
  its own client; otherwise it opens under the focused window. It is placed where it covers least. One
  that is larger than the display is told a size that fits, and its title's buttons are on the display.
- Clipboard and raise requests need the focus and the serial of a key or button event the client
  received in the last 5 seconds. Pointer enter and leave do not count. One without is ignored,
  not an error: focus may have moved while it was on its way.
- The display and the inputs can be given to another program of the seat: `pause` tells the clients that every
  key and button is up, `Gpu.letGo` gives the buffers back, and until `goOn` nothing is drawn, typed or told.
  A key that is held at `goOn` is nobody's until it was let go.
- A release goes only to the window that saw the press. `focus_out` means every key is up.
- Double click on a title, its button, Super+Up or dragging to the top edge maximises a window;
  Super+Left, Super+Right or dragging to a side puts it in that half. Super+Down, or dragging it
  away, gives it the place it had. It follows the output's size and the panel's.
- The minimise button, or Super+Down, takes a window off the screen; the panel's list or Alt+Tab
  brings it back. Alt+Tab goes from the window used last to the one before it, further with each
  Tab, back with Shift; Escape or a click leaves things as they were. Minimised windows come last,
  the latest first; the list holds 16. No window sees these keys, and the login
  screen (`kiosk`) has none of them.
- The close button sends `close` to the window's own client, which answers `ack_close` and then
  closes, saves or asks as it likes. Unanswered for 5 seconds (or the client speaks version 1),
  the window says "not responding" and its button ends that client at the next click; a late
  answer takes that back. Nothing is ever ended by time alone. Holding the button for 3 seconds
  ends any client, answered or not, with a warning after the first. Ending a client closes its
  connection, so all its windows go.
- The panel can have all windows closed, for a session that is to end (`panel_close_all`). One after another gets `close`,
  the front one first, and the next only when that one is gone: where the user keeps one, those behind it were not asked. A
  window with a question comes forward and is waited for, 5 minutes at most. One that does not answer in 5 seconds, or says
  nothing more in 15, is told to the panel, and ended only if its user then says so. Asked for again meanwhile, the question
  comes forward again, and nothing else. What a window says while the panel has the keyboard waits until the panel gives it
  back: no window can take it from the bar's question. `pause` is a no.
- The panel is whoever has the connection the process gave to `addPanel`; the protocol has no way
  to ask for it, and its requests from anyone else end that client. Its window lies along the
  bottom, over the others, which are kept clear of it. A click on it leaves the keyboard where it
  is, and it brings a window forward only with the serial of a click. While it is higher than its
  own height (a menu is open) it has the keyboard and every click, also those beside its window, and
  the window below gets the keyboard back. Each `panel_dock` is answered with a size.
- A bar that does not reach from edge to edge says where it is in its window (`panel_shape`): beside it nothing is
  drawn and clicks go to the windows below. What is maximised or in a half of the screen follows the panel's reserve.
- `setTheme` changes frames and background, and tells every client the theme's name; a client that starts is told after
  `welcome`. One of a version before 7 is not told.
- The background is drawn once for each size of the output and copied from there. A frame is painted from the topmost
  window that hides what is below it, in each part by itself, so a dragged window costs its frame and what it uncovers.
- For its menu the bar is only as high as the menu needs, and the menu is in the first frame of that
  height. The memory of both heights is kept: opening the menu again takes none.
- The program the panel says it started (`panel_launch`) gets the keyboard as its window opens:
  once, within 10 seconds, and not if the user pressed anything since. It is told by its process
  id, which the caller sets from SO_PEERCRED (`Client.pid`).
- Any other client may do the same for a child it started (`launch`), while its window has the
  keyboard: one child for each key or click it got. It counts for the child's first window, if the
  process that connects is still a child of the client's (`Client.parent`, which the caller reads as
  it accepts the connection) and the client still has the keyboard.
- The clipboard is read only when the user pastes: with Ctrl+V, Ctrl+Shift+V or Shift+Insert in that
  client's window, once for each time. No other key or click gives leave.
- The Super key by itself is the panel's (`panel_menu`), for its menu.
- A window that moves or grows under the pointer is told where the pointer is in it now.
- `client.App` drops a press, and the Super key, that was sent before the first frame with a menu or dialog was shown:
  events come in order, so what is before that frame's `frame_done` was meant for what was there before.
- The panel hears of new windows, titles and the keyboard's place every 50 ms at most, 32 at a
  time and only once it has read the last: no program can drown it by what it does with its own
  windows.
- `kiosk`, for the login screen: one client with one window, centred, without a title bar.
- Key repeat is zcomp's (500 ms, then every 40 ms); a device's own repeats are ignored.
- Frames are at most 60 a second. `frame_done` comes when the flip has completed.
- Defaults per client: 64 windows, 1024 buffers, 256 MiB mapped (whole pages, destroyed buffers
  still on screen included), 4000 messages a second with bursts of 8000, 512 messages waiting
  unread (pointer motion is merged). 64 clients.

## Tests

- **Rules** (`src/testing/rules.zig`): one or more tests per rule of §3.2, sent as encoded
  messages, each checking what must not happen as well as what must. The fake platform fails a
  test in which zcomp leaks or double-closes a descriptor or mapping.
- **Anchor**: every key code below 128 under Shift, Lock, Control and Num Lock agrees with
  libxkbcommon (`src/testdata/xkb-us.txt`, made by `tools/xkb_anchor.py`).
- **Property**: damage-only frames on two alternating buffers equal a composition from scratch,
  with random drawing, dragging, stacking and a resize (25 seeds × 60 frames, scales 1 and 2);
  the same for what the *host* holds behind `/dev/gpu0`, with a busy device (12 × 80).
- **Hostile**: 60 runs of random and mutated messages; the other client carries on.
- **Goldens** (drift locks, not anchors: the hashes are of this code's own output): the script
  `goldens/session.txt` played into the two demos, and `goldens/login.txt` into the login
  screen, at scales 1 and 2. zigix-os's `tools/zcomp-exit-test.py` and its login test play
  the same scripts into QEMU and require the real display to match the scale 1 goldens exactly.
- **Mutation**: `MUTATIONS.md`.
