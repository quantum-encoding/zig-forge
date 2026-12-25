# Other Markdown code in the forge

As read on 25 December 2026. Nothing here is done yet.

| Where | What it does | Plan |
|---|---|---|
| `zig_docx/src/md_parser.zig` | Markdown to the DOCX model | move, steps 1 to 3 |
| `zig_pdf_generator/src/markdown.zig` | Markdown to pages | move, steps 1, 2 and 4 |
| `zig_lens/src/output/markdown.zig` | **writes** a report as Markdown | nothing to move: this library only reads |

The first two are two copies of nearly the same inline parser (`parseColor`, `parseSpanAttrs`,
`findBracketClose`, `findCloser` and the nesting limit of 8 are in both). They know a part of
Markdown, and marks of their own that CommonMark and GitHub do not have:

- `==highlighted==`, `[text]{color=red bg=#fee2e2 strike underline}`;
- CriticMarkup: `{--deleted--}`, `{++inserted++}`, `{~~old~>new~~}`, `{==highlighted==}`;
- front matter; and in `zig_docx` `:::card`, `<!-- pagebreak -->`, `<!-- letterhead: ... -->`,
  `{widths=30,70 borders=none}` after a table and `{align=center}` after a paragraph.

People have documents that use these, so they must stay as they are.

1. **Marks in this library**, as an option that is off in `.commonmark`, `.gfm` and `.github`:
   nodes for highlighted, inserted, deleted and styled text, the last with its attributes as
   text. `==` is one more kind of delimiter. The answers to test against are the inline tests
   of both programs.
2. **Front matter** stays with the programs. They take it off before they call `parse`.
3. **zig_docx**: from the tree to `docx.Element`. The comments are `html_block` nodes, the
   attributes after tables and paragraphs are the text of the last node, and `:::card` splits
   the document before parsing. `isSafeLinkUrl` stays until its list and `url.zig` are compared.
4. **zig_pdf_generator**: from the tree to `Block` and `Span`. The layout does not change.
5. Then the old parsers go.

Before 3 and 4 are switched on, both parsers run on every document that the programs have in
their tests, and each difference is either wanted or a fault. These are to be expected:

- a line that is indented by four columns becomes code, unless it goes on with a paragraph;
- a list numbers its items from its first number; `zig_pdf_generator` prints the numbers that
  were typed, except repeated ones;
- a list item needs its text's column to go on, where the programs take any two spaces;
- `*` and `_` follow the rules for the sides of words, so `a * b * c` is no emphasis;
- setext headings, reference links, entities, HTML and nested quotes, which the programs
  print as they were typed, get their meaning. HTML has to stay visible in a letter:
  `.html` nodes are shown as text.
