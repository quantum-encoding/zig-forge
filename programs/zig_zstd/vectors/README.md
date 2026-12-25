# Where the vectors are from

SHA256SUMS has the hashes of the decoded contents, computed with the reference programs.
`python3 -I index.py` writes `data.zig`.

| Directory | What | Source |
|---|---|---|
| `golden/`, `errors/` | `tests/golden-decompression` and `golden-decompression-errors` | zstd 1.5.7 |
| `dictionary/http-dict-missing-symbols`, `http` | `tests/golden-dictionaries`, `golden-compression` | zstd 1.5.7 |
| `dictionary/sample.txt` | `examples/streaming_compression.c` | zstd 1.5.7 |
| `dictionary/*.dict`, `sample.*.zst` | made with `zstd --train` and `zstd -D` | zstd 1.5.7 |
| `corpus/` | frames of `tests/decodecorpus`, seed 8879 | zstd 1.5.7 |
| `crafted/no-literals.zst` | 35 bytes written by hand: a raw block, then one sequence without literals as the very end of the input; `zstd -dc` decodes it | RFC 8878 |
| `damaged-zstd/` | frames of `corpus/` and `golden/`, damaged; `zstd -dc --no-check` refuses them | `tools/pick_damaged.py` |
| `damaged-zstd/strict/` | the same, but zstd lets them through and RFC 8878 does not | `tools/pick_damaged.py` |
| `xz/` | `tests/files/*.xz` | xz 5.8.2 |
| `xz-filters/` | written by `xz --FILTER=start=4096 --delta=dist=3` from `tools/xz_inputs.py code` | xz 5.8.2 |
| `damaged-xz/` | files of `xz/`, damaged; `xz -dc --ignore-check` refuses them | `tools/pick_damaged.py` |

Files in `damaged-*` are named after the check that refused them when they were made.

- zstd 1.5.7, BSD or GPL-2.0: https://github.com/facebook/zstd/releases/download/v1.5.7/zstd-1.5.7.tar.gz,
  sha256 eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3
- xz 5.8.2, test files 0BSD: https://github.com/tukaani-project/xz/releases/download/v5.8.2/xz-5.8.2.tar.gz,
  sha256 ce09c50a5962786b83e5da389c90dd2c15ecd0980a258dd01f70f9e7ce58a8f1
- RFC 8878: https://www.rfc-editor.org/rfc/rfc8878.txt,
  sha256 8ee6be03534113f5689cda75b9539a02e0704a2506d420814223e506420aeea4
- RFC 9659: https://www.rfc-editor.org/rfc/rfc9659.txt,
  sha256 a43584f250506db54df8bc9ff90652888135369fbc331453f67a71829b0827a2
- Silesia corpus, for sizes and speeds only: https://sun.aei.polsl.pl/~sdeor/corpus/silesia.zip,
  sha256 0626e25f45c0ffb5dc801f13b7c82a3b75743ba07e3a71835a41e3d9f63c77af
