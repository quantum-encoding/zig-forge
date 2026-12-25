# zig_regex mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [PATTERN]]` breaks a copy of the code in one place at a time, as
`tools/mutations.txt` lists, and runs the unit tests on it. What these do not notice goes to 4000
random patterns (`zig build fuzz-some`) and to RE2's exhaustive tests.

Run on 25 December 2026 with the forge's Zig 0.17.0-p2, ReleaseSafe, x86_64 Linux: **73 of
77 were noticed.** The whole list ran once; the changes that then survived, or did not compile,
ran again after tests were added or the change was written in another way.

Nothing notices these, because they change no answer:

- `Dfa`, comparing `need`: when the rest of two states is equal, so is this. It is there to be read.
- `prefilter`, `whole`: a string that was cut has all the length it may have, so nothing is added
  to it whether it counts as whole or not.
- `Regex`, `.first` and `.last` of a stream's text: four bytes on both sides of the search are there
  whenever text is missing beyond them, so its ends are never asked about.

The first run left more unnoticed. From it come the tests of empty matches between characters, of
the longest of several patterns, of sequences that UTF-8 does not have, of strings cut in every
place, of what a stream keeps, and the random patterns as a part of `zig build test`.

| Place | Code | Changed to | Noticed by |
|---|---|---|---|
| `parse:629` | `if (digits.len == 0 or (digits.len > 1 and digits[0] == '0')) return null` | `if (digits.len == 0) return null` | a brace with a leading zero is only a brace, as in RE2 |
| `parse:578` | `if (p.repeated_at == from) return error.RepeatOfRepeat` | `if (p.repeated_at == from + 1) return error.RepeatOfRepeat` | Go's tests of what a pattern may be |
| `parse:619` | `if (max) \|m\| if (m > p.set.max_repeat or m < min) return error.BadRepeatSize` | `if (max) \|m\| if (m > p.set.max_repeat) return error.BadRepeatSize` | Go's tests of what a pattern may be |
| `parse:585` | `if (count.* > p.set.max_repeat) return error.BadRepeatSize` | `if (false) return error.BadRepeatSize` | Go's tests of what a pattern may be; limits and the pattern that is wrong |
| `parse:394` | `if (p.frames.items.len > p.set.max_nesting) return error.NestingTooDeep` | `if (p.frames.items.len > p.set.max_nesting + 1) return error.NestingTooDeep` | Go's tests of what a pattern may be; limits and the pattern that is wrong |
| `parse:809` | `if (c == ']' and !first) break` | `if (c == ']') break` | Fowler's tests, as Go has them for RE2's choice of groups |
| `parse:827` | `if (hi < lo) return error.BadClassRange` | `if (false) return error.BadClassRange` | Go's tests of what a pattern may be |
| `parse:716` | `'s' => "\t\n\x0c\r  "` | `'s' => "\t\r  "` | Go's tests of what a pattern may be |
| `parse:853` | `.{ "space", "\t\r  " }` | `.{ "space", "\t\n\x0c\r  " }` | exhaustive |
| `parse:270` | `p.flags = f.flags;` | `_ = f.flags;` | the tests of rust's regex |
| `parse:733` | `negated = !negated;` | `negated = true;` | RE2's search tests; Go's tests of what a pattern may be |
| `parse:151` | `while (f.next()) \|c\| try s.add(c, c);` | `_ = &f;` | RE2's search tests; Go's tests of what a pattern may be; Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex |
| `parse:530` | `all.from_start = true` | `all.from_start = false or k == 0` | what is held to the start of the text |
| `parse:602` | `.from_start = sub.from_start and min > 0` | `.from_start = sub.from_start` | the tests of rust's regex; what is held to the start of the text |
| `parse:558` | `node.from_start = node.from_start and b.from_start` | `node.from_start = node.from_start or b.from_start` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex; names, groups, replacing, quoting; prefilters find what a plain search finds; what is held to the start of the text |
| `parse:576` | `greedy = !greedy;` | `greedy = !!greedy;` | the tests of rust's regex |
| `Prog:254` | `if (r.sub.min_len == 0) try c.add(fork(ret, f.next, r.greedy)) else f.loop` | `f.loop` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex |
| `Prog:244` | `const tail = if (r.max) \|m\| m - r.min else 1` | `const tail = if (r.max) \|m\| (m - r.min) / 2 else 1` | Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex; a stream keeps no more than it may |
| `Prog:215` | `if (c.options.backwards) l.mirrored() else l` | `l` | the tests of rust's regex |
| `Prog:533` | `if (lo <= 0xdfff and hi >= 0xd800) {` | `if (false) {` | bytes that are no character are none for any class; classes backwards, both ways |
| `Prog:432` | `@memset(words[0xd800 >> 6 .. 0xe000 >> 6], 0);` | `{}` | classes backwards, both ways |
| `Prog:477` | `(z > 0 or v >= 16)` | `true` | classes backwards, both ways |
| `Prog:456` | `m[0][0] &= ~@as(u64, 0xffffffff);` | `{}` | classes backwards, both ways |
| `Prog:436` | `@memset(words[0..2], 0);` | `{}` | classes backwards, both ways |
| `Prog:141` | `if (c.looks.contains(.line_start) or c.looks.contains(.line_end)) E.range(&c.edges, '\n', '\n');` | `{}` | the tests of rust's regex |
| `Prog:142` | `if (c.looks.contains(.char_edge)) E.range(&c.edges, 0x80, 0xbf);` | `{}` | empty matches are between characters |
| `Prog:147` | `E.range(&c.edges, '_', '_');` | `{}` | exhaustive |
| `Prog:591` | `== t.unicodeWord(at, false) and !t.broken(at)` | `== t.unicodeWord(at, false)` | the tests of rust's regex |
| `Prog:592` | `.char_edge => at == b.len or b[at] & 0xc0 != 0x80` | `.char_edge => true` | the tests of rust's regex; when memory runs out; empty matches are between characters |
| `Pike:187` | `p.places[r.slot] = r.old;` | `p.places[r.slot] = @max(r.old, p.places[r.slot]);` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups |
| `Pike:146` | `if (slots[0] > p.best[0]) break;` | `{}` | the longest of several patterns |
| `Pike:147` | `if (slots[0] == p.best[0] and p.best[1] >= base + at) continue;` | `{}` | the longest of several patterns |
| `Pike:136` | `if (p.anchored) p.seeding = false;` | `{}` | held to a place, in patterns that are not one-pass |
| `prefilter:43` | `text.len -\| (p.longest - 1)` | `text.len -\| (p.longest - p.longest)` | the tests of rust's regex; what is looked for first, cut in every place |
| `prefilter:44` | `return @min(edge, got orelse edge);` | `return got orelse edge;` | what is looked for first, cut in every place |
| `Dfa:355` | `d.kind == .first) break;` | `d.kind == .longest) break;` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex; prefilters find what a plain search finds; the longest of several patterns |
| `Dfa:345` | `if (d.found.items.len > 0) break;` | `{}` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups; the longest of several patterns |
| `Dfa:365` | `d.fresh = seeding and d.roots.items.len == 0;` | `d.fresh = seeding;` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex; when memory runs out; prefilters find what a plain search finds; the longest of several patterns; a stream keeps no more than it may |
| `Dfa:310` | `d.fresh = false;` | `{}` | the tests of rust's regex |
| `Dfa:238` | `const items = if (need.count() == 0) d.other.items else d.roots.items;` | `const items = d.other.items;` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex; names, groups, replacing, quoting; sets; when memory runs out; empty matches are between characters; a brace with a leading zero is only a brace, as in RE2 |
| `Dfa:380` | `if (d.clears == clears) d.table` | `if (d.clears >= clears) d.table` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex |
| `Dfa:364` | `if (d.found.items.len > 0 and d.kind != .all) seeding = false;` | `if (d.found.items.len > 0 and d.kind == .all) seeding = false;` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex; names, groups, replacing, quoting; sets; when memory runs out; pages around every buffer that may not be touched; prefilters find what a plain search finds; empty matches are between characters; what is looked for first, cut in every place |
| `Dfa:336` | `if (b == '\n') after.insert(.line_start);` | `if (b == '\r') after.insert(.line_start);` | the tests of rust's regex |
| `Dfa:318` | `if (b == null or b.? & 0xc0 != 0x80) have.insert(.char_edge);` | `have.insert(.char_edge);` | the tests of rust's regex; when memory runs out; empty matches are between characters |
| `Dfa:222` | `if (which <= 1) have.insert(.line_start);` | `if (which == 0) have.insert(.line_start);` | the tests of rust's regex |
| `Dfa:216` | `if (wordy) if (before) \|x\| if (x >= 0x80) return error.GaveUp;` | `_ = wordy;` | the tests of rust's regex |
| `Dfa:252` | `and s.after_word == after_word and` | `and` | fuzz-some |
| `Dfa:252` | `s.need.bits.mask == need.bits.mask and` | `true and` | **nothing** |
| `Dfa:252` | `s.seeding == seeding and` | `true and` | fuzz-some |
| `Dfa:354` | `d.found.items[0] = @min(d.found.items[0], pattern)` | `d.found.items[0] = pattern` | the longest of several patterns |
| `Dfa:555` | `if (next & match_flag != 0) last = i;` | `if (next & match_flag != 0 and last == null) last = i;` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex; when memory runs out; prefilters find what a plain search finds |
| `OnePass:76` | `if (seen[s.id] == turn) return null;` | `if (seen[s.id] == turn) continue;` | exhaustive |
| `OnePass:119` | `if (w.next != 0 and w.* != way) return null;` | `{}` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex; held to a place, in patterns that are not one-pass |
| `OnePass:155` | `if (here and way.match_first and !longest) break;` | `if (here and way.match_first and longest) break;` | the tests of rust's regex |
| `OnePass:156` | `if (way.looks != 0 and !holds(text, way.looks, at)) break;` | `{}` | RE2's search tests; the tests of rust's regex |
| `OnePass:96` | `if (x.slot >= max_slots) return null;` | `if (x.slot >= max_slots) continue;` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups |
| `prefilter:122` | `if (at > last) return null;` | `{}` | prefilters find what a plain search finds |
| `prefilter:118` | `while (i <= last and text.len - i >= far + width)` | `while (i <= last and text.len - i >= far + 1)` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex; names, groups, replacing, quoting; when memory runs out; pages around every buffer that may not be touched; prefilters find what a plain search finds; the longest of several patterns |
| `prefilter:185` | `while (text.len -\| i >= width + 2)` | `while (text.len -\| i >= width)` | pages around every buffer that may not be touched; prefilters find what a plain search finds |
| `prefilter:291` | `if (r.min > 0) return part;` | `if (r.max != 0) return part;` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex |
| `prefilter:288` | `if (r.max != 1) for (part) \|*l\| {` | `if (false) for (part) \|*l\| {` | RE2's search tests; Fowler's tests, as Go has them for RE2's choice of groups; the tests of rust's regex |
| `prefilter:321` | `.whole = y.whole and len == y.s.len` | `.whole = y.whole` | **nothing** |
| `prefilter:336` | `l.* = .{ .s = l.s[0..most], .whole = false };` | `l.* = .{ .s = l.s[1..], .whole = false };` | the tests of rust's regex |
| `Regex:280` | `if (from > to) return null;` | `if (from > text.len) return null;` | the tests of rust's regex; names, groups, replacing, quoting |
| `Regex:347` | `if (m.start == m.end and it.last == m.end) {` | `if (false) {` | the tests do not end |
| `Regex:534` | `const from = @min(w.clean, last.at);` | `const from = last.at;` | the tests of rust's regex |
| `Regex:498` | `if (st.at - keep > st.most) return error.TooMuchToKeep;` | `{}` | a stream keeps no more than it may |
| `Regex:521` | `if (w.at - w.clean > st.most) return error.GaveUp;` | `{}` | a stream keeps no more than it may |
| `Regex:556` | `const n = before -\| around;` | `const n = before;` | the tests of rust's regex |
| `Regex:495` | `.last = st.ended }, st.base` | `.last = true }, st.base` | **nothing** |
| `Regex:495` | `.first = st.base == 0, .last = st.ended }, st.base` | `.first = true, .last = st.ended }, st.base` | **nothing** |
| `Regex:105` | `if (e == error.OutOfMemory and limited.hit) error.PatternTooBig else e` | `e` | Go's tests of what a pattern may be; limits and the pattern that is wrong |
| `Regex:165` | `patterns.len) > options.limits.scratch)` | `patterns.len) == options.limits.scratch)` | limits and the pattern that is wrong |
| `unicode:163` | `if (c < least or c > max_char or (c >= 0xd800 and c <= 0xdfff)) return bad;` | `if (c < least and c > max_char) return bad;` | sequences that UTF-8 does not have |
| `unicode:173` | `return if (d.len == k) d.c else null;` | `return d.c;` | bytes that belong to no character, read backwards |
| `unicode:56` | `if (c == ' ' or c == '-' or c == '_') continue;` | `{}` | names; the tests of rust's regex |
| `limit:18` | `if (new > old and new - old > l.left) {` | `if (new > old and new - old > l.left and l.left < 0) {` | Go's tests of what a pattern may be; limits and the pattern that is wrong |
