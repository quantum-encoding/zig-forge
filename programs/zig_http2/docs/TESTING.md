# How zig_http2 is tested

| source | what runs | result |
|---|---|---|
| RFC 7541, `rfc-editor.org/rfc/rfc7541.txt`, sha256 `2239d7f8fb839b69ae2e928e685559b11376888269f131512197a0e3bacf7f7a` | tables and Appendix C extracted by `tools/gen_rfc7541.py`; C.1's integers, and all 16 blocks of C.2 to C.6 decoded, and encoded octet for octet, with the dynamic table compared after each | `zig build test` |
| [hpack-test-case](https://github.com/http2jp/hpack-test-case) `8a1406e7d14bfcb6c046021f13cc15cfb162726d` (MIT) | 16 vendored stories from 14 encoders, `src/testdata/hpack-test-case/SHA256SUMS` | `zig build test` |
| the same, whole checkout | `zig build hpack-suite -- <dir>` | 446 of 446 stories, 47,142 blocks, 548,382 fields |
| [http2-frame-test-case](https://github.com/http2jp/http2-frame-test-case) `5c67db0d4d68e1fb7d3a241d6e01fc04d981f465` (MIT) | all of it: 12 valid and 22 invalid frames, sha256 of each file in the bundle | 34 of 34, `zig build test` |
| [python-hpack](https://pypi.org/project/hpack/) 4.2.0, wheel sha256 `858ac0b02280fa582b5080d68db0899c62a80375e0e5413a74970c5e518b6986` | decodes what our encoder wrote for the suite's 32 raw stories, `tools/check_encoder.py` | 3,384 of 3,384 blocks |
| [nghttp2](https://nghttp2.org) 1.52.0 (Debian 12's library) | `tools/diff_nghttp2.py`: generated conversations, valid and broken, to our server connection and to nghttp2's; what the application is given is compared | 13,464,800 conversations, no unexplained difference |
| [h2spec](https://github.com/summerwind/h2spec) 2.6.0, release tarball sha256 `157ee0de702e01ad40e752dbf074b366027e550c8e7504f9450da2809e279318` | `--strict` against the example servers | plain TCP: 147 of 147; TLS 1.3: 147 of 147; none skipped |
| curl 8.24.0 (nghttp2 1.72.0, OpenSSL 4.1.1), Node 26.15.1 | curl and Node's client to our server, over plain TCP and over TLS with the certificate verified; ALPN chosen and refused; a real rapid reset; our client to Node's server the same two ways and to ours over TLS; our client refusing an unknown issuer, a forged one, a wrong name and a server without "h2" | 46 of 46 checks |

The last two rows are one runner, which counts each h2spec run as a check (48 of 48):

```sh
zig build -Doptimize=ReleaseSafe && (cd examples/tls && zig build -Doptimize=ReleaseSafe)
node tools/interop.mjs zig-out/bin <h2spec> examples/tls/zig-out/bin
```

The nghttp2 row is run with

```sh
python3 tools/diff_nghttp2.py zig-out/bin/trace <seed> <seconds>
```

Tests of our own: 78 in `zig build test` (Debug, ReleaseSafe and ReleaseFast), among them 300
connections of echoed requests under random cuts and windows, 40,000 mutated conversations,
200,000 mutated header blocks, and the server and client with each allocation failing in turn.
122 mutations, all caught ([MUTATIONS.md](../MUTATIONS.md)).

`zig build soak -Doptimize=ReleaseSafe -- 45 99` ran 34,194,000 mutated conversations without a
panic or a broken bound. Zig's coverage-guided fuzzer has two targets here:
`zig build test-unit -Doptimize=ReleaseSafe --fuzz=600K` (header blocks) and the same with
`test-property` (whole conversations). It needs a release mode: Debug has no coverage data on
x86_64. 611,592 and 600,258 runs found no failure, and few new paths: the coverage hardly grew.
