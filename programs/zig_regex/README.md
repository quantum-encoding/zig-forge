# zig_regex

Regular expressions with RE2's syntax, searched in time that is linear in the text, in Zig without
C or packages: a library, and the command line tool `zrx`.

There is no backtracking. A pattern becomes an automaton over bytes, and four engines share it:

- a **lazy DFA**, whose states are made while it runs and kept in a cache of limited size; one
  forwards for the end of a match and one backwards for its beginning,
- a **one-pass** matcher for the groups of patterns where each byte leaves one way to go on,
- a **Pike VM**, which follows all threads at once and can always answer. It takes over when the
  cache would be emptied all the time, and next to `\b` by Unicode's rules in text that is not ASCII,
- **prefilters** with vectors, for what every match begins with: a string, up to three bytes, or up
  to 64 strings at once (Teddy). More strings than that are left to the DFA, which does with them
  what Aho-Corasick would do.

It has no input or output, clock or global state, takes the caller's allocator, and compiles for
freestanding targets. No function calls itself deeper than a small fixed bound.

## Library

```zig
const regex = @import("zig_regex");

var re = try regex.compile(gpa, "(?P<user>[\\w.]+)@(\\w+)", .{});
defer re.deinit();                     // does not change; threads may share it
var s: regex.Scratch = try .init(gpa, &re);
defer s.deinit();                      // one for each thread

if (re.isMatch(&s, text)) {}
if (re.find(&s, text, .{})) |m| use(text[m.start..m.end]);

var groups: [3]?regex.Span = undefined;
var it = re.iterator(&s, text);
while (it.nextCaptures(&groups)) |m| {}
try re.replaceAll(&s, text, "\\2 at \\1", writer);

var set = try regex.compileSet(gpa, &.{ "foo", "ba[rz]" }, .{}, null);
set.matchSet(&t, text, &hits);         // hits[i]: pattern i matches somewhere

var st: regex.Stream = try .init(gpa, &re, .{ .groups = true });
try st.push(piece);                    // as often as there is more
while (try st.next(&groups)) |m| {}    // places count from the beginning of all text
st.finish();                           // and next() once more until it is null
```

Searches cannot fail: when there is no memory for the cache, the Pike VM answers from memory that
`Scratch.init` took. `Input` has `from`, `to` and `anchored`. `regex.describe(e)` puts an error in
words, and `regex.quote` makes a pattern of a text.

`Options`: the flags `i`, `m`, `s` and `U`; `longest` for the longest of the leftmost matches;
`syntax = .posix` for POSIX extended syntax; `unicode_perl` for `\d \s \w \b` by Unicode and not
ASCII; `bytes` for text that is not UTF-8; `literal`; `empty_in_char` to allow empty matches between
the bytes of a character, as RE2 does; and `limits`.

## Syntax

