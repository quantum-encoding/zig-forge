# Mutations: how a message is framed

Each row breaks one check and runs `zig build test` (Zig 0.17.0-p2, x86_64 Linux, 25 December
2026). Unmodified, 34 of 34 tests pass.

| Broken check | Failing test |
|---|---|
| parser: request Content-Length through parseInt | a Content-Length is digits only |
| parser: response Content-Length through parseInt | a Content-Length is digits only |
| parser: request coding ends with chunked | a request's Transfer-Encoding is chunked, once, or refused |
| parser: a second Transfer-Encoding is taken | a request's Transfer-Encoding is chunked, once, or refused |
| parser: response coding by substring | a response is chunked when its last coding is |
| parser: a stray LF in a header is taken | a header line has no CR, LF or NUL inside |
| parseDigits: empty is 0 | sizes and codings that another server reads differently are refused |
| lib: Content-Length through parseInt | sizes and codings that another server reads differently are refused |
| lib: chunk size through parseInt | sizes and codings that another server reads differently are refused |
| lib: space before a chunk size is taken | sizes and codings that another server reads differently are refused |
| lib: request coding ends with chunked | sizes and codings that another server reads differently are refused |
| lib: a second Transfer-Encoding is taken | sizes and codings that another server reads differently are refused |
| lib: response coding by suffix | sizes and codings that another server reads differently are refused |
| lib: a stray LF in a header is taken | sizes and codings that another server reads differently are refused |
| lib: a stray LF in a chunk line is taken | sizes and codings that another server reads differently are refused |
