# web-platform-tests

Tests of the web's standards, shared by the makers of browsers:
<https://github.com/web-platform-tests/wpt>, commit `268d47fe0e5c674060fc32e088cf956d754715b0`,
BSD 3-clause (`LICENSE.md`). `tools/wpt.py` copied them; `zig build wpt` runs them, and so does
`zig build test`.

```sh
zig build wpt                          # all, compared with results.txt
zig build wpt -Dwpt=dom/events/        # some, with what fails in them
zig build wpt -Dupdate-wpt             # rewrite results.txt; new failures get a "?" that needs a reason
```

## Which

Whole folders, by what React, Svelte and ordinary sites use, not by what passes: DOM, events,
timers, microtasks, animation frames, scripts and modules, templates, forms, history and location,
focus, `fetch`, `XMLHttpRequest`, URLs, blobs and files, custom elements, the resize and intersection
observers, message channels.

Left out by the name of the file: drafts (`.tentative`), tests a person has to carry out
(`-manual`), tests that need HTTPS or HTTP/2, tests for workers only, tests compared by picture and
crash tests.

Three changes: `.any.js` and `.window.js` tests have the page that the tests' own server would make
for them; `resources/testharnessreport.js` writes to the console; `resources/WebIDLParser.js` has the
name that server gives it. There is no server behind the tests: a file is a file, so what needs a
Python handler, a header, a template or a second host fails and is listed.

## results.txt

Every file with how many of its subtests pass. A file that does not pass whole has a reason; the
meanings stand at the top. The run fails when any number differs, for better or worse.

A total counts only the subtests a file got as far as naming, and a file that stops early names few.
So one mended thing can add thousands. The same 547 files of `dom` counted 7,266 subtests before
names, namespaces and documents followed the DOM standard, and 52,611 after: `dom/ranges` went from
115 to 40,246, `dom/nodes` from 6,031 to 9,691. Compare files that pass whole, or a folder with
itself, not percentages of the total.

## Now

| Folder | Files whole | Subtests |
|---|---|---|
| `FileAPI` | 34 of 65 | 692 of 853 |
| `custom-elements` | 26 of 207 | 2,688 of 4,074 |
| `dom/abort` | 4 of 6 | 35 of 37 |
| `dom/collections` | 12 of 12 | 60 of 60 |
| `dom/events` | 77 of 180 | 659 of 881 |
| `dom/lists` | 4 of 5 | 188 of 189 |
| `dom/nodes` | 206 of 310 | 7,951 of 10,376 |
| `dom/ranges` | 29 of 45 | 40,163 of 40,747 |
| `dom/traversal` | 15 of 18 | 1,602 of 1,610 |
| `fetch` | 56 of 170 | 1,268 of 2,399 |
| `html/browsers/history` | 52 of 147 | 99 of 400 |
| `html/dom/elements` | 41 of 61 | 1,586 of 1,818 |
| `html/interaction/focus` | 14 of 60 | 59 of 148 |
| `html/semantics/forms` | 252 of 500 | 4,075 of 5,582 |
| `html/semantics/scripting-1` | 200 of 538 | 1,580 of 2,988 |
| `html/webappapis/animation-frames` | 11 of 12 | 15 of 15 |
| `html/webappapis/microtask-queuing` | 3 of 4 | 8 of 8 |
| `html/webappapis/scripting` | 42 of 109 | 1,037 of 1,646 |
| `html/webappapis/timers` | 14 of 18 | 24 of 26 |
| `intersection-observer` | 43 of 168 | 214 of 427 |
| `resize-observer` | 17 of 36 | 76 of 103 |
| `url` | 17 of 33 | 7,390 of 9,327 |
| `webmessaging` | 71 of 139 | 146 of 235 |
| `xhr` | 61 of 332 | 512 of 1,455 |
| all | 1,301 of 3,175 | 72,127 of 85,404 |

Why files do not pass whole, by the first thing they use that is missing; many need several:
frames 615, server 376, newer 229, gap 163, driver 146, shadow 61, workers 49, internals 34, svg 30, xml 25, animation 23, builtins 22, sync 15, origin 14, channel 13, write 12, media 7, idna 7, surrogates 6, idl 6, time 6, streams 5, import 4, layout 3, encodings 2, nonce 1.
