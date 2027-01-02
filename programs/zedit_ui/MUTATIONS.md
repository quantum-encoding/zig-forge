# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the suite and records what turned
red (at most three tests are named). Reproduce with:

```sh
python3 -I tools/mutate.py <zig> <empty dir>
```

Recorded with Zig 0.17.0: 57 mutations, 57 red. A mutant that does not compile is reported as invalid,
never as caught.

| mutation | what breaks | tests that turned red |
|---|---|---|
| `segment-empty` | a row begins at the end of a line | rows: a random text has all of its bytes in order, whichever way it is gone through |
| `segment-letter` | a line is cut inside a character | rows: a random text has all of its bytes in order, whichever way it is gone through |
| `blank-breaks` | a blank past the edge begins a row | goldens: a text, its menus, and the questions; rows: words stay whole, blanks stay with the word before them |
| `words-cut` | words are cut at the edge | goldens: a text, its menus, and the questions; rows: words stay whole, blanks stay with the word before them |
| `return-shown` | the return before a line's end is part of the line | Enter keeps the blanks of the line and the file's ends of lines; Tab indents as the file does; rows: a random text has all of its bytes in order, whichever way it is gone through; rows: words stay whole, blanks stay with the word before them |
| `mark-shown` | a byte order mark is shown | a byte order mark is before the first row |
| `inside-letter` | a click goes between a letter and its mark | places: a picture made of two is one character, though the joiner between them is spelled out |
| `row-end-next` | End goes to the next row | in a wrapped line Home, End, Up and Down go by rows first |
| `goal-forgotten` | going through a short line forgets the cell | moving: by characters, words, rows and lines; Shift takes along |
| `mark-erased` | a byte order mark can be erased | a byte order mark stays, whatever is done |
| `left-of-selection` | Left goes on from the cursor, not from what is selected | moving: by characters, words, rows and lines; Shift takes along |
| `paste-raw` | what is pasted keeps its ends of lines | copying, cutting and pasting; what is pasted gets this file's ends of lines |
| `paste-binary` | anything can be pasted | copying, cutting and pasting; what is pasted gets this file's ends of lines |
| `read-only-typed` | a file that is read only can be typed into | a file one may not write to is read only, in so many words, and can be saved as another |
| `too-large-typed` | a text may grow past the limit | a text does not grow past the limit, and can still be made shorter |
| `enter-bare` | a new line does not keep the blanks | Enter keeps the blanks of the line and the file's ends of lines; Tab indents as the file does |
| `indent-reached` | a line that is only reached is indented | Enter keeps the blanks of the line and the file's ends of lines; Tab indents as the file does |
| `row-stale` | a row that is another is not drawn again | random keys and clicks: the text is that of a plain list, and what is drawn again is enough |
| `cursor-stale` | the cursor's going is not drawn | random keys and clicks: the text is that of a plain list, and what is drawn again is enough |
| `bar-stale` | the scroll bar is not drawn again | random keys and clicks: the text is that of a plain list, and what is drawn again is enough |
| `triple` | three clicks are two | the mouse: a click, a word, a line, dragging, and with Shift |
| `menu-moves` | the menu on what is selected unselects it | goldens: a text, its menus, and the questions; the mouse: a click, a word, a line, dragging, and with Shift |
| `pull-on` | the view goes on by itself after the button is let go | held beyond the edge the view goes on by itself, and stops when let go |
| `raw-told` | a text is told with what is in it | describe: rows as they are drawn, and the row of the cursor as the value |
| `nul-opened` | a file with NULs is opened | what is refused, and in which words |
| `cut-refused` | a character between two parts is taken for damage | characters cut by the parts a file is read in are whole |
| `pipe-opened` | a pipe is opened | what is refused, and in which words |
| `unwritable` | a file one may not write to is opened to edit | a file one may not write to is read only, in so many words, and can be saved as another; goldens: a text, its menus, and the questions |
| `other-key` | a link and its file have two journals | unsaved text of a file is found by either of its names |
| `kept-late` | unsaved text is kept only after a pause | how long unsaved text waits: a second of quiet, five at the most; nothing waits in an idle window |
| `kept-not` | unsaved text is not kept | after a crash unsaved text is offered: by the file, and by an empty window; closing: nothing to ask about, or Save, Don't save and Cancel; goldens: a text, its menus, and the questions (+3) |
| `forget-not` | text that was not wanted is offered again | closing: nothing to ask about, or Save, Don't save and Cancel |
| `theirs-gone` | a file that somebody changed is written over | changed by somebody else: asked at saving; mine, theirs or neither; goldens: a text, its menus, and the questions |
| `end-silent` | a program that is told to end keeps nothing | after a crash unsaved text is offered: by the file, and by an empty window |
| `close-unasked` | closing loses what is unsaved | a file one may not write to is read only, in so many words, and can be saved as another; closing with Save when it cannot be saved keeps the window; closing: nothing to ask about, or Save, Don't save and Cancel (+1) |
| `close-default` | Enter is no to saving | closing a new text with Save goes on once it has a name; closing: nothing to ask about, or Save, Don't save and Cancel; goldens: a text, its menus, and the questions |
| `close-failed` | the window closes though it was not saved | closing with Save when it cannot be saved keeps the window |
| `close-later` | a window that was not closed closes by a later saving | closing a new text with Save goes on once it has a name |
| `theirs-default` | Enter is yes to writing over somebody's changes | changed by somebody else: asked at saving; mine, theirs or neither; goldens: a text, its menus, and the questions |
| `replace-default` | Enter is yes to replacing a file | a new text asks where it goes, and asks before it takes the place of another |
| `replace-unasked` | a name that is taken is not asked about | a new text asks where it goes, and asks before it takes the place of another |
| `failure-silent` | what went wrong with saving is not told | closing with Save when it cannot be saved keeps the window |
| `name-raw` | a name is shown with what is in it | a name with what does not show is shown spelled out, and kept as it is |
| `title-raw` | the title has a name with what is in it | a name with what does not show is shown spelled out, and kept as it is |
| `search-stale` | a search goes on in a text that has changed | a long search goes by parts, and Esc ends it |
| `search-hangs` | Esc does not end a search | a long search goes by parts, and Esc ends it |
| `later-lost` | "Later" throws the text away | after a crash unsaved text is offered: by the file, and by an empty window |
| `state-naming` | a text that still needs a name counts as kept | asked to close, it says whether the user has still to answer, or keeps it |
| `state-menu` | an open menu keeps the window from asking | asked to close, it says whether the user has still to answer, or keeps it |
| `replace-other` | what was selected by hand is replaced | replacing: one by one, all as one step, as it is typed, and not in what is read only |
| `replace-memory` | a replacement may take any amount of memory | replacing in a large text can be stopped, and leaves it as it was; nor does it grow past the limit |
| `replace-huge` | replacing makes a text past the limit | replacing in a large text can be stopped, and leaves it as it was; nor does it grow past the limit |
| `replace-half` | a replacing that is stopped leaves what it did | replacing in a large text can be stopped, and leaves it as it was; nor does it grow past the limit |
| `replace-read-only` | what is read only is replaced in | replacing: one by one, all as one step, as it is typed, and not in what is read only |
| `view-damaged` | any size in the settings is taken | how a text is shown is remembered for the next window; a damaged file is as none |
| `view-others` | the other lines of the settings are lost | how a text is shown is remembered for the next window; a damaged file is as none |
| `view-silent` | a choice that is not kept is not told | how a text is shown is remembered for the next window; a damaged file is as none |
