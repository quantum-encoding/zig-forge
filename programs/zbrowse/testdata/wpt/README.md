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
name that server gives it.

## The server

The tests expect their own server, which runs Python. `tools/wpt_server.zig` takes its place: files
with their `.headers`, templates, pipes, and an answer written by hand for each Python file that the
chosen tests ask for. It has two origins, by port, and listens on this computer only; no test needs a
network and nothing runs Python. Where the original waits seconds, it waits a fifth of a second at
most, and an answer without an end stops after a hundred pieces.

Pages may ask only their own origin, and no switch changes that. So the tests are opened by a program
of their own, `src/wpt_page.zig`, whose one difference is that a page may ask the other port; CORS
then has to do its work, and is what they test. It is built for the tests and not installed with the
browser.

```sh
zig build wpt-tools
zig-out/wpt/wpt --serve testdata/wpt       # prints the address; look at a test in any browser
zig-out/wpt/wpt-page <address of a test>   # what zbrowse makes of it
```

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
| `FileAPI` | 39 of 65 | 739 of 840 |
| `custom-elements` | 30 of 207 | 2,736 of 4,142 |
| `dom/abort` | 4 of 6 | 35 of 37 |
| `dom/collections` | 12 of 12 | 60 of 60 |
| `dom/events` | 77 of 180 | 658 of 872 |
| `dom/lists` | 4 of 5 | 188 of 189 |
| `dom/nodes` | 207 of 310 | 7,955 of 9,721 |
| `dom/ranges` | 29 of 45 | 40,160 of 40,248 |
| `dom/traversal` | 15 of 18 | 1,602 of 1,610 |
| `fetch` | 92 of 170 | 1,931 of 2,337 |
| `html/browsers/history` | 54 of 147 | 102 of 415 |
| `html/dom/elements` | 42 of 61 | 1,646 of 1,818 |
| `html/interaction/focus` | 14 of 60 | 55 of 142 |
| `html/semantics/forms` | 270 of 500 | 4,073 of 5,263 |
| `html/semantics/scripting-1` | 242 of 538 | 1,664 of 2,742 |
| `html/webappapis/animation-frames` | 11 of 12 | 15 of 15 |
| `html/webappapis/microtask-queuing` | 3 of 4 | 8 of 8 |
| `html/webappapis/scripting` | 61 of 109 | 1,415 of 1,646 |
| `html/webappapis/timers` | 15 of 18 | 25 of 26 |
| `intersection-observer` | 49 of 168 | 223 of 425 |
| `resize-observer` | 18 of 36 | 79 of 103 |
| `url` | 18 of 33 | 7,557 of 9,327 |
| `webmessaging` | 72 of 139 | 147 of 231 |
| `xhr` | 155 of 332 | 974 of 1,455 |
| all | 1,533 of 3,175 | 74,047 of 83,672 |

Why files do not pass whole, by the first thing they use that is missing; many need several:
frames 614, newer 238, driver 146, sync 93, shadow 61, workers 49, import 40, internals 34, xml 34, whole 34, svg 31, referrer 29, gap 23, animation 23, builtins 22, origin 17, layout 14, cache 14, write 12, password 11, idna 11, disputed 9, streams 8, media 7, cookies 7, time 6, method 6, quota 6, charset 6, idl 5, surrogates 5, server 5, tls 4, nonce 4, bytes 3, carry 3, touch 2, editing 2, address 2, range 1, names 1.

A page's clock ends five seconds ahead of the real one, so some slow tests that would report a part of their subtests are `unfinished` here.
