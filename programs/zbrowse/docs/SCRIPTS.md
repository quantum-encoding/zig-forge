# Scripts in zbrowse

How a page's JavaScript is run, and what it may do. The engine is `../zig_js`; everything that
knows what a page is lives in `src/script/`.

## What a page's script may do

This table is the rule. `src/script/policy.zig` holds it as code and its tests check it.

| | allowed | refused |
|---|---|---|
| to run at all | only when switched on, and then only for a page in a local folder or file, or on `localhost`, `127.0.0.0/8` or `[::1]` | every other page, whatever the switch says |
| script code | from the page itself and its own origin | from any other origin, the public web included |
| files | with a folder as the target, every file in it that is not hidden: the folder is one origin, and what a page reads there it can send to the public web. With a single file as the target, none: the scripts, styles and pictures beside it load, and cannot be read | everything outside that folder; with a single file `fetch`, `XMLHttpRequest`, JSON and text modules and `cssRules` of the files beside it |
| programs, environment | nothing | all of it; there is no function for it |
| network | `fetch` and `XMLHttpRequest` over `http` and `https`: its own origin, and the public web under CORS | other addresses on this computer or its network, another port of `localhost` included |
| storage | nothing | cookies (`document.cookie` is always empty), `localStorage`, `sessionStorage`, IndexedDB: these names do not exist |
| the clock and random numbers | yes | |
| the window | its own page, title and address within its own origin | opening windows, the clipboard, notifications, downloads |

Two of the refusals are stricter than other browsers and cost real sites something: scripts from a
CDN do not run, and a page on one port of `localhost` cannot fetch from another. Each is one named
value in `policy.zig`, `code_from_other_origins` and `fetch_other_local_ports`, both `false`, with a
test for either setting. They can be opened once a page runs in a process of its own.

Limits for one page. Passing one ends the scripts of that page, not the page: what was drawn stays,
and the end is reported.

| | limit |
|---|---|
| memory of the engine, and all text and attributes scripts wrote | 256 MiB |
| nodes | 400 000 alive at once |
| one task (a script, a callback, an event) | 5 s, or 2 000 000 000 units of work |
| all scripts of a page in a command such as `shot` | 10 s |
| nested calls | 10 000, and 4 MiB of native stack |
| timers waiting | 10 000 |
| requests | 32 at once, 1 000 in all, 24 MiB each |
| lines written to the console | 1 000 |

Going too deep is an exception a script can catch, as in every browser. The others are not. Each
page has an engine of its own, with a random seed for its hash tables.

## Nodes and objects

A node is a number: its place in `Document.nodes`. A script that adds and removes elements all day
must neither run out of numbers nor hold one that has come to mean another node.

- **One collector.** The engine's garbage collector decides for both sides. The alternative, counting
  references across the border, leaks as soon as a listener on an element mentions the element, which
  in practice is always.
- **One object per node.** `Wrap` ties a node to its JavaScript object, made when a script first
  asks for the node. Listeners and everything else that belongs to scripts hang on the object, not on
  the node, so a page without scripts pays nothing.
- **A tree lives or dies as a whole**, because from any node a script can reach every other. Marking
  one object marks its tree, and with it the objects of all nodes in it. The document's tree is always
  alive; so are trees the parser or native code is working on (`pins`).
- After marking, trees nobody marked are freed: their text and attributes at once, and their numbers
  go on a free list. A cycle through both sides is no special case: nothing outside it marks it.
- Whoever keeps a number from one event to the next (focus, hover, a pressed link) keeps the node's
  generation with it, `Ref`, and finds out that the node has gone.
- Text and attributes that scripts write are allocated from the engine's heap, so that they count
  against the page's memory and bring the next collection nearer. What the parser wrote stays in the
  page's arena.
- **Styles, boxes and the display list point into the text of nodes.** The first change after a layout
  therefore throws all three away, before anything is freed. Whoever needs them asks for a layout.
  Any number of changes in one task lead to one layout, and reading a size (`offsetWidth`,
  `getBoundingClientRect`) forces one only if something has changed since the last.

Rule for native code: a node that is in no marked tree may go at any call that can allocate in the
engine. Hold its object, or pin it.

## The parser stops

The tree builder became a stream: `Stream.next` parses until a `</script>` or the end. It keeps its
state, so the page carries on where it was. Then:

1. An inline classic script waits for style sheets that were asked for before it, then runs, then
   its microtasks.
2. A classic script from a file waits for the file as well. The parser does not go on meanwhile.
3. `defer` and modules run in order after the last byte; `async` as soon as it is there.
4. `DOMContentLoaded`, then, when sheets, pictures and scripts are in, `load`.

What `document.write` writes goes in where the parser stands. After the parser has ended
`document.write` is refused with a message; it does not replace the page.

With scripts on, the parser treats `noscript` as text that is not shown, as the standard says.

## The loop

`Loop.run` does one task at a time: parser steps, answers from the network, timers, events. After
each callback come the microtasks: promise jobs and mutation observers. Callbacks of
`requestAnimationFrame` run before a frame is drawn, then resize and intersection observers.

The loop never sleeps and starts no thread. It returns when it has nothing to do now, with the time
of its next timer; the host waits. The window waits for real. A command skips the waiting: when
nothing is under way it moves the page's clock to the next timer, at most 5 s in all, so that a
picture does not take as long as an animation and comes out alike each time.

A script is not interrupted to draw. Whoever has a window must have the page elsewhere than on the
window's thread; the host's table below is made for that.

## The host

The script side knows its host through one table, `Host`: the time, random bytes, and `post`, which
takes a message of plain data (a request, a line for the console, a new address, a title). What comes
back comes as plain data too: `give` for an answer, `input` for a key or a click. No pointer to a
window, a file or a socket crosses, so the page can be in another process than its host.

## Where React, Svelte and their kind press hardest

- **Thousands of small changes in one task**: linked lists, a free list, and one layout at the end.
- **Properties on nodes** (`__reactFiber$…`): an object must be the same each time, and survive while
  its node can be reached and nothing in JavaScript names it.
- **One listener on the root for everything**, with capture, `composedPath` and events that do not
  bubble; React decides what to do by the event's type and `target`.
- **Controlled inputs**: React replaces the `value` property of an input by its own and goes by what
  the prototype's getter says. `value` therefore must be an accessor on `HTMLInputElement.prototype`,
  apart from the attribute.
- **`template` and `cloneNode`**: Svelte builds everything from clones, and reads `firstChild` and
  `nextSibling` through the prototype's getters.
- **Hydration**: comments, empty text nodes and white space must be exactly what the server sent.
- **`MessageChannel`** for React's scheduler, `queueMicrotask` for Svelte's; the order between them,
  timers and frames decides what is seen.
- **Modules**: Vite's bundles use `import()`, `import.meta.url`, `link rel=modulepreload` and wait
  for the `load` event of a style sheet they insert.

Bindings are written in Zig, not in JavaScript that is loaded into each page: a page can change
`Array.prototype`, and what it changes must not run inside the browser's own functions.
