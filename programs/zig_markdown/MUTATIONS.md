# zig_markdown mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [PATTERN]]` makes the changes of `tools/mutations.txt` to a
copy of the code, one at a time, and runs the tests on it. A change that does not compile
does not count.

Run on 25 December 2026 with the forge's Zig 0.17.0-p2, Debug, x86_64 Linux: **95 of 98 were
noticed.** The first run left 32 unnoticed; tests were added for them, and one check that
could never decide anything was removed. The last 4 were then run again by themselves.

What no test notices:

- `inlines:396`, a label with brackets in it. No definition can have such a label, so the answer
  is the same without this. It is there for speed: long nested brackets are not looked up again
  and again.
- `html:104`, the name of a filtered element at the very end. Raw HTML always ends with `>` or
  the end of a line, so this only keeps the index in bounds.
- `Sanitizer:172`, `<` in text. The text is cut at every `<` before it comes here. It stays as a
  second line.

"answers of cmark" are the recorded cases of `tests/cases.txt`. Line numbers are those of the run.

| Place | Mutation | Noticed by |
|---|---|---|
| `blocks:170` | `b.indent() > 3 or b.line[b.next] != '>'` => `b.line[b.next] != '>'` | answers of cmark |
| `blocks:185` | `b.top().bare and` => `false and` | answers of cmark; as specified, though not as cmark |
| `blocks:193` | `n >= f.len and scan` => `n >= 3 and scan` | answers of cmark |
| `blocks:202` | `if (b.indent() >= 4 or b.blank()) {` => `if (b.indent() >= 4) {` | answers of cmark |
| `blocks:208` | `.html => \|how\| if (how != .blank or !b.blank()) {` => `.html => \|how\| if (!b.blank()) {` | answers of cmark |
| `blocks:273` | `(c == '`' and std.mem.indexOfScalarPos(u8, text, n, '`') != null)` => `false` | answers of cmark |
| `blocks:275` | `.trim(u8, text[n..], " \t"))` => `.trim(u8, text[n..], ""))` | answers of cmark |
| `blocks:280` | `scan.htmlBlock(text, !paragraph)` => `scan.htmlBlock(text, true)` | answers of cmark |
| `blocks:376` | `(ordered and number != 1)` => `false` | answers of cmark |
| `blocks:382` | `space > 4` => `space > 5` | answers of cmark |
| `blocks:341` | `level > 6 or` => `level > 7 or` | answers of cmark |
| `blocks:368` | `and n < 9 and` => `and n < 12 and` | answers of cmark |
| `blocks:386` | `f.marker != marker) {` => `false) {` | answers of cmark |
| `blocks:416` | `c.text[c.at - 1] != '\\'` => `true` | answers of cmark |
| `blocks:448` | `columns == 0 or n != columns` => `columns == 0 or n < columns` | answers of cmark |
| `blocks:483` | `if (b.spare_cells == 0) break;` => `if (b.spare_cells == 0) b.spare_cells = 1;` | output is bounded where a short document could ask for much |
| `blocks:503` | `b.number - 1 > parent.last_line` => `b.number - 1 >= parent.last_line` | answers of cmark; raw elements end with the Markdown around them; terminal |
| `blocks:553` | `if (b.loosened != none) b.doc.at(b.loosened).flags.loose = false;` => `{}` | answers of cmark |
| `blocks:632` | `if (d.c == 0 or !d.valid) {` => `if (!d.valid) {` | what is not text is replaced |
| `blocks:632` | `d.c == 0 or !d.valid` => `d.c == 0` | what is not text is replaced |
| `blocks:90` | `source[at] == '\n') at += 1;` => `source[at] == '\n') at += 0;` |  |
| `blocks:586` | `parent.first != paragraph` => `paragraph == none` | answers of cmark |
| `blocks:607` | `' ', 4 - b.column % 4)` => `' ', 4)` | answers of cmark |
| `inlines:356` | `if (!active) return false;` => `if (!active and p.pos > p.s.len) return false;` | answers of cmark; as specified, though not as cmark |
| `inlines:369` | `if (!b.image) p.inactive = p.brackets.items.len;` => `{}` | answers of cmark; as specified, though not as cmark |
| `inlines:396` | `if (b.nested) return null;` => `{}` | **nothing** |
| `inlines:361` | `try p.emphasis(b.delimiters);` => `{}` | the tests do not end |
| `inlines:331` | `(c != '_' or !right or mark_before)` => `true` | answers of cmark |
| `inlines:332` | `(c != '_' or !left or mark_after)` => `true` | answers of cmark |
| `inlines:414` | `(o.len + c.len) % 3 != 0 or c.len % 3 == 0` => `true` | answers of cmark |
| `inlines:413` | `return o.len == c.len;` => `return true;` | as specified, though not as cmark |
| `inlines:322` | `if (c == '~' and end - at > 2) return true;` => `{}` | answers of cmark |
| `inlines:446` | `o.left >= 2 and c.left >= 2` => `false` | answers of cmark; terminal |
| `inlines:408` | `* 6 + @as(usize, @intFromBool(d.can_open)) * 3 + d.len % 3` => `* 6` | answers of cmark |
| `inlines:218` | `std.mem.trim(u8, s[start..end], " ").len > 0` => `true` | answers of cmark |
| `inlines:268` | `i - start > 63` => `i - start > 64` | answers of cmark |
| `inlines:255` | `i - from < 2) return null;` => `i - from < 1) return null;` | answers of cmark |
| `inlines:241` | `.only_references, s[at + 1 .. end]` => `.with_escapes, s[at + 1 .. end]` | answers of cmark |
| `inlines:512` | `m.text.start != n.text.start + n.text.len` => `false` | answers of cmark; a terminal gets no control characters and no misleading order; words only |
| `inlines:522` | `if (span.start & Document.decoded_bit != 0) return node;` => `{}` | memory may run out at any time |
| `autolink:50` | `if (u >= parts) return null;` => `if (u >= parts and at > s.len) return null;` | answers of cmark |
| `autolink:68` | `if (close <= open) break;` => `{}` | answers of cmark |
| `autolink:100` | `std.ascii.isAlphabetic(s[start - 1])) continue;` => `false) continue;` | answers of cmark |
| `autolink:123` | `if (dots == 0 or` => `if (` | answers of cmark |
| `autolink:124` | `if (end < s.len and s[end] == '@') return null;` => `{}` | answers of cmark |
| `scan:27` | `i - from <= 1000` => `i - from <= 1001` | limits of the specification |
| `scan:65` | `if (open > parens_max) return null;` => `{}` | limits of the specification |
| `scan:29` | `if (blank) null else` => `` | answers of cmark |
| `scan:102` | `if (to.after == at) return null;` => `{}` | answers of cmark |
| `scan:104` | `if (gap > to.after) if` => `if (gap >= to.after) if` | answers of cmark |
| `scan:109` | `if (end < s.len and s[end] != '\n') return null;` => `{}` | answers of cmark |
| `scan:142` | `if (i == v) return null;` => `{}` | answers of cmark |
| `References:98` | `if (size > r.budget) return null;` => `{}` | output is bounded where a short document could ask for much |
| `References:99` | `r.budget -= size;` => `{}` | output is bounded where a short document could ask for much |
| `References:85` | `or label.len > 999` => `` | limits of the specification |
| `References:96` | `if (!std.mem.eql(u8, r.labelOf(d), r.scratch.items)) return null;` => `{}` | answers of cmark |
| `root:39` | `if (source.len > @min(options.max_len, Options.longest)) return` => `if (source.len > Options.longest) return` | output is bounded where a short document could ask for much |
| `url:18` | `0...' ', 0x7f => continue,` => `0x7f => continue,` | schemes |
| `url:23` | `std.ascii.toLower(c)` => `c` | schemes |
| `url:19` | `'/', '?', '#', '\\' => return true,` => `'/', '?', '\\' => return true,` | sanitized HTML |
| `url:33` | `(rest[t.len] == ';' or rest[t.len] == ',')` => `true` | schemes |
| `url:40` | `isAlphanumeric(c) or` => `isAlphanumeric(c) or c == '"' or` | links are safe unless asked otherwise |
| `html:86` | `or prefix.len > 0 or url.isSafe(to, kind)` => `or kind == .link or kind == .image` | links are safe unless asked otherwise |
| `html:120` | `'>' => "&gt;",` => `'>' => ">",` | answers of cmark; as specified, though not as cmark; raw HTML; sanitized HTML |
| `html:121` | `'"' => "&quot;",` => `'"' => "\"",` | answers of cmark; links are safe unless asked otherwise; raw HTML; sanitized HTML |
| `html:104` | `if (s.len == name.len) return true;` => `{}` | **nothing** |
| `html:158` | `if (e.enter) r.sanitizer.enter() else try r.sanitizer.leave();` => `if (e.enter) r.sanitizer.enter();` | raw HTML; sanitized HTML; raw elements end with the Markdown around them |
| `Sanitizer:215` | `if (z.open.items[i].scope != z.scope) return end;` => `{}` | raw elements end with the Markdown around them |
| `Sanitizer:211` | `isDropped(name)) endOf(s, end, name) else end;` => `false) end else end;` | sanitized HTML |
| `Sanitizer:287` | `!allows(e, which) or` => `!allows(e, which) and from > s.len or` | sanitized HTML |
| `Sanitizer:287` | `or seen & bit != 0` => `` | sanitized HTML |
| `Sanitizer:301` | `if (!ok) continue;` => `if (!ok and from > s.len) continue;` | sanitized HTML |
| `Sanitizer:298` | `z.any_scheme or url.isSafe(v, .link)` => `true` | sanitized HTML |
| `Sanitizer:299` | `z.any_scheme or url.isSafe(v, .image)` => `true` | sanitized HTML |
| `Sanitizer:306` | `else => try html.escape(z.w, v),` => `else => try z.w.writeAll(v),` | sanitized HTML |
| `Sanitizer:304` | `.href, .src => try html.writeAddress(z.w, v),` => `.href, .src => try z.w.writeAll(v),` | sanitized HTML |
| `Sanitizer:208` | `if (name_end - start > buffer.len) return end;` => `{}` | sanitized HTML |
| `Sanitizer:283` | `if (a.name.len > buffer.len) continue;` => `{}` | sanitized HTML |
| `Sanitizer:313` | `s.len > 4)` => `s.len > 5)` | sanitized HTML |
| `Sanitizer:172` | `'<' => "&lt;",` => `'<' => "<",` | **nothing** |
| `Sanitizer:199` | `if (std.mem.indexOfPos(u8, s, at + 2, end)) \|i\| i + end.len else s.len` => `(std.mem.indexOfPos(u8, s, at + 2, end) orelse at) + end.len` | sanitized HTML |
| `Sanitizer:78` | `return e == .br or e == .hr or e == .img or e == .wbr;` => `return e == .br or e == .hr or e == .img;` | sanitized HTML |
| `terminal:244` | `0...8, 0xb...0x1f, 0x7f...0x9f => try f.char(0xfffd),` => `0...8, 0xb...0x1f => try f.char(0xfffd),` | a terminal gets no control characters and no misleading order |
| `terminal:245` | `0x202a...0x202e, 0x2066...0x2069 => try f.number(d.c),` => `` | a terminal gets no control characters and no misleading order |
| `terminal:246` | `if (!chars.isHidden(d.c)) try f.char(d.c)` => `try f.char(d.c)` | a terminal gets no control characters and no misleading order |
| `terminal:460` | `0...8, 0xa...0x1f, 0x7f...0x9f => {` => `0...8, 0xa...0x1a, 0x7f...0x9f => {` | a terminal gets no control characters and no misleading order |
| `terminal:464` | `if (chars.isHidden(d.c)) {` => `if (false) {` | a terminal gets no control characters and no misleading order |
| `terminal:579` | `if (c.right_to_left) try p.w.writeAll(left_to_right_mark);` => `{}` | a terminal gets no control characters and no misleading order |
| `terminal:408` | `if (!isAddress(doc, e.node)) try` => `if (false) try` | a terminal shows where links go; a terminal gets no control characters and no misleading order |
| `terminal:421` | `return std.mem.eql(u8, s, doc.slice(n.text));` => `return true;` | a terminal shows where links go; a terminal gets no control characters and no misleading order |
| `terminal:162` | `f.change(.{});` => `f.change(f.written);` | terminal |
| `terminal:83` | `p.margins_width + m.width > p.o.width / 2` => `false` | long and deep documents |
| `terminal:214` | `or f.word_width + width > f.width` => `` | terminal |
| `text:56` | `0...8, 0xb...0x1f, 0x7f...0x9f => false,` => `` | words only |
| `text:57` | `else => !chars.isHidden(d.c),` => `else => true,` | words only |
| `chars:122` | `value != 0 and value <= 0x10ffff` => `value <= 0x10ffff` | answers of cmark |
| `chars:113` | `const most: usize = if (hex) 6 else 7;` => `const most: usize = 7;` | answers of cmark |
| `chars:122` | `!(value >= 0xd800 and value < 0xe000)` => `true` | answers of cmark |
