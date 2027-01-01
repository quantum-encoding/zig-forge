# zui

`zui` is the pixel toolkit for zigix apps (GUI_SPEC §3.6): a retained widget tree behind a vtable
interface, box layout (fixed, flex and percentage), focus and pointer capture, modal overlays,
and damage-driven redraw, with label, button, text field, list, scroll view, menu and dialog
widgets, drawn through zraster and zfont in a theme loaded from TOML.

The core is freestanding-safe: no OS calls, no `std.posix`, `std.fs` or libc; allocators are
passed in. `zig build freestanding` (part of `zig build test`) builds, drives and paints a
window with every widget for `x86_64-freestanding` and `aarch64-freestanding`.

```sh
zig build test                          # unit, property and golden tests + freestanding check
zig build test -Dupdate-goldens=true    # rewrite goldens/ (PNG + manifest); look at the PNGs
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig   # mutation tests (MUTATIONS.md)
```

Builds and tests with Zig 0.16 and 0.17. Depends on `programs/zraster` and `programs/zfont`
(path dependencies) and imports `programs/zig_toml`.

## Model

- **Widgets** embed a `Node` (bounds in logical pixels, hover and focus, the `Ui`) and
  implement what they need of `measure`, `layout`, `paint`, `event`, `children`, `focusable`;
  `widget.make` fills in the rest. The concept is zig_tui's `widget.zig`, drawn in pixels.
- **Damage**: a widget that changes calls `node.invalidate()`, which damages what it draws:
  its bounds plus its declared `overflow` (a menu's shadow, a primary button's focus ring).
  `Ui.paint` repaints only the damaged region (ground, then the tree in order, then overlays,
  children clipped to their parents) and returns it in device pixels for the commit. An idle
  frame repaints nothing.
- **Input**: keys go to the focused widget, then Tab and Shift+Tab move focus in tree order;
  a press focuses the deepest focusable widget under the pointer and captures the pointer until
  release; the wheel bubbles from the widget under the pointer to the first that takes it.
- **Overlays**: menus and dialogs. Input is confined to the top overlay; a press outside is
  offered to it (a menu closes, a dialog ignores it); closing it restores the focus it took.
  A widget that holds the pointer when one opens gets `leave`, and not the release.
- **Scale**: the theme's `scale` turns logical pixels into device pixels. Whole logical pixels
  land on whole device pixels, and text baselines are whole logical pixels, so rules and text
  stay crisp at scale 2.

## Widgets

| widget | does |
|---|---|
| `Box` | a row or column; children sized by `layout.distribute` (fixed and percentage first, cut short when space runs out; flex by weight, the remainder a pixel at a time, filling the space exactly); padding, spacing, optional card |
| `Label` | one line of UI or monospace text |
| `Button` | click = press and release on it (dragging off cancels); Enter or Space when focused; primary style |
| `TextField` | single-line editing ported from zig_tui's `text_input` and moved to code points (`edit.zig`): Left/Right, Home/End, Backspace/Delete, Ctrl+A/E/U, Enter submits; controls and ill-formed UTF-8 never enter; click places the cursor; password mode shows bullets; scrolls to keep the cursor in view |
| `List` | rows with a selection: arrows, Home/End, Page Up/Down, Enter activates, click selects, the wheel scrolls; the selection stays in view |
| `ScrollView` | a viewport onto a taller child, scrolled by the wheel and clamped to the content, with a thumb |
| `Menu` | a popup overlay kept inside the window: arrows skip disabled items and wrap, Enter or a click activates, Escape or a click outside closes |
| `Dialog` | a modal overlay: a scrim, a card with a title, a wrapped message and buttons; Tab and the arrows move between buttons, Enter answers with the focused one, which is the filled one (`default` when it opens), Escape with the last |

## Theme

`theme.all` has the themes a user chooses from, by name: `src/dark.toml`, which is the desktop's standard, and
`src/light.toml`. Another is a file and a line in that list. `Ui.setTheme` changes the theme of a window that is open;
so that everything follows, a widget is given a `Tone` (what a colour is for) and not a colour. Tests hold every text
of these themes to a contrast of 4.5 to 1, and in the light one what can be used to 3 to 1.

`src/zinc.toml` is what a theme file is read over (GUI_SPEC §3.6): ground `#1c1c1e`, card `#232326`, card-2
`#2c2c30`, rule `rgba(255,255,255,0.08)`, ink `#f4f4f5`, ink-2 `#a1a1aa`, accent `#93b4f5`,
signal `#fbbf24`, danger `#f87171`; radius, font sizes and padding; `scale`. A theme file gives
any subset of the same keys over it; unknown keys are ignored, a known key with a bad value is
an error. Colours are `#rrggbb`, `#rrggbbaa` or `rgba(r, g, b, a)`. Besides the widgets' colours and sizes there are
sections for a window's `[frame]`, the session's `[bar]`, the `[icons]`, the `[background]` (a light around a point:
up to four colours and where each is), the same for the `[login]` screen, and the `[terminal]`.

`icons` draws the desktop's own icons as shapes (`zraster.path`), on a tile or in lines, at any size.

## Tests

- **Unit** tests: layout distribution, the edit buffer, colours and themes, focus traversal,
  capture, scroll bubbling, damage of focus and hover, overlays, and each widget's behaviour.
- **Property** tests: layout never exceeds its space and fills it when a child flexes (5000
  cases); random edits keep the buffer well-formed (20000); and the toolkit's own damage check:
  a demo window driven by random input (keys, typing, pointer, wheel, menus, dialogs, a label
  changing) is repainted from damage after every event and compared with a full repaint, at
  scale 1 (40 seeds × 60 events) and scale 2 (12 × 60), with nothing to repaint once idle. It
  found that shadows and focus rings drawn outside a widget's bounds were left stale, which
  `Node.overflow` fixes.
- **Crispness**: at scale 2 a 1-px border covers exactly two device columns.
- **Goldens** at scales 1 and 2 (`goldens/`): the demo window, an open menu, a dialog, in zinc; the icons in both themes.
- **Mutation** tests: `tools/mutate.py`, recorded in `MUTATIONS.md`.
