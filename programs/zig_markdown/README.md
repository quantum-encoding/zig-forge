# zig_markdown

Parses Markdown (CommonMark 0.31.2 and GitHub's tables, strikethrough, links without marks,
task lists and footnotes) to a tree, and writes it as HTML, as plain text and for a terminal, in Zig
without C or other packages: a library, and the command line tool `zmarkdown`.

It does not write Markdown.

The core has no input or output of its own. It takes the caller's allocator and writer, and
compiles for freestanding targets.

## Library

```zig
const md = @import("zig_markdown");

const page = try md.toHtml(gpa, source, .github, .{});

var doc = try md.parse(gpa, source, .github);
defer doc.deinit();
try md.html.render(&doc, writer, .{ .raw_html = .sanitize });
try md.text.render(&doc, writer);
try md.terminal.render(&doc, gpa, writer, .{ .width = 80, .styles = true });

var walk = doc.walk(0); // the tree: each node on the way in and on the way out
while (walk.next()) |e| if (e.enter) use(doc.at(e.node).tag, doc.at(e.node).line);
```

The sets of options are `.commonmark`, `.gfm` (GitHub's specification) and `.github` (the same with
footnotes, which are not in that specification). Each part can be switched by itself:
`.{ .tables = true, .autolinks = false }`. Blocks know their
first and last line.

## Text of strangers

**HTML.** Without options, raw HTML is left out, and a link or image whose address has a scheme
that is not on a list (`src/url.zig`) gets an empty address, so `javascript:` does nothing.
`raw_html` can also be

- `.escape`: shown as text;
- `.sanitize`: only elements and attributes from the lists in `src/Sanitizer.zig`, written anew,
  and always closed inside the Markdown element that they are in. No `id`, `class`, `style`,
  forms, frames, SVG or MathML; what is in a `<script>` and the like goes with it;
- `.filter` (GitHub's tag filter) and `.keep`: **not safe**, and `any_scheme` is not either.

Footnotes get an `id` that starts with `fn-` or `fnref-` and goes on with the label. Two documents
on one page can have the same ones.

Images are loaded from where the document says, which tells that server who reads it. A page
that does not want this needs a Content-Security-Policy, or must not write images.

**Terminal.** The output has no control characters but line feeds and, with `styles`, its own
color sequences. Characters that reorder text are shown as `<U+202E>`, other invisible ones are
left out, or shown in code. ZWJ, ZWNJ, the soft hyphen, and the variation selectors 1 to 16 and of
Mongolian stay, for the scripts and emoji that need them. A Markdown link always shows where it
goes, unless its text is its address: an address over 500 bytes is cut, but not in its host. Of a
link in raw HTML only the text is shown.

**Size.** Time and memory are in proportion to the length, whatever is in the document.
`tools/scaling.zig` measures this. No function calls itself, so depth takes no stack.
Documents over `max_len` (64 MiB unless told otherwise, at most 256 MiB) are refused. Two limits
keep the output of a short document short: the definitions of links that are used again and
again (100,000 bytes, or the document's length), and the cells that rows are short of (10,000
more than the document's length). What is over them stays text, or is left out. On a terminal a
thematic break or a row of a table takes a line of the terminal's width, however short it is in
the document.

## Not supported

- alerts (`> [!NOTE]`), emoji names, mentions, mathematics, front matter, heading ids;
- syntax highlighting; the language is in `class="language-..."`;
- writing or changing Markdown;
- in a terminal: links that can be clicked (OSC 8), images, and right-to-left layout.

## Tool

    zmarkdown README.md
    zmarkdown --html --raw-html=sanitize < page.md

`zmarkdown --help` lists the options.

## Tests

`zig build test` runs the answers of cmark 0.31.2 and cmark-gfm 0.29.0.gfm.13 to
`tests/cases.txt` (recorded by `tools/record.py`), the patterns of cmark's
`pathological_tests.py`, attacks on the sanitizer and the terminal, a failure of each
allocation, and inputs that lie directly beside pages that fault when touched.

These need more:

- `tools/spec.sh DIR` fetches the specifications and the regression tests of cmark and
  cmark-gfm, and checks their sha256. Passed: 652 of 652 of CommonMark 0.31.2, 672 of 672 of
  GitHub's, 23 of 23 of cmark's regression tests, 30 of 30 and 26 of 26 of cmark-gfm's own.
- `tools/compare.py` compares with libcmark or libcmark-gfm on random documents. It has a list
  of known differences, where this follows the specification: the test "as specified, though
  not as cmark" quotes it.
- `tools/fuzz.zig` checks everything in `tools/check.zig` on made-up and damaged documents.
- `tools/scaling.zig` measures 65 patterns, and random repeated ones, at four sizes.
- `tools/page.mjs` (Node, jsdom, DOMPurify) looks at what a browser makes of the pages of hostile
  documents.
- `tools/points.py` puts every character there is into the terminal and text output.
- `tools/mutate.py` breaks the code on purpose: see MUTATIONS.md.

`AUDIT.md` says what an attack on it found.

What other Markdown code in the forge should move here, and how, is in MIGRATION.md.

`src/tables.zig` is generated by `tools/gen_tables.py` from the Unicode 18.0.0 data files and
the WHATWG's list of entities. The specifications are under CC BY-SA 4.0, so they are fetched
and not kept here.
