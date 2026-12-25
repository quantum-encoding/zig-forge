# Where the test vectors come from

Every expected value here was written by someone else. The SHA-256 is of the file as published;
the tests check it after decompressing, so a repacked archive cannot change what is tested.

## Unicode Character Database 18.0.0

From <https://www.unicode.org/Public/18.0.0/ucd/>, under the Unicode License V3
(`LICENSE-UNICODE.txt`). Stored as `unicode/<name>.xz` (`xz -9e`), all lines.

| file | SHA-256 |
|---|---|
| `BidiTest.txt` | `9af2f882a4ab50912e388f069a673b94eacd82fa6d07d20a3ff7f3c759e905aa` |
| `BidiCharacterTest.txt` | `045b24d2c8ab066951bd32fe8c6b4de34647f72b5b1c7df0265f24ab53573e01` |
| `auxiliary/GraphemeBreakTest.txt` | `b0cf047ee94485bbdc846de2b902f5f8a815f6b674f9d04223cddadd91c9df31` |
| `auxiliary/WordBreakTest.txt` | `3dd70c071781276067c680d87303f60434adce7b067bd063194af374edad86a5` |
| `auxiliary/LineBreakTest.txt` | `fd9ff9eca411080085b41471bba79ae19d9db2e16924f9770b8509f1affd3f95` |

The property files the tables in `src/ucd/` are generated from are pinned the same way, in
`tools/gen_ucd.py`.

## Pango script runs

`unicode/script-pango.txt`: 600 mixed-script strings cut by `PangoScriptIter` (Pango 1.59.0),
written by `tools/pango_script_anchor.py`. No character in it has Script_Extensions, which Pango
does not read.
