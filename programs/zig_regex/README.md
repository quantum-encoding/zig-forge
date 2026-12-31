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

## Tests and details

`zig build test` runs the tests.

- [How it is tested, and against what](docs/TESTING.md)
- [Speed](docs/SPEED.md)
