`resvg/`: 367 tests of resvg 0.51.0 with its pictures, unchanged: about five from each folder of
`crates/resvg/tests/tests`, spread evenly over those that match and name no other file, and those that MUTATIONS.md needed.

- Source: https://github.com/linebender/resvg/archive/refs/tags/v0.51.0.tar.gz
- sha256: ea1217acbbc07a5260ebf824503cb75d4080493485235cbe67f97e7921b076ba
- Licence: Apache-2.0 or MIT; `resvg/LICENSE-MIT`

`differences.txt`: the tests of the whole suite that differ, with the reason.

`paths/`: 14 of the same tests with text on a path, with pictures drawn by resvg 0.51.0 built with
`base_arclen_accuracy = 0.0005` instead of 0.5 in `crates/usvg/src/text/layout.rs` (rustc 1.101.0).

`fonts/`: the fonts of resvg's tests, reduced to the letters used here with fontTools 4.69.1:
`pyftsubset FONT --text-file=ALL --layout-features='*' --name-IDs=1,2,13,14,16,17 --notdef-outline
--no-hinting --legacy-kern --drop-tables+=meta`. SIL Open Font License 1.1 or Apache-2.0; the
licences are beside them. Source Sans is left out: its name may not be used for a changed font.
