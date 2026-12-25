# zig_http2

`zig_http2` encodes and decodes HPACK header blocks (RFC 7541), the header compression of
HTTP/2, with a bounded dynamic table; the HTTP/2 connection itself is not here yet.

Pure Zig, no dependencies, no OS calls: the caller passes the allocator, and everything is
allocated in `init` at sizes the caller chooses.

| build module | what it is |
|---|---|
| `huffman` | the Huffman code of RFC 7541 Appendix B: `encodedLen`, `encode`, `maxDecodedLen`, `decode`. One file, no imports; also what QPACK (RFC 9204) needs |
| `http2` | `hpack.Decoder`, `hpack.Encoder`, `hpack.FieldList` |

```sh
zig build test
zig build hpack-suite -- <hpack-test-case>      # every story of the public suite
```

## Tests from outside

| source | what runs | result |
|---|---|---|
| RFC 7541 (rfc-editor.org `rfc7541.txt`, sha256 `2239d7f8…7f7a`) | tables and Appendix C extracted by `tools/gen_rfc7541.py`; C.1 integers and all 16 blocks of C.2–C.6, decoded and encoded byte for byte, dynamic table compared after each | in `zig build test` |
| [http2jp/hpack-test-case](https://github.com/http2jp/hpack-test-case) at `8a1406e7` (MIT) | 16 vendored stories from 14 encoders (`src/testdata/hpack-test-case/SHA256SUMS`) | in `zig build test` |
| the same, whole checkout | `zig build hpack-suite -- <dir>` | 446 of 446 stories, 47,142 blocks, 548,382 fields |
| [python-hpack](https://pypi.org/project/hpack/) 4.2.0 | decodes what our encoder writes for the suite's 32 raw stories (`tools/check_encoder.py`) | 3,384 of 3,384 blocks equal |
