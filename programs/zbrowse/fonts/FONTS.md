# Bundled fonts

Static TrueType fonts, byte for byte the members of the release archives, embedded by
`fonts.zig`. Inter Regular and JetBrains Mono Regular come from `programs/zfont/fonts`.

| files | role | source | archive SHA-256 | licence |
|---|---|---|---|---|
| `Inter-Bold`, `-Italic`, `-BoldItalic` | sans-serif | `https://github.com/rsms/inter/releases/download/v4.1/Inter-4.1.zip`, `extras/ttf/` | `9883fdd4a49d4fb66bd8177ba6625ef9a64aa45899767dde3d36aa425756b11e` | SIL OFL 1.1, `programs/zfont/fonts/LICENSE-Inter.txt` |
| `JetBrainsMono-Bold`, `-Italic`, `-BoldItalic` | monospace | `https://github.com/JetBrains/JetBrainsMono/releases/download/v2.304/JetBrainsMono-2.304.zip`, `fonts/ttf/` | `6f6376c6ed2960ea8a963cd7387ec9d76e3f629125bc33d1fdcd7eb7012f7bbf` | SIL OFL 1.1, `programs/zfont/fonts/OFL-JetBrainsMono.txt` |
| `LiberationSerif-*` | serif, with the metrics of Times New Roman, so pages break lines where other browsers do | `https://github.com/liberationfonts/liberation-fonts/files/7261482/liberation-fonts-ttf-2.1.5.tar.gz` | `7191c669bf38899f73a2094ed00f7b800553364f90e2637010a69c0e268f25d0` | SIL OFL 1.1, `LICENSE-Liberation.txt` |

SHA-256 of each file is in `SHA256SUMS` (`shasum -a 256 -c SHA256SUMS`).
