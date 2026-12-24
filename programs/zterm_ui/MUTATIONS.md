# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the suite and records what turned
red (at most three tests are named). Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig <empty dir>
```

Recorded 24 Dec 2026 with Zig 0.16.0: 39 mutations, 39 red. A mutant that does not compile is
reported as invalid, never as caught. One survived its first run, `focus-unasked`: nothing
looked whether the focus is told to a program that did not ask.

| mutation | what breaks | tests that turned red |
|---|---|---|
| `super-typed` | keys with Super are typed | text is sent as it is, Control's too, and after ESC with Alt |
| `app-cursor` | cursor keys ignore the application mode | every key is what terminfo says xterm-256color sends; keys reach the program, Tab too, and the terminal's answers do |
| `mods-order` | Alt and Control are told apart wrongly | a program that reads keys gets the key that was pressed, in both cursor modes; every key is what terminfo says xterm-256color sends |
| `f-keys` | F11 is counted straight on from F10 | a program that reads keys gets the key that was pressed, in both cursor modes; every key is what terminfo says xterm-256color sends |
| `backspace-bs` | Backspace sends ^H | every key is what terminfo says xterm-256color sends; text is sent as it is, Control's too, and after ESC with Alt |
| `alt-lost` | Alt is not told with text | text is sent as it is, Control's too, and after ESC with Alt |
| `mouse-unasked` | motion is told to who asked for buttons | mouse: a program gets what it asked for and no more |
| `mouse-hover` | hovering is told to who asked for dragging | mouse: a program gets what it asked for and no more |
| `mouse-wrap` | a far column is told as another | mouse: a program gets what it asked for and no more |
| `mouse-release` | the old encoding names the button let go | mouse: a program gets what it asked for and no more |
| `feed-raw` | printable runs are taken inside a sequence | a picture held back is not shown half done, nor for ever; a program can neither read the clipboard nor leave something for it, nor pictures; a title is told once, clean (+3) |
| `history-moves` | the view moves while one reads further up | scrolling back stays where it is while lines are added, and typing returns; the oldest lines go, and one who reads them is not left with others' pictures |
| `history-end` | the oldest lines go without a repaint | the oldest lines go, and one who reads them is not left with others' pictures |
| `alt-stale` | changing to the other screen while scrolled back repaints nothing | hostile: random and broken output, sizes, wheel and keys; every picture is whole |
| `answers-lost` | the terminal's answers are not sent | a program can neither read the clipboard nor leave something for it, nor pictures; keys reach the program, Tab too, and the terminal's answers do |
| `sync-ignored` | a held back picture is shown half done | a picture held back is not shown half done, nor for ever |
| `sync-forever` | a picture never let go is never shown | a picture held back is not shown half done, nor for ever; hostile: random and broken output, sizes, wheel and keys; every picture is whole |
| `row-damage` | rows are damaged one off when scrolled back | hostile: random and broken output, sizes, wheel and keys; every picture is whole |
| `cursor-trail` | the cursor stays where it was | hostile: random and broken output, sizes, wheel and keys; every picture is whole |
| `cursor-shape` | a new cursor shape is not shown | hostile: random and broken output, sizes, wheel and keys; every picture is whole |
| `focus-untold` | the program is not told of the focus | keys reach the program, Tab too, and the terminal's answers do |
| `focus-unasked` | the focus is told unasked | keys reach the program, Tab too, and the terminal's answers do |
| `cursor-hollow` | the cursor looks the same without the keyboard | goldens: a shell's screen, its colours and lines, with and without the keyboard |
| `sent-twice` | what was sent is sent again | keys reach the program, Tab too, and the terminal's answers do; the wheel is the program's when it asked for the mouse, and arrows on its own screen |
| `typing-stays` | typing leaves the view up in the history | scrolling back stays where it is while lines are added, and typing returns |
| `cell-clamp` | the pointer outside is a cell that is not there | the wheel is the program's when it asked for the mouse, and arrows on its own screen |
| `wheel-direction` | the wheel is upside down | hostile: random and broken output, sizes, wheel and keys; every picture is whole; scrolling back stays where it is while lines are added, and typing returns |
| `wheel-alt` | the wheel does nothing on a program's own screen | the wheel is the program's when it asked for the mouse, and arrows on its own screen |
| `size-repeated` | the size is told though it is the same | a new size is told once, and keeps the text |
| `size-untold` | a new size is not told | a new size is told once, and keeps the text |
| `bold-plain` | bold looks plain | goldens: a shell's screen, its colours and lines, with and without the keyboard |
| `hidden-shown` | hidden text is shown | goldens: a shell's screen, its colours and lines, with and without the keyboard |
| `inverse` | inverse video is not | goldens: a shell's screen, its colours and lines, with and without the keyboard |
| `box-font` | box drawing comes from the font | goldens: a shell's screen, its colours and lines, with and without the keyboard; hostile: random and broken output, sizes, wheel and keys; every picture is whole |
| `close-no-question` | closing never asks | closing asks while a program runs in it |
| `close-default` | Enter closes when asked | closing asks while a program runs in it; goldens: a shell's screen, its colours and lines, with and without the keyboard |
| `close-any` | any answer closes | closing asks while a program runs in it |
| `title-again` | a title is told again and again | a title is told once, clean |
| `title-broken` | a broken title is passed on | a title is told once, clean |
