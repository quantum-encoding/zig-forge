# Test data

| folder | what | source | licence |
|---|---|---|---|
| `html5lib/tokenizer` | HTML tokenizer tests | https://github.com/html5lib/html5lib-tests, commit `c5495c539ca8a79c3c5107f5f14010bcff9a35d5` | MIT, `html5lib/LICENSE` |
| `wpt-html` | HTML tree construction tests (html5lib-tests moved them here) | https://github.com/web-platform-tests/wpt, `html/syntax/parsing/resources`, commit `c829875e8ef57f93ff946726a51b410bc942be0d` | BSD 3-Clause, `wpt-html/LICENSE.md` |
| `urltestdata.json` | URL parsing tests | the same commit, `url/resources` | BSD 3-Clause, `wpt-html/LICENSE.md` |
| `wpt` | Tests of scripts: DOM, events, timers, modules, forms, `fetch` and more | https://github.com/web-platform-tests/wpt, commit `268d47fe0e5c674060fc32e088cf956d754715b0`; `tools/wpt.py` | BSD 3-Clause, `wpt/LICENSE.md` |
| `css-parsing-tests` | CSS tokenizer, colour and An+B tests | https://github.com/SimonSapin/css-parsing-tests, commit `203ce36bffd617db7f118c551e32794561fb273d` | CC0, `css-parsing-tests/LICENSE` |
| `images/pngsuite` | PNG files, valid and damaged | http://www.schaik.com/pngsuite/ (2017jul19) | free use, `images/pngsuite/LICENSE` |
| `images` | JPEG, GIF and WebP files, and what Pillow decodes from all of them | `tools/gen_image_anchors.py` | ours |
| `resvg` | SVG files and what they should look like; `known.txt` lists those we draw differently and why | https://github.com/linebender/resvg, tag `v0.45.1`, `crates/resvg/tests/tests` | MIT, `resvg/LICENSE-MIT` |
| `brotli` | Brotli streams and the checksums of what they hold | https://github.com/google/brotli, tag `v1.1.0`, `tests/testdata` | MIT, `brotli/LICENSE` |
| `webfonts` | Lora 400 and Inter variable, Latin, and what fontTools reads from them (`tools/gen_webfont_anchors.py`) | npm `@fontsource/lora`, `@fontsource-variable/inter` | OFL 1.1, `webfonts/LICENSE-*` |
| `agent` | small made-up sites for the headless commands: planted faults, their repaired twin, a script-built page, hostile text | written for these tests | ours |
| `pages` | made-up pages for the golden pictures | written for these tests | ours |
| `pages/tailwind.html` | a made-up page with the style sheet Tailwind CSS 4.3.5 and its typography plugin generate for it | `npx @tailwindcss/cli` | page ours; sheet MIT, https://tailwindcss.com |

Not run: tokenizer cases with lone surrogates (UTF-8 cannot carry them), tree cases with
scripting on, and four that mirror the chosen `option` into `selectedcontent`.
