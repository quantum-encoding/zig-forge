# Mutation tests

Each mutation breaks one thing in the source, runs the whole suite (`zig build test`: unit,
property and golden tests and the freestanding check), and records what turned red; the file
is restored after each run. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig      # from programs/zui, clean tree
```

Recorded 16 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 26 mutations, 26 red, none
survived. A mutant that does not compile is reported as an invalid mutation, never as caught.

Writing the list found one gap, closed by a test before the run: nothing checked that a text
field lets Tab move focus on (`field-eats-tab`); a test with two fields now does. The run left
two survivors, each closed by a new test and then run again (their rows below come from that
second run; a test added later can only turn more mutants red, so the other rows stand):
- `focus-back-forward`: with two focusable widgets, forward and backward traversal reach the
  same one; a test now walks three.
- `scroll-unclamped`: `layout` clamps the offset again, so the only visible difference is at the
  end of the content, where the mutant swallows the wheel and repaints; a test now checks that
  the event passes on and nothing is repainted there.

The 4 `field-` rows at the end were added and run on 31 Dec 2026, all red. `field-click-kerning`
survived at first: the bundled fonts have no kerning, so its test has a font of its own.

The 2 `late-` rows are of 31 Dec 2026 too, in ReleaseSafe, both red. Without both lines the test of the question form in
`zcomp` is red as well.

The 2 `describe-` rows are of 31 Dec 2026, in ReleaseSafe with the sources of 42bc17e0, both red.

| mutation | file | result | goldens that differ | tests red |
|---|---|---|---|---|
| `describe-password`: a password that is typed is told | `src/widgets.zig` | red | none | 1: describe: a secret field tells neither its text nor how long it is |
| `describe-secret`: a secret that is shown for a while is told | `src/widgets.zig` | red | none | 1: describe: a secret field tells neither its text nor how long it is |
| `layout-no-remainder`: the flex remainder is dropped | `src/layout.zig` | red | none | 2: property: children and gaps never exceed the space, and fill it when a child flexes; the flex remainder goes to the first flex children |
| `layout-fixed-uncut`: a fixed child keeps its size when space runs out | `src/layout.zig` | red | none | 2: over-constrained: sizes are cut short, never overflow; property: children and gaps never exceed the space, and fill it when a child flexes |
| `edit-wipe-removed`: text taken out stays in the buffer | `src/edit.zig` | red | none | 1: text taken out leaves no copy in the buffer |
| `edit-wipe-cleared`: a cleared field keeps its text in the buffer | `src/edit.zig` | red | none | 1: text taken out leaves no copy in the buffer |
| `edit-controls`: control characters enter the buffer | `src/edit.zig` | red | none | 2: controls and ill-formed UTF-8 never enter the buffer; text field: typing, editing keys, Ctrl+A/E/U, Enter submits, controls refused |
| `edit-backspace-byte`: backspace removes one byte, not one code point | `src/edit.zig` | red | none | 3: backspace and delete remove whole code points; property: random edits keep the buffer well-formed and the cursor on a boundary; text field: typing, editing keys, Ctrl+A/E/U, Enter submits, controls refused |
| `edit-capacity`: insert writes one byte past the buffer | `src/edit.zig` | red | none | 1: a full buffer takes whole code points only |
| `theme-alpha-truncates`: rgba() alpha truncates instead of rounding | `src/theme.zig` | red | none | 1: colours: hex, hex with alpha, rgba() |
| `theme-scale-zero`: a theme may set scale 0 | `src/theme.zig` | red | none | 1: bad values are refused |
| `late-unattached`: a widget that comes into the tree after init never draws its changes | `src/ui.zig` | red | none | 1: a widget that comes into the tree after init draws its own changes |
| `late-overlay`: nor does one that comes into an overlay | `src/ui.zig` | red | none | 1: a widget that comes into the tree after init draws its own changes |
| `held-under-menu`: a button stays pressed under the menu that opened over it | `src/ui.zig` | red | none | 1: a button that is held is let go when a menu opens over it |
| `held-still-armed`: and a release there later clicks it | `src/widgets.zig` | red | none | 1: a button that is held is let go when a menu opens over it |
| `focus-back-forward`: Shift+Tab moves forward | `src/ui.zig` | red | none | 1: Shift+Tab goes backwards through three focusable widgets |
| `focus-old-not-damaged`: losing focus does not repaint the widget | `src/ui.zig` | red | none | 3: property: damage-driven repaint equals full repaint under random input (scale 1); property: damage-driven repaint equals full repaint under random input (scale 2); incremental repaint equals a full repaint |
| `no-capture`: a press does not capture the pointer | `src/ui.zig` | red | none | 2: a press focuses and captures; motion and release go to the captor until released; button: a click is a press and a release inside; Enter and Space click when focused |
| `overlay-not-modal`: input is not confined to the top overlay | `src/ui.zig` | red | dialog@1x, dialog@2x, menu@1x, menu@2x | 4: golden: the demo window, an open menu and a dialog at scales 1 and 2; a modal overlay takes all input and focus; closing it restores focus; dialog: modal; Tab moves between buttons; Enter answers; Escape answers with the last; menu: arrows skip disabled items, Enter activates, Escape and outside clicks close |
| `overlay-focus-lost`: closing an overlay does not restore focus | `src/ui.zig` | red | none | 2: a modal overlay takes all input and focus; closing it restores focus; menu: arrows skip disabled items, Enter activates, Escape and outside clicks close |
| `children-unclipped`: children are not clipped to their parent | `src/ui.zig` | red | dialog@1x, dialog@2x, menu@1x, menu@2x, window@1x, window@2x | 2: golden: the demo window, an open menu and a dialog at scales 1 and 2; property: damage-driven repaint equals full repaint under random input (scale 1) |
| `hover-damages-all`: hover repaints widgets that do not show it | `src/ui.zig` | red | none | 1: hover damages interactive widgets only |
| `overflow-ignored`: damage leaves out shadows and focus rings | `src/widget.zig` | red | none | 2: property: damage-driven repaint equals full repaint under random input (scale 1); property: damage-driven repaint equals full repaint under random input (scale 2) |
| `button-release-anywhere`: a release anywhere after a press clicks | `src/widgets.zig` | red | none | 1: button: a click is a press and a release inside; Enter and Space click when focused |
| `field-eats-tab`: a text field swallows Tab | `src/widgets.zig` | red | none | 1: text field: Tab and Shift+Tab move focus on instead of being typed |
| `field-click-kerning`: a click measures each character alone | `src/widgets.zig` | red | none | 1: text field: a click finds its place in a text whose letters are kerned |
| `field-long-unseen`: a field draws only the start of a long text | `src/widgets.zig` | red | none | 1: text field: the end of a text longer than the painter draws at once is seen |
| `field-all-kept`: typing over what is selected adds to it | `src/widgets.zig` | red | none | 1: text field: with all of it selected, what comes next takes its place, and a key that moves lets go |
| `field-all-stays`: moving the cursor leaves all selected | `src/widgets.zig` | red | none | 1: text field: with all of it selected, what comes next takes its place, and a key that moves lets go |
| `password-shown`: a password field shows its text | `src/widgets.zig` | red | menu@1x, menu@2x, window@1x, window@2x | 2: golden: the demo window, an open menu and a dialog at scales 1 and 2; text field: a password shows bullets, never the text |
| `list-scroll-into-view`: the selection scrolls one row short | `src/widgets.zig` | red | none | 1: list: arrows, Home/End, PageUp/PageDown move the selection and keep it in view |
| `list-wheel-unclamped`: the list wheel scrolls past the last row | `src/widgets.zig` | red | none | 1: list: arrows, Home/End, PageUp/PageDown move the selection and keep it in view |
| `scroll-unclamped`: a scroll view scrolls past its content | `src/widgets.zig` | red | none | 1: scroll view: at its limit the wheel repaints nothing and passes the event on |
| `menu-disabled-reachable`: arrows stop on disabled menu items | `src/widgets.zig` | red | none | 1: menu: arrows skip disabled items, Enter activates, Escape and outside clicks close |
| `menu-outside-stays`: a click outside leaves the menu open | `src/widgets.zig` | red | none | 1: menu: arrows skip disabled items, Enter activates, Escape and outside clicks close |
| `dialog-escape-first`: Escape answers with the first button | `src/widgets.zig` | red | none | 1: dialog: modal; Tab moves between buttons; Enter answers; Escape answers with the last |
| `dialog-fills-first`: the first button is filled, whichever Enter presses | `src/widgets.zig` | red | none | 1: dialog: the filled button is the one Enter presses, from the one it opens with on |
| `dialog-default-ignored`: a dialog opens on its first button | `src/widgets.zig` | red | none | 1: dialog: the filled button is the one Enter presses, from the one it opens with on |
| `baseline-off-pixel`: text baselines move a device pixel | `src/painter.zig` | red | dialog@1x, dialog@2x, menu@1x, menu@2x, window@1x, window@2x | 1: golden: the demo window, an open menu and a dialog at scales 1 and 2 |
| `box-no-padding`: a box ignores its padding | `src/widgets.zig` | red | dialog@1x, dialog@2x, menu@1x, menu@2x, window@1x, window@2x | 3: at scale 2 a 1-px border covers exactly two device columns; golden: the demo window, an open menu and a dialog at scales 1 and 2; box lays its children out with layout.distribute, inside its padding |
