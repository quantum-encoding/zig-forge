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
focus, shadow trees and their CSS, `fetch`, `XMLHttpRequest`, URLs, blobs and files, custom elements, the resize and intersection
observers, message channels.

Left out by the name of the file: drafts (`.tentative`), tests a person has to carry out
(`-manual`), tests that need HTTPS or HTTP/2, tests for workers only, tests compared by picture and
crash tests.

Four changes: `.any.js` and `.window.js` tests have the page that the tests' own server would make
for them; `resources/testharnessreport.js` writes to the console; `resources/WebIDLParser.js` has the
name that server gives it; `resources/testdriver-vendor.js` is `tools/testdriver-vendor.js`.

## Clicks and keys

A test asks `testdriver.js` to click, type, press Tab or turn the wheel. The vendor file writes that to
the console as a list, and `src/wpt_page.zig` gives it to the page the way the window gives what a user
does, before the page's next task. There are a mouse, its wheel and a keyboard. A finger, a pen,
permissions and the names a screen reader would read are not there, and tests that need them fail and
say so.

## The server

The tests expect their own server, which runs Python. `tools/wpt_server.zig` takes its place: files
with their `.headers`, templates, pipes, and an answer written by hand for each Python file that the
chosen tests ask for. It has two origins, by port, and listens on this computer only; no test needs a
network and nothing runs Python. Where the original waits seconds, it waits a fifth of a second at
most, and an answer without an end stops after a hundred pieces. A page's clock in these tests stands
still while it waits, and scripts may take ten times as long as in the browser, so that they end the
same way on a busy or a slow computer. Six files of `dom/nodes`, `NodeList-static-length-getter-tampered-*`,
need that: in the browser a script is stopped at about the time they take.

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

A file that differs and could not reach the server is opened once more, and the run names it: with Zig
0.17.0 on macOS a connection by name fails now and then when a signal comes in between.
This is done on macOS only, where the lost connections explain the whole difference; the run says how
many there were and fails above five.

A total counts only the subtests a file got as far as naming, and a file that stops early names few.
So one mended thing can add thousands. The same 547 files of `dom` counted 7,266 subtests before
names, namespaces and documents followed the DOM standard, and 52,611 after: `dom/ranges` went from
115 to 40,246, `dom/nodes` from 6,031 to 9,691. Compare files that pass whole, or a folder with
itself, not percentages of the total.

## Now

| Folder | Files whole | Subtests |
|---|---|---|
| `css/css-shadow` | 70 of 97 | 342 of 412 |
| `custom-elements` | 59 of 207 | 3,021 of 4,285 |
| `dom/abort` | 4 of 6 | 35 of 37 |
| `dom/collections` | 12 of 12 | 60 of 60 |
| `dom/events` | 107 of 180 | 718 of 887 |
| `dom/lists` | 4 of 5 | 188 of 189 |
| `dom/nodes` | 220 of 310 | 7,979 of 10,382 |
| `dom/ranges` | 37 of 45 | 40,276 of 40,816 |
| `dom/traversal` | 15 of 18 | 1,602 of 1,610 |
| `fetch` | 94 of 170 | 1,945 of 2,405 |
| `FileAPI` | 40 of 65 | 741 of 853 |
| `html/browsers/history` | 54 of 147 | 102 of 416 |
| `html/dom/elements` | 46 of 61 | 1,661 of 1,820 |
| `html/interaction/focus` | 33 of 60 | 211 of 268 |
| `html/semantics/forms` | 313 of 500 | 4,457 of 5,584 |
| `html/semantics/scripting-1` | 268 of 538 | 1,926 of 3,042 |
| `html/webappapis/animation-frames` | 11 of 12 | 15 of 15 |
| `html/webappapis/microtask-queuing` | 3 of 4 | 8 of 8 |
| `html/webappapis/scripting` | 61 of 109 | 1,417 of 1,646 |
| `html/webappapis/timers` | 15 of 18 | 25 of 26 |
| `intersection-observer` | 51 of 168 | 226 of 430 |
| `resize-observer` | 21 of 36 | 84 of 105 |
| `shadow-dom` | 154 of 242 | 8,840 of 9,000 |
| `url` | 18 of 33 | 7,557 of 9,327 |
| `webmessaging` | 72 of 139 | 147 of 235 |
| `xhr` | 155 of 332 | 975 of 1,456 |
| all | 1,937 of 3,514 | 84,558 of 95,314 |

Why files do not pass whole, by the first thing they use that is missing; many need several:
frames 651, newer 241, sync 93, gap 61, layout 54, workers 49, builtins 47, xml 34, referrer 31, whole 31, svg
29, animation 27, touch 26, origin 18, disputed 14, cache 14, picker 14, write 12, password 11, idna 11,
import 11, legacy 10, drag 10, streams 8, media 7, cookies 7, method 6, quota 6, charset 6, idl 5, surrogates
5, server 5, editing 4, tls 4, nonce 4, bytes 3, carry 3, address 2, driver 1, range 1, names 1.
