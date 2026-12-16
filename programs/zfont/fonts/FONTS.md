# Bundled fonts

Two static TrueType instances (sfnt version `0x00010000`, `glyf` and `loca` outlines, no
`CFF `, no `fvar`/`gvar`), embedded by `bundled.zig`. Their table directories are checked at
compile time (`src/static_check.zig`): a font that is not a static `glyf` instance fails the
build.

| file | role | source | version | SHA-256 | licence |
|---|---|---|---|---|---|
| `Inter-Regular.ttf` | UI sans | `https://github.com/rsms/inter/releases/download/v4.1/Inter-4.1.zip`, member `extras/ttf/Inter-Regular.ttf` | Inter 4.1 | `40d692fce188e4471e2b3cba937be967878f631ad3ebbbdcd587687c7ebe0c82` | SIL OFL 1.1, `LICENSE-Inter.txt` (SHA-256 `262481e844521b326f5ecd053e59b98c8b2da78c8ee1bdbb6e8174305e54935a`) |
| `JetBrainsMono-Regular.ttf` | monospace | `https://github.com/JetBrains/JetBrainsMono/releases/download/v2.304/JetBrainsMono-2.304.zip`, member `fonts/ttf/JetBrainsMono-Regular.ttf` | JetBrains Mono 2.304 | `a0bf60ef0f83c5ed4d7a75d45838548b1f6873372dfac88f71804491898d138f` | SIL OFL 1.1, `OFL-JetBrainsMono.txt` (SHA-256 `30f0c136e3c88e422d0791acd97238870f9054a9729bc34cf2ff0d4ed8cac4ad`) |

Release archives: `Inter-4.1.zip` SHA-256
`9883fdd4a49d4fb66bd8177ba6625ef9a64aa45899767dde3d36aa425756b11e`; `JetBrainsMono-2.304.zip`
SHA-256 `6f6376c6ed2960ea8a963cd7387ec9d76e3f629125bc33d1fdcd7eb7012f7bbf`. Downloaded
16 Dec 2026; the files are byte-for-byte the archive members.

Both fonts carry their kerning in `GPOS` only; neither has a legacy `kern` table, so zfont's
`kern` support (GUI_SPEC §3.5) changes nothing for them. GSUB/GPOS are out of scope in
version 1.

Table directories (both): `GDEF GPOS GSUB OS/2 cmap cvt  fpgm gasp glyf head hhea hmtx loca
maxp name post prep`. The hinting tables (`cvt `, `fpgm`, `prep`) are ignored: zfont does not
hint.
