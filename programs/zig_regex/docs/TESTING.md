# How zig_regex is tested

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
5 in another way, all with a loop whose first alternative is empty .

`MUTATIONS.md` says which tests notice which change to the code, `vectors/README.md` where the tests
come from, and `MIGRATION.md` what zig_lens and zig_secret_scanner could do with this library.

The tables come from the Unicode Character Database (`tools/gen_unicode.py`), under the licence in
`UNICODE-LICENSE.txt`.
