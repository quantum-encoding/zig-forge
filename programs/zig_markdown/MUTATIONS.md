# zig_markdown mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [PATTERN]]` makes the changes of `tools/mutations.txt` to a
copy of the code, one at a time, and runs the tests on it. A change that does not compile
does not count.

Run on 26 December 2026 with the forge's Zig 0.17.0-p2, Debug, x86_64 Linux: **117 of 120 were
noticed.** The first runs left 36 unnoticed; tests were added for them, and two checks that
could never decide anything were removed.

What no test notices:

- `inlines:419`, a label with brackets in it. No definition can have such a label, so the answer
  is the same without this. It is there for speed: long nested brackets are not looked up again
  and again.
- `html:123`, the name of a filtered element at the very end. Raw HTML always ends with `>` or
  the end of a line, so this only keeps the index in bounds.
- `Sanitizer:172`, `<` in text. The text is cut at every `<` before it comes here. It stays as a
  second line.

"answers of cmark" are the recorded cases of `tests/cases.txt`. Line numbers are those of the run.

| Place | Mutation | Noticed by |
|---|---|---|
| `blocks:170` | `b.indent() > 3 or b.line[b.next] != '>'` => `b.line[b.next] != '>'` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:185` | `b.top().bare and` => `false and` | the same as cmark and cmark-gfm; line endings make no difference; as specified, though not as cmark |
| `blocks:193` | `n >= f.len and scan` => `n >= 3 and scan` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:202` | `if (b.indent() >= 4 or b.blank()) {` => `if (b.indent() >= 4) {` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:208` | `.html => \|how\| if (how != .blank or !b.blank()) {` => `.html => \|how\| if (!b.blank()) {` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:284` | `(c == '`' and std.mem.indexOfScalarPos(u8, text, n, '`') != null)` => `false` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:286` | `.trim(u8, text[n..], " \t"))` => `.trim(u8, text[n..], ""))` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:291` | `scan.htmlBlock(text, !paragraph)` => `scan.htmlBlock(text, true)` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:387` | `(ordered and number != 1)` => `false` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:393` | `space > 4` => `space > 5` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:352` | `level > 6 or` => `level > 7 or` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:379` | `and n < 9 and` => `and n < 12 and` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:397` | `f.marker != marker) {` => `false) {` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:427` | `c.text[c.at - 1] != '\\'` => `true` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:459` | `columns == 0 or n != columns` => `columns == 0 or n < columns` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:494` | `if (b.spare_cells == 0) break;` => `if (b.spare_cells == 0) b.spare_cells = 1;` | output is bounded where a short document could ask for much |
| `blocks:514` | `b.number - 1 > parent.last_line` => `b.number - 1 >= parent.last_line` | the same as cmark and cmark-gfm; line endings make no difference; raw elements end with the Markdown around them; terminal |
| `blocks:564` | `if (b.loosened != none) b.doc.at(b.loosened).flags.loose = false;` => `{}` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:643` | `if (d.c == 0 or !d.valid) {` => `if (!d.valid) {` | what is not text is replaced |
| `blocks:643` | `d.c == 0 or !d.valid` => `d.c == 0` | what is not text is replaced |
| `blocks:90` | `source[at] == '\n') at += 1;` => `source[at] == '\n') at += 0;` | line endings make no difference |
| `blocks:597` | `parent.first != paragraph` => `paragraph == none` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:618` | `' ', 4 - b.column % 4)` => `' ', 4)` | the same as cmark and cmark-gfm; line endings make no difference |
| `inlines:358` | `if (!active) return false;` => `if (!active and p.pos > p.s.len) return false;` | the same as cmark and cmark-gfm; line endings make no difference; as specified, though not as cmark |
| `inlines:371` | `if (!b.image) p.inactive = p.brackets.items.len;` => `{}` | the same as cmark and cmark-gfm; line endings make no difference; as specified, though not as cmark |
| `inlines:419` | `if (b.nested) return null;` => `{}` | **nothing** |
| `inlines:363` | `try p.emphasis(b.delimiters);` => `{}` | the tests do not end |
| `inlines:333` | `(c != '_' or !right or mark_before)` => `true` | the same as cmark and cmark-gfm; line endings make no difference |
| `inlines:334` | `(c != '_' or !left or mark_after)` => `true` | the same as cmark and cmark-gfm; line endings make no difference |
| `inlines:437` | `(o.len + c.len) % 3 != 0 or c.len % 3 == 0` => `true` | the same as cmark and cmark-gfm; line endings make no difference |
| `inlines:436` | `return o.len == c.len;` => `return true;` | as specified, though not as cmark |
| `inlines:324` | `if (c == '~' and end - at > 2) return true;` => `{}` | the same as cmark and cmark-gfm |
| `inlines:469` | `o.left >= 2 and c.left >= 2` => `false` | the same as cmark and cmark-gfm; line endings make no difference; terminal |
| `inlines:431` | `* 6 + @as(usize, @intFromBool(d.can_open)) * 3 + d.len % 3` => `* 6` | the same as cmark and cmark-gfm; line endings make no difference |
| `inlines:220` | `std.mem.trim(u8, s[start..end], " ").len > 0` => `true` | the same as cmark and cmark-gfm; line endings make no difference |
| `inlines:270` | `i - start > 63` => `i - start > 64` | the same as cmark and cmark-gfm; line endings make no difference |
| `inlines:257` | `i - from < 2) return null;` => `i - from < 1) return null;` | the same as cmark and cmark-gfm; line endings make no difference |
| `inlines:243` | `.only_references, s[at + 1 .. end]` => `.with_escapes, s[at + 1 .. end]` | the same as cmark and cmark-gfm; line endings make no difference |
| `inlines:535` | `m.text.start != n.text.start + n.text.len` => `false` | the same as cmark and cmark-gfm; line endings make no difference; a terminal gets no control characters and no misleading order; characters that nobody sees; words only |
| `inlines:545` | `if (span.start & Document.decoded_bit != 0) return node;` => `{}` | memory may run out at any time |
| `autolink:50` | `if (u >= parts) return null;` => `if (u >= parts and at > s.len) return null;` | the same as cmark and cmark-gfm; line endings make no difference |
| `autolink:68` | `if (close <= open) break;` => `{}` | the same as cmark and cmark-gfm; line endings make no difference |
| `autolink:100` | `std.ascii.isAlphabetic(s[start - 1])) continue;` => `false) continue;` | the same as cmark and cmark-gfm; line endings make no difference |
| `autolink:123` | `if (dots == 0 or` => `if (` | the same as cmark and cmark-gfm; line endings make no difference |
| `autolink:124` | `if (end < s.len and s[end] == '@') return null;` => `{}` | the same as cmark and cmark-gfm; line endings make no difference |
| `scan:27` | `i - from <= 1000` => `i - from <= 1001` | limits of the specification |
| `scan:74` | `if (open > parens_max) return null;` => `{}` | limits of the specification |
| `scan:29` | `if (blank) null else` => `` | the same as cmark and cmark-gfm; line endings make no difference |
| `scan:111` | `if (to.after == at) return null;` => `{}` | the same as cmark and cmark-gfm; line endings make no difference |
| `scan:113` | `if (gap > to.after) if` => `if (gap >= to.after) if` | the same as cmark and cmark-gfm; line endings make no difference |
| `scan:118` | `if (end < s.len and s[end] != '\n') return null;` => `{}` | the same as cmark and cmark-gfm; line endings make no difference |
| `scan:151` | `if (i == v) return null;` => `{}` | the same as cmark and cmark-gfm; line endings make no difference |
| `References:148` | `if (size > r.budget) return null;` => `{}` | output is bounded where a short document could ask for much |
| `References:149` | `r.budget -= size;` => `{}` | output is bounded where a short document could ask for much |
| `References:111` | `or label.len > 999` => `` | limits of the specification |
| `References:120` | ` or !std.mem.eql(u8, r.labelOf(items[lo]), r.scratch.items)` => `` | the same as cmark and cmark-gfm; line endings make no difference; footnotes |
| `root:42` | `if (source.len > @min(options.max_len, Options.longest)) return` => `if (source.len > Options.longest) return` | output is bounded where a short document could ask for much |
| `url:18` | `0...' ', 0x7f => continue,` => `0x7f => continue,` | schemes |
| `url:23` | `std.ascii.toLower(c)` => `c` | schemes |
| `url:19` | `'/', '?', '#', '\\' => return true,` => `'/', '?', '\\' => return true,` | sanitized HTML |
| `url:33` | `(rest[t.len] == ';' or rest[t.len] == ',')` => `true` | schemes |
| `url:50` | `isAlphanumeric(c) or` => `isAlphanumeric(c) or c == '"' or` | the same as cmark and cmark-gfm; line endings make no difference; links are safe unless asked otherwise |
| `html:86` | `or prefix.len > 0 or url.isSafe(to, kind)` => `or kind == .link or kind == .image` | links are safe unless asked otherwise |
| `html:139` | `'>' => "&gt;",` => `'>' => ">",` | the same as cmark and cmark-gfm; line endings make no difference; as specified, though not as cmark; raw HTML; sanitized HTML |
| `html:140` | `'"' => "&quot;",` => `'"' => "\"",` | the same as cmark and cmark-gfm; line endings make no difference; links are safe unless asked otherwise; raw HTML; sanitized HTML |
| `html:123` | `if (s.len == name.len) return true;` => `{}` | **nothing** |
| `html:177` | `if (e.enter) r.sanitizer.enter() else try r.sanitizer.leave();` => `if (e.enter) r.sanitizer.enter();` | raw HTML; sanitized HTML; raw elements end with the Markdown around them |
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
| `terminal:245` | `0...8, 0xb...0x1f, 0x7f...0x9f => try f.char(0xfffd),` => `0...8, 0xb...0x1f => try f.char(0xfffd),` | a terminal gets no control characters and no misleading order |
| `terminal:246` | `0x202a...0x202e, 0x2066...0x2069 => try f.number(d.c),` => `` | a terminal gets no control characters and no misleading order |
| `terminal:247` | `if (!chars.isHidden(d.c)) try f.char(d.c)` => `try f.char(d.c)` | a terminal gets no control characters and no misleading order; characters that nobody sees |
| `terminal:480` | `0...8, 0xa...0x1f, 0x7f...0x9f => {` => `0...8, 0xa...0x1a, 0x7f...0x9f => {` | a terminal gets no control characters and no misleading order |
| `terminal:484` | `if (chars.isHidden(d.c)) {` => `if (false) {` | a terminal gets no control characters and no misleading order; characters that nobody sees |
| `terminal:599` | `if (c.right_to_left) try p.w.writeAll(left_to_right_mark);` => `{}` | a terminal gets no control characters and no misleading order |
| `terminal:415` | `if (!isAddress(doc, e.node)) try` => `if (false) try` | a terminal shows where links go; a terminal gets no control characters and no misleading order; a terminal shows the host of a long address |
| `terminal:428` | `return std.mem.eql(u8, s, doc.slice(n.text));` => `return true;` | a terminal shows where links go; a terminal gets no control characters and no misleading order; a terminal shows the host of a long address |
| `terminal:163` | `f.change(.{});` => `f.change(f.written);` | terminal |
| `terminal:84` | `p.margins_width + m.width > p.o.width / 2` => `false` | long and deep documents |
| `terminal:215` | `or f.word_width + width > f.width` => `` | terminal |
| `text:56` | `0...8, 0xb...0x1f, 0x7f...0x9f => false,` => `` | words only |
| `text:57` | `else => !chars.isHidden(d.c),` => `else => true,` | characters that nobody sees; words only |
| `chars:122` | `value != 0 and value <= 0x10ffff` => `value <= 0x10ffff` | the same as cmark and cmark-gfm; line endings make no difference |
| `chars:113` | `const most: usize = if (hex) 6 else 7;` => `const most: usize = 7;` | the same as cmark and cmark-gfm; line endings make no difference |
| `chars:122` | `!(value >= 0xd800 and value < 0xe000)` => `true` | the same as cmark and cmark-gfm; line endings make no difference |
| `inlines:124` | `!(p.options.footnotes and p.pos + 2 < s.len and s[p.pos + 2] == '^') and try` => `try` | the same as cmark and cmark-gfm; line endings make no difference; footnotes |
| `inlines:384` | `p.delimiters.shrinkRetainingCapacity(b.delimiters);` => `{}` | the same as cmark and cmark-gfm; line endings make no difference; footnotes |
| `inlines:379` | `label.len < 2 or label[0] != '^'` => `label.len < 2` | the same as cmark and cmark-gfm; line endings make no difference |
| `References:127` | `if (n.uses == 0) {` => `if (true) {` | the same as cmark and cmark-gfm; line endings make no difference; footnotes |
| `References:142` | `for (r.used.items) \|node\| r.doc.append(0, node);` => `{}` | the same as cmark and cmark-gfm; line endings make no difference; footnotes |
| `References:131` | `n.uses += 1;` => `n.uses = 1;` | the same as cmark and cmark-gfm; line endings make no difference |
| `blocks:277` | `.tag = .footnote, .indent = 4` => `.tag = .footnote, .indent = 5` | the same as cmark and cmark-gfm; line endings make no difference; footnotes |
| `blocks:271` | `(if (b.options.footnotes) scan.footnote(text) else null)` => `scan.footnote(text)` | footnotes |
| `scan:44` | `i == 2 or i > 1001` => `i > 1001` | the same as cmark and cmark-gfm; line endings make no difference |
| `scan:44` | `i == 2 or i > 1001 or` => `i == 2 or` | limits of the specification |
| `html:213` | `parent.tag == .footnote and n.next == Document.none` => `parent.tag == .footnote` | the same as cmark and cmark-gfm; line endings make no difference |
| `html:292` | `if (x.uses > 1) try w.print("-{d}", .{x.uses});` => `{}` | the same as cmark and cmark-gfm; line endings make no difference |
| `html:278` | `n.last == Document.none or doc.at(n.last).tag != .paragraph` => `n.last == Document.none` | the same as cmark and cmark-gfm; line endings make no difference |
| `terminal:438` | `to.len <= address_max or host.end <= address_max` => `true` | a terminal shows the host of a long address |
| `terminal:440` | `host.start <= userinfo_max` => `true` | a terminal shows the host of a long address |
| `terminal:445` | `try addressPart(f, to[host.start..host.end]);` => `{}` | a terminal shows the host of a long address |
| `terminal:447` | `to.len > @max(address_max, host.end)` => `to.len > address_max` | a terminal shows the host of a long address |
| `url:43` | `address[i] <= ' ' or address[i] == '/' or address[i] == '\\'` => `address[i] <= ' ' or address[i] == '/'` | hosts |
| `url:43` | `address[i] <= ' ' or` => `false or` | hosts |
| `url:45` | `std.mem.lastIndexOfScalar(u8, address[i..end], '@')` => `std.mem.indexOfScalar(u8, address[i..end], '@')` | hosts |
| `url:42` | `i += 1 else i = 0;` => `i = 0 else i = 0;` | a terminal shows the host of a long address |
| `chars:44` | `c >= 0x300 and within(&tables.hidden, c)` => `c >= 0x600 and within(&tables.hidden, c)` | characters that nobody sees |
