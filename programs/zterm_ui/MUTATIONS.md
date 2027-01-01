# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the suite and records what turned
red (at most three tests are named). Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig <empty dir>
```

Recorded 24 Dec 2026 with Zig 0.16.0: 67 mutations, 67 red. A mutant that does not compile is
reported as invalid, never as caught. One survived its first run, `focus-unasked`: nothing
looked whether the focus is told to a program that did not ask.

`folder-raw` was added and run on 31 Dec 2026, with Zig 0.17.0: red.

On the same day, in ReleaseSafe with the sources of 42bc17e0: `select-wide` was written anew, for its text had come to stand in two
places, and `wide-said` is the other one. It survived: in the test the wide character was the last of its line, where the space for
its right half is trimmed. With a letter behind it, it is red, and so are `hidden-said`, `same-ink-said` and `instead-raw`,
which are for what the window tells and for the folder a shell begins in.

| mutation | what breaks | tests that turned red |
|---|---|---|
| `super-typed` | keys with Super are typed | text is sent as it is, Control's too, and after ESC with Alt |
| `app-cursor` | cursor keys ignore the application mode | every key is what terminfo says xterm-256color sends; keys reach the program, Tab too, and the terminal's answers do |
| `mods-order` | Alt and Control are told apart wrongly | a program that reads keys gets the key that was pressed, in both cursor modes; every key is what terminfo says xterm-256color sends |
| `f-keys` | F11 is counted straight on from F10 | a program that reads keys gets the key that was pressed, in both cursor modes; every key is what terminfo says xterm-256color sends |
| `backspace-bs` | Backspace sends ^H | every key is what terminfo says xterm-256color sends; text is sent as it is, Control's too, and after ESC with Alt |
| `alt-lost` | Alt is not told with text | text is sent as it is, Control's too, and after ESC with Alt |
| `mouse-unasked` | motion is told to who asked for buttons | copy: a program that asked for the mouse has it, but for Shift; pulling past the edge scrolls; mouse: a program gets what it asked for and no more |
| `mouse-hover` | hovering is told to who asked for dragging | mouse: a program gets what it asked for and no more |
| `mouse-wrap` | a far column is told as another | mouse: a program gets what it asked for and no more |
| `mouse-release` | the old encoding names the button let go | mouse: a program gets what it asked for and no more |
| `feed-raw` | printable runs are taken inside a sequence | a picture held back is not shown half done, nor for ever; a program can neither read the clipboard nor leave something for it, nor pictures; a title is told once, clean (+8) |
| `history-moves` | the view moves while one reads further up | scrolling back stays where it is while lines are added, and typing returns; the oldest lines go, and one who reads them is not left with others' pictures |
| `history-end` | the oldest lines go without a repaint | the oldest lines go, and one who reads them is not left with others' pictures |
| `alt-stale` | changing to the other screen while scrolled back repaints nothing | hostile: random and broken output, sizes, wheel and keys; every picture is whole |
| `answers-lost` | the terminal's answers are not sent | a program can neither read the clipboard nor leave something for it, nor pictures; keys reach the program, Tab too, and the terminal's answers do |
| `sync-ignored` | a held back picture is shown half done | a picture held back is not shown half done, nor for ever |
| `sync-forever` | a picture never let go is never shown | a picture held back is not shown half done, nor for ever; hostile: random and broken output, sizes, wheel and keys; every picture is whole |
| `row-damage` | rows are damaged one off when scrolled back | braille: each bit is its dot, where Unicode's chart has it; copy: it stays with its text as that scrolls, into the history, and goes when the text does; hostile: random and broken output, sizes, wheel and keys; every picture is whole |
| `cursor-trail` | the cursor stays where it was | hostile: random and broken output, sizes, wheel and keys; every picture is whole |
| `cursor-shape` | a new cursor shape is not shown | hostile: random and broken output, sizes, wheel and keys; every picture is whole |
| `focus-untold` | the program is not told of the focus | keys reach the program, Tab too, and the terminal's answers do |
| `focus-unasked` | the focus is told unasked | keys reach the program, Tab too, and the terminal's answers do |
| `cursor-hollow` | the cursor looks the same without the keyboard | goldens: a shell's screen, its colours and lines, with and without the keyboard |
| `sent-twice` | what was sent is sent again | copy: a program that asked for the mouse has it, but for Shift; pulling past the edge scrolls; keys reach the program, Tab too, and the terminal's answers do; paste: several lines into a shell are asked about, with no as the answer to Enter (+2) |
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
| `instead-raw` | the name of the folder it begins in is obeyed | the folder a shell begins in instead is told of, and its name does nothing |
| `folder-raw` | the name of a folder that did not open is obeyed | a folder the shell could not begin in is told of, and its name does nothing |
| `title-again` | a title is told again and again | a title is told once, clean |
| `title-broken` | a broken title is passed on | a title is told once, clean |
| `paste-controls` | control characters in a paste reach the program | paste: only text, whatever is in it, and a program that can tell is told |
| `paste-c1` | the eight-bit controls are let through | paste: only text, whatever is in it, and a program that can tell is told |
| `paste-broken` | bytes that are no UTF-8 are passed on | paste: only text, whatever is in it, and a program that can tell is told |
| `paste-unmarked` | a program that asked is not told where a paste ends | paste: only text, whatever is in it, and a program that can tell is told; paste: several lines into a shell are asked about, with no as the answer to Enter |
| `paste-crlf` | a line end of two characters is two | paste: only text, whatever is in it, and a program that can tell is told |
| `paste-count-cr` | a Return in a paste is not counted as a line's end | paste: several lines into a shell are asked about, with no as the answer to Enter |
| `paste-unasked` | several lines go to a shell unasked | goldens: a shell's screen, its colours and lines, with and without the keyboard; paste: several lines into a shell are asked about, with no as the answer to Enter |
| `paste-default` | Enter pastes when asked | goldens: a shell's screen, its colours and lines, with and without the keyboard; paste: several lines into a shell are asked about, with no as the answer to Enter |
| `paste-always` | any answer pastes | paste: several lines into a shell are asked about, with no as the answer to Enter |
| `paste-second` | a second paste takes the place of the one asked about | paste: several lines into a shell are asked about, with no as the answer to Enter |
| `paste-cut` | a paste that is too long is sent in part | paste: the keys ask for it, and the program is sent nothing until it comes |
| `paste-key-typed` | the key that pastes is typed too | paste: the keys ask for it, and the program is sent nothing until it comes |
| `select-backwards` | dragging back selects nothing | copy: a program that asked for the mouse has it, but for Shift; pulling past the edge scrolls; copy: what was dragged over, either way, line by line, without the empty ends |
| `select-blanks` | the empty end of a line is copied | copy: a line that goes on in the next is one; wide and hidden characters; copy: a program that asked for the mouse has it, but for Shift; pulling past the edge scrolls; copy: it stays with its text as that scrolls, into the history, and goes when the text does (+1) |
| `select-wrapped` | a line that was too long is copied as two | copy: a line that goes on in the next is one; wide and hidden characters |
| `select-hidden` | hidden text is copied | copy: a line that goes on in the next is one; wide and hidden characters |
| `select-wide` | a wide character is copied with its other half | copy: a line that goes on in the next is one; wide and hidden characters |
| `hidden-said` | the window says text that is hidden | describe: the lines that can be read, and neither what is hidden nor what has scrolled away |
| `same-ink-said` | the window says text in the colour of its ground | describe: the lines that can be read, and neither what is hidden nor what has scrolled away |
| `wide-said` | the window says a wide character with its other half | describe: the lines that can be read, and neither what is hidden nor what has scrolled away |
| `select-stale` | what is copied is not what the screen shows | copy: it stays with its text as that scrolls, into the history, and goes when the text does |
| `select-screen` | a selection outlives its screen | copy: it stays with its text as that scrolls, into the history, and goes when the text does |
| `select-resize` | a selection outlives a new size | copy: it stays with its text as that scrolls, into the history, and goes when the text does |
| `select-steals` | the pointer selects in a program that asked for it | copy: a program that asked for the mouse has it, but for Shift; pulling past the edge scrolls; the wheel is the program's when it asked for the mouse, and arrows on its own screen |
| `select-history` | a selection does not stay with its text | copy: a program that asked for the mouse has it, but for Shift; pulling past the edge scrolls; copy: it stays with its text as that scrolls, into the history, and goes when the text does |
| `select-edge` | pulling past the edge does not scroll | copy: a program that asked for the mouse has it, but for Shift; pulling past the edge scrolls |
| `click-late` | two slow clicks are a double click | copy: a double click takes the word |
| `click-elsewhere` | two clicks in two places are a double click | copy: a double click takes the word |
| `click-blank` | a double click beside a word takes it | copy: a double click takes the word |
| `braille-order` | Braille dots are in the wrong places | braille: each bit is its dot, where Unicode's chart has it; goldens: a shell's screen, its colours and lines, with and without the keyboard |
| `missing-marks` | a mark the font lacks is an empty box | goldens: a shell's screen, its colours and lines, with and without the keyboard |
