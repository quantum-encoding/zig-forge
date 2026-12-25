# zig_lens and zig_secret_scanner: a plan

Read on 25 Dec 2026. Nothing there has been changed; each step can land by itself.

## zig_secret_scanner

It has 76 patterns (51 with a prefix, 11 with keywords, 7 for PEM, 5 for passwords in addresses,
one numbered, one by entropy). `scanLine` looks for each of them in each line, so a file is read
about 70 times. No pattern uses `matchRegexLike`, the small matcher in `scanner.zig`; it only looks
at the beginning of a line and stops at the first way that fails.

1. **Delete `matchRegexLike`, `charInClass` and `PatternType.regex_like`.** Only a test calls them, and
   whoever used them would get wrong answers.
2. **One look at a file instead of 70.** Compile the prefixes and keywords as one set of literals
   (`compileSet` with `.literal = true`) and go over the whole file with `Iterator`. Only a line
   with a hit is given to `scanLine`, with all patterns. The entropy pattern has no literal: it
   keeps its own pass. Findings must stay the same: compare the JSON of both versions over this
   repository and over the scanner's fixtures before the old way goes.
   Matches do not overlap, so a hit says which *line* to look at, not which pattern matched.
3. **Patterns from the user.** A `regex` field, compiled with the default limits, with the group
   `secret` as the finding when there is one, then `validateMatch` as today. This is what a
   repetition count, an alternative or `\b` in a rule needs; today that takes a change of code.
4. Built-in patterns stay as they are. "The whole token, then its length" is easier to say with
   `min_length` and `max_length` than with `{20}(?:[^A-Za-z0-9]|$)`.

`zig_core_utils/zsss` is another program with the same purpose and is owned by others.

## zig_lens

Its rules look for substrings and identifiers (`std.mem.indexOf`, `containsIdent`), and 16 rules
over one line at a time are not slow enough to matter. What a regular expression gives is rules
that cannot be written today.

1. **`regex_any` and `not_regex_any` in a rule**, beside `contains_any`: arrays of patterns,
   compiled when the TOML file is loaded, so that a bad pattern is an error with the rule's id and
   `regex.describe`. `lineFilterFires` asks `isMatch`. The set of a rule needs one `Scratch` for
   each thread. The four patterns that CLAUDE.md gives as `grep -nE` lines can then be rules.
2. **`contains_ident_any` becomes `\b(?:a|b|c)\b`** only if step 1 has landed and a comparison of
   the findings over the repository shows no difference: `isIdentChar` and `\w` are the same set.
3. The analyzers for Python, JavaScript, Go, C and Rust parse by hand, by indentation and
   brackets. A regular expression cannot count brackets; leave them.

Both programs import by path, as zig_lens does with zig_toml:
`b.path("../zig_regex/src/root.zig")`. Neither is a row in `libs.toml` today. If one becomes a
consumed archive, its `sources` must have `programs/zig_regex/src`.

## Others

| Program | Has | |
|---|---|---|
| `zig_core_utils/lib/core/regex.zig` | POSIX with back-references, GNU's extensions and messages, POSIX's choice of groups | stays |
| `zedit/src/regex.zig` | POSIX over a text in pieces, line by line, stopping and going on | stays; its groups are POSIX's, which are not here |
| `zig_js` | JavaScript's, with back-references and lookaround | stays |