RE2's, as in <https://github.com/google/re2/wiki/Syntax>: classes with `[:name:]`, `\d \s \w \pN
\p{Greek}`, groups `(...)`, `(?:...)`, `(?P<name>...)`, `(?<name>...)`, flags `(?ims-U)`, greedy and
lazy repetition, `^ $ \A \z \b \B`, `\Q...\E`, `\C`, octal and hexadecimal escapes. `\p` knows
general categories, scripts, `gc=`, `sc=`, `scx=` and the properties of `PropList.txt` and
`DerivedCoreProperties.txt` of Unicode 17.0.0; upper and lower case, spaces, `-` and `_` in names do
not count, which RE2 is stricter about.

Not supported:

- back-references and lookaround, which cannot be had in linear time this way,
- POSIX's choice of groups: `longest` finds the match that POSIX says, but inside it the groups are
  those of the first way to it, as in RE2 and Go,
- operations on classes (`&&`), the flags `x`, `u` and `R`, `\<`, `\>`, `\b{start}`, and the Unicode
  properties for emoji and for breaking text,
- collating elements and equivalence classes (`[.x.]`, `[=x=]`),
- in a `Stream`, sets of patterns by `matchSet`, and `Input`.

Text that is not valid UTF-8 can be searched, but bytes that are no character match only `\C`. In
some loops whose first alternative is empty, as `()(?:|a+)*`, RE2 goes on where Perl, Python and this
library stop, so the match or its groups differ.

## Limits

`Limits` has a bound for everything that a pattern can cost; its defaults are 64 KiB of pattern, 999
groups in each other, 1000 for `{n}` and for the product of nested ones, 16 MiB for compiling and the
program, 67 million steps of compiling, 64 MiB for the memory of a `Scratch`, and 2 MiB for each of
its caches. The memory behind a cache can be up to half more than its limit, as lists grow. A pattern
over a limit is an error.

One search takes time proportional to the text, times the size of the program at worst. **Going
over all matches does not have that bound**: when each match can only be decided at the end of the
text, as with `[^z]*z|a` in a long text of `a` without `z`, every match costs a search to the end. RE2
and rust's regex are the same in this. A `Stream` keeps text while a match may have begun, at most
`most` bytes (1 MiB), and then only what follows a match that may still grow; more than `most` of
that is `error.TooMuchToKeep`.

## zrx

`zrx [OPTION]... PATTERN [FILE]...` prints what matches; `-g` with groups, `-b` their places, `-c`
the number, `-q` nothing, `-r TEXT` the input with matches replaced. `zrx --help` lists the rest.
With `-b`, `-c` and `-q` the input is a stream. It does not walk directories, print whole lines or
take grep's options.

## Speed

Megabytes a second for finding all matches in 0.9 MB of film subtitles (`en-sampled.txt` of
BurntSushi/rebar, sha256 `0d40805f...065d76ea`), and microseconds to compile the pattern, on
25 December 2026 on one core of an AMD EPYC 7B12 (Google Cloud e2-standard-4), compiled for that
processor with ReleaseFast: `zig build bench && zig-out/bin/bench en-sampled.txt`. Beside it rust's
regex 1.11.1 with the same patterns, on the same machine right after. Both find the same number of
matches.

| Pattern | matches | find | groups | stream | compile | rust find | rust groups | rust compile |
|---|---|---|---|---|---|---|---|---|
| `Sherlock Holmes` | 513 | 13839 | 13222 | 6066 | 3 | 26843 | 27069 | 3 |
| the same, `(?i)` | 522 | 4533 | 4455 | 3790 | 15 | 6940 | 5613 | 139 |
| five names | 714 | 4563 | 4447 | 3474 | 5 | 9237 | 9055 | 40 |
| the same, `(?i)` | 725 | 499 | 498 | 270 | 32 | 2791 | 2320 | 275 |
| `\w+` | 175218 | 71 | 67 | 73 | 3 | 118 | 61 | 6 |
| `\w+` by Unicode | 175191 | 71 | 66 | 73 | 1490 | 115 | 56 | 284 |
| `[a-zA-Z]+ing` | 4808 | 431 | 424 | 205 | 3 | 480 | 425 | 10 |
| `Holmes.{0,25}Watson\|Watson.{0,25}Holmes` | 23 | 6756 | 6751 | 3670 | 19 | 8436 | 8079 | 248 |
| `(\w+)\s+(\w+)` | 71899 | 116 | 66 | 112 | 5 | 193 | 68 | 14 |
| `[\w.+-]+@[\w-]+\.[\w.-]+` | 1 | 523 | 523 | 235 | 6 | 76792 | 78742 | 17 |
| `\pL{8,13}` | 11455 | 350 | 341 | 190 | 2506 | 418 | 340 | 2743 |
| `(?m)^.*$` | 30001 | 182 | 177 | 193 | 7 | 349 | 179 | 54 |

Rust's is faster at finding everywhere here, and by far when a pattern begins with anything and has a
rare byte further on, as an address has `@`: it looks for that byte first, which is not done here.
Without AVX2 the first lines are at 60 to 70 percent of these. Patterns with large Unicode classes
take a millisecond or two to compile, so compile them once.

## Tests

`zig build test` runs, with every engine and with caches too small to be of use:

- RE2's exhaustive tests: 5,716,884 pairs of pattern and text, four answers each, with groups
  (also alone: `zig build exhaustive`); and RE2's search tests, 1888 pairs,
- Glenn Fowler's POSIX tests as Go has them, 346, for matches and for RE2's choice of groups,
- the tests of rust's regex 1.11.1: 482 as searches and as streams, 55 as sets. Left out are 254
  for syntax that is not here and 48 for other ways to search,
- Go's tests of patterns: contents of classes, what is refused and what is not,
- each allocation failing in turn, and all buffers between pages that may not be touched.

`tools/fuzz.zig` compares the engines, streams and sets with each other on random patterns, and
`tools/compare_re2.py` compares with Google's RE2. On 25 December 2026 the
first ran 324,780 cases in twenty minutes without a difference, after a longer run before it had found
one in `Stream`; and of 479,996 pairs of random pattern and text RE2 (google-re2 1.1.20261208) answered
5 in another way, all with a loop whose first alternative is empty (see above).

`MUTATIONS.md` says which tests notice which change to the code, `vectors/README.md` where the tests
come from, and `MIGRATION.md` what zig_lens and zig_secret_scanner could do with this library.

The tables come from the Unicode Character Database (`tools/gen_unicode.py`), under the licence in
`UNICODE-LICENSE.txt`.
