# zbrowse

`zbrowse` is a small web browser in pure Zig: it fetches http and https pages, parses their HTML
and CSS, lays them out and draws them, with an address bar, history, find, selection, zoom and
dark mode. It runs in a window on macOS and headless into a PNG. It does not run JavaScript.

```sh
zig build -Doptimize=ReleaseSafe
./zig-out/bin/zbrowse ziglang.org
./zig-out/bin/zbrowse --shot page.png --dark https://en.wikipedia.org/wiki/Lighthouse
zig build test                                  # everything below
zig build test -Drounds=6000 -Dseed=9 -Dfilter="damaged pages"
zig build test -Dupdate-goldens=true && python3 -I tools/shrink_pngs.py goldens   # look at the PNGs
```

Keep it on ReleaseSafe: bounds and overflow checks stay on for bytes from strangers.

## Parts

| path | what |
|---|---|
| `src/html` | WHATWG tokenizer and tree builder, document tree |
| `src/css` | tokenizer, values, properties, selectors, media queries, layers, nesting, custom properties, cascade |
| `src/layout` | blocks, floats, positioning, lines, tables, flex, grid |
| `src/paint` | display list in CSS painting order; drawing through zraster and zfont |
| `src/image` | PNG, JPEG (baseline, progressive), GIF (first frame) |
| `src/page.zig` | bytes in, display list out; says which sheets and pictures it wants |
| `src/net` | fetching rules, in-memory cache, background threads |
| `src/ui`, `src/main.zig` | the browser, its bar, the command line |

`src/core.zig` is the page engine: no network, files, threads or libc. `zig build freestanding`
compiles it for x86_64 and aarch64 without an operating system. It and `src/net` exchange only
bytes, so they can become separate processes. A Zigix port needs a zwin backend and an `std.Io`.

## Security

- Only http and https are opened. `file:`, `javascript:`, `data:` and the rest are refused in
  links, redirects, sheets and pictures.
- Certificates and host names are always checked, with no way past a failure.
- A public page, or a redirect from one, cannot reach this machine or its local network; the
  address checked is the address connected to. Addresses the user types may be local.
- On an https page everything embedded must be https. Plain http is marked "Not secure".
- International host names are shown in `xn--` form and marked; user names in addresses are
  dropped before a request.
- Nothing is stored: no cookies, passwords, history or cache on disk. No referrer is sent. No
  downloads and no other programs started.
- Limits: 24 MiB a page after decompression, 30 s, 10 redirects, 64 KiB of headers, 400 000
  nodes, 512 levels, 40 megapixels a picture, and work budgets for selectors and layout.

Not done: the parsers run in the same process as everything else, without a sandbox.

## Tests

Public data (`testdata/README.md`): html5lib tokenizer tests, web-platform-tests tree
construction and URLs, css-parsing-tests, PngSuite, Pillow's decoding. Layout positions worked out
by hand. A hostile loopback server: silence, a drip, endless bodies and headers, redirect loops and
redirects to `file:`, truncation, a gzip bomb, local addresses in disguise. Damaged pages through
every stage. `goldens/` locks drift only; it does not say the picture is right.

## What it does not do

JavaScript, forms, cookies, downloads, SVG and WebP pictures, web fonts, CSS transforms, animations,
shadows, masks, columns, `:has()`, sticky positioning, right-to-left and shaped scripts (Arabic,
Hindi), colour emoji, and the multi-byte Asian encodings other than Unicode.
