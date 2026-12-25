# zig_svg

Reads static SVG from untrusted bytes and draws it on a zraster surface. Pure Zig, no libc; the core compiles for freestanding targets.

```zig
const svg = @import("zig_svg");

var fonts: svg.Fonts = .{ .serif = "Noto Serif", .@"sans-serif" = "Noto Sans" };
defer fonts.deinit(gpa);
try fonts.add(gpa, font_file); // borrowed; as many as there are

var picture: svg.Svg = try .parse(gpa, bytes, .{ .fonts = &fonts }); // borrows `bytes`
defer picture.deinit(gpa);
const size = picture.pixelSize(512, null); // 512 wide, the height follows
var surface: svg.Surface = try .init(gpa, size[0], size[1]);
defer surface.deinit(gpa);
try picture.draw(gpa, surface, .{});
```

`zsvg info|png|time FILE` is the same on the command line: `zsvg png in.svg out.png --width=512 --fonts=FOLDER --serif='Noto Serif'`.

`zig_xml_reader` (`src/xml.zig`) is a module of its own that needs only std: a strict reader of XML 1.0 with namespaces into a tree.

## What is drawn

Paths and basic shapes, strokes with dashes, joins and caps, markers, linear and radial gradients, patterns, clips, masks, opacity, blend modes, `use`, `symbol`, nested `svg`, `switch`, `context-fill`, `paint-order`, `image`, and style sheets: selectors by type, class, id, attribute and `:first-child`, combined by descendant, child and sibling (at most 64 parts), and `!important`.

**Text** in the fonts that the caller adds, chosen as CSS Fonts 4 chooses, with other fonts for letters that the first does not have: `tspan`, `tref`, `textPath`, lists of `x`, `y`, `dx`, `dy` and `rotate`, `text-anchor`, `textLength`, letter and word spacing, `baseline-shift` and the baselines, decorations, small capitals, kerning, vertical writing, `xml:space`. Shaping (ligatures, Arabic, Indic scripts, both directions in one line) is zig_shape's, outlines are zfont's.

**Filters** of Filter Effects 1: every primitive (`feBlend`, `feColorMatrix`, `feComponentTransfer`, `feComposite`, `feConvolveMatrix`, `feDiffuseLighting`, `feSpecularLighting`, `feDisplacementMap`, `feDropShadow`, `feFlood`, `feGaussianBlur`, `feImage`, `feMerge`, `feMorphology`, `feOffset`, `feTile`, `feTurbulence`) with its subregion, units and `color-interpolation-filters`; the functions `blur()`, `brightness()`, `contrast()`, `drop-shadow()`, `grayscale()`, `hue-rotate()`, `invert()`, `opacity()`, `saturate()` and `sepia()`; and lists of both.

## What is not

- **In filters:** `kernelUnitLength`, `filterRes`, `edgeMode` of `feGaussianBlur`, `enable-background`. `BackgroundImage`, `BackgroundAlpha`, `FillPaint` and `StrokePaint` stand for `SourceGraphic`, as in resvg. `feImage` puts an element at the corner of the subregion, as resvg does. The place of a light is in user space whatever `primitiveUnits` says. A blur of 2 pixels or more is three boxes, within 3 % of the bell curve.
- **In text:** fonts with CFF outlines, collections and web fonts; coloured glyphs; variable fonts other than in their default form; `direction` (a line always runs from left to right, with right-to-left words in it), `unicode-bidi`, `xml:lang`, `white-space`, line breaks, `textPath`'s `side` and `method`. Without fonts `text` is left out.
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
| `DrawOptions.max_depth`, `ParseOptions.max_depth` | 128 levels: elements inside elements, with references and pictures followed | `error.TooComplex` |
| One `text` | 262 144 characters | `error.TooComplex` |
| One filter | Looks no further than twice the longer side of the surface past its edges, whatever its region, radius and offset; at most 24 octaves, blurs of 2¹⁷ pixels and kernels 65 535 wide | The rest counts as transparent |
| One outline | 4 million points once curves are cut into lines | `error.TooComplex` |

Circular references are cut where they close. Ones that multiply (`use` of `use`, ten each time) use up the work. After an error the surface holds part of the picture. A picture inside the document is read and drawn at the expense of the same limits.

**Stack.** Nothing but `max_depth` decides how deep the calls go. The most that `zig build stack` measured on x86_64 Linux, over 19 ways to nest elements, references, filters, text and pictures:

| `max_depth` | ReleaseSafe | ReleaseFast | ReleaseSmall | Debug |
|---|---|---|---|---|
| 128 | 669 KB | 646 KB | 741 KB | 1799 KB |
| 64 | 376 KB | 366 KB | 415 KB | 947 KB |

Give the thread 1 MB, or set `max_depth` to 64 in both options for one of 512 KB. Parsing calls itself only to measure a document without a size.

## Tests

`zig build test` compares 506 files of resvg 0.51.0 with its pictures (`testdata/resvg`, MIT) and 14 more with text on a path (`testdata/paths`), and checks text against the same text written another way, and the rules of XML, limits, circular, multiplying and endless references, text that is read again and again, filters by values worked out from their definitions and by a part against the whole, the stack, huge numbers, failed allocations, and drawing up to a page that cannot be read.

A picture is the same when at most 90 of its 300 × 300 pixels (0.1 %) have a premultiplied channel more than 40 of 255 away from resvg's. Edges are estimated differently by every renderer; the tolerance is for them.

resvg measures paths to within half a unit, and its letters on a path are off by about as much. Of 54 such files 45 look different here for that reason; none does when resvg is built with `base_arclen_accuracy` at 0.0005 (`crates/usvg/src/text/layout.rs`), which is how the pictures in `testdata/paths` were made.

The whole suites are fetched, not kept:

| Suite | Result on 26 Dec 2026 |
|---|---|
| [resvg v0.51.0](https://github.com/linebender/resvg/archive/refs/tags/v0.51.0.tar.gz), sha256 `ea1217ac…b076ba`, all 1820 files | 1691 the same, 129 different for the reasons in `testdata/differences.txt`, 45 of them text on a path |
| [W3C XML test suite 20130923](https://www.w3.org/XML/Test/xmlts20130923.tar.gz), sha256 `9b61db9f…c6fc1f` | 1013 faulty documents refused; 30 more have the fault in a file that is not read. Of the others 150 read, 802 refused for an internal DTD, 5 for an entity from an unread DTD, 2 for a colon that namespaces forbid. 310 for XML 1.1 or older editions not run |

```sh
zig build resvg-suite xml-suite fuzz
zig-out/bin/resvg-suite resvg-0.51.0/crates/resvg/tests/tests    # exit 1 on anything unexpected
zig-out/bin/xml-suite xmlconf
zig-out/bin/fuzz SECONDS SEED DIRECTORY...    # .svg and .ttf files
zig build stack && zig-out/bin/stack FONT.ttf [MAX_DEPTH]
```

Fuzzing on 26 Dec 2026, in ReleaseSafe with a limit of 1.5 × 10⁸ units: 535 000 inputs, one in sixteen made of long chains, selectors, attributes and texts, one in sixteen a filter of any steps with any numbers, and the others damaged copies of resvg's files, one in sixteen with a damaged font; 150 000 drawn, no failure, the slowest took 1.08 s with three running side by side. [MUTATIONS.md](MUTATIONS.md) lists what was broken on purpose and noticed.
