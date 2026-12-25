# zig_svg

Reads static SVG from untrusted bytes and draws it on a zraster surface. Pure Zig, no libc; the core compiles for freestanding targets.

```zig
const svg = @import("zig_svg");

var picture: svg.Svg = try .parse(gpa, bytes, .{}); // borrows `bytes`
defer picture.deinit(gpa);
const size = picture.pixelSize(512, null); // 512 wide, the height follows
var surface: svg.Surface = try .init(gpa, size[0], size[1]);
defer surface.deinit(gpa);
try picture.draw(gpa, surface, .{});
```

`zsvg info|png|time FILE` is the same on the command line: `zsvg png in.svg out.png --width=512`.

`zig_xml_reader` (`src/xml.zig`) is a module of its own that needs only std: a strict reader of XML 1.0 with namespaces into a tree.

## What is drawn

Paths and basic shapes, strokes with dashes, joins and caps, markers, linear and radial gradients, patterns, clips, masks, opacity, blend modes, `use`, `symbol`, nested `svg`, `switch`, `context-fill`, `paint-order`, `image`, and style sheets: selectors by type, class, id, attribute and `:first-child`, combined by descendant, child and sibling (at most 64 parts), and `!important`.

## What is not

- **Text and filters.** Elements with a filter are drawn without it; `text` is left out.
- **Scripts, animation, `foreignObject`, links, `:hover`, media queries, `@import`, CSS variables and `calc()`.**
- **Files and network.** `image` shows `data:` URLs only (PNG, JPEG, GIF, WebP, AVIF by zig_image; SVG, also gzipped, four levels deep). A reference to another document shows nothing.
- **A DTD.** A `DOCTYPE` that names one is accepted and the DTD is not read; one with an internal subset is `error.InternalSubset`, so there are no entities beside the five of XML.
- **Encodings** other than UTF-8, UTF-16, US-ASCII and ISO-8859-1.
- **Geometry in CSS.** `width`, `x`, `d` and the like count as attributes only.

## Limits

| | Default | Past it |
|---|---|---|
| `ParseOptions.limits` | 64 MiB, 2 million nodes, 4 million attributes, 512 levels | `error.TooLarge` |
| `ParseOptions.max_work` | 5 × 10⁸ units for style sheets | `error.TooComplex` |
| `DrawOptions.max_work` | 4 × 10⁹ units, each about a nanosecond in ReleaseFast and up to seven in ReleaseSafe | `error.TooComplex` |
| `DrawOptions.max_memory` | 512 MiB of layers and pictures at a time | `error.TooComplex` |
| `DrawOptions.max_depth`, `ParseOptions.max_depth` | 192 levels: elements inside elements, with references and pictures followed | `error.TooComplex` |
| One outline | 4 million points once curves are cut into lines | `error.TooComplex` |

Circular references are cut where they close. Ones that multiply (`use` of `use`, ten each time) use up the work. After an error the surface holds part of the picture. A picture inside the document is read and drawn at the expense of the same limits.

**Stack.** Nothing but `max_depth` decides how deep the calls go. The most that `zig build stack` measured on x86_64 Linux, over 14 ways to nest elements, references and pictures:

| `max_depth` | ReleaseSafe | ReleaseFast | ReleaseSmall | Debug |
|---|---|---|---|---|
| 192 | 722 KB | 752 KB | 812 KB | 2112 KB |
| 96 | 362 KB | 377 KB | 407 KB | 1073 KB |

Give the thread 1 MB, or set `max_depth` to 96 in both options for one of 512 KB. Parsing calls itself only to measure a document without a size.

## Tests

`zig build test` compares 246 files of resvg 0.51.0 with its pictures (`testdata/resvg`, MIT), and checks the rules of XML, limits, circular, multiplying and endless references, text that is read again and again, the stack, huge numbers, failed allocations, and drawing up to a page that cannot be read.

A picture is the same when at most 90 of its 300 × 300 pixels (0.1 %) have a premultiplied channel more than 40 of 255 away from resvg's. Edges are estimated differently by every renderer; the tolerance is for them.

The whole suites are fetched, not kept:

| Suite | Result on 25 Dec 2026 |
|---|---|
| [resvg v0.51.0](https://github.com/linebender/resvg/archive/refs/tags/v0.51.0.tar.gz), sha256 `ea1217ac…b076ba`; the 1004 files outside its `text` and `filters` folders | 922 the same, 38 without text or filters, 44 different for the reasons in `testdata/differences.txt` |
| [W3C XML test suite 20130923](https://www.w3.org/XML/Test/xmlts20130923.tar.gz), sha256 `9b61db9f…c6fc1f` | 1013 faulty documents refused; 30 more have the fault in a file that is not read. Of the others 150 read, 802 refused for an internal DTD, 5 for an entity from an unread DTD, 2 for a colon that namespaces forbid. 310 for XML 1.1 or older editions not run |

```sh
zig build resvg-suite xml-suite fuzz
zig-out/bin/resvg-suite resvg-0.51.0/crates/resvg/tests/tests    # exit 1 on anything unexpected
zig-out/bin/xml-suite xmlconf
zig-out/bin/fuzz SECONDS SEED DIRECTORY...
```

Fuzzing on 25 Dec 2026, in ReleaseSafe with a limit of 1.5 × 10⁸ units: 217 000 inputs, one in eight made of long chains, selectors and attributes and the others damaged copies of resvg's files; 63 000 drawn, no failure, the slowest took 0.98 s. [MUTATIONS.md](MUTATIONS.md) lists what was broken on purpose and noticed.
