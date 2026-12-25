# zig_http2

`zig_http2` speaks HTTP/2 (RFC 9113, with HPACK, RFC 7541) as a client and as a server, over
any stream of octets the caller supplies.

Pure Zig, no C, no package dependencies. The protocol core makes no OS calls: the caller passes
the allocator, the octets and a clock. It compiles for `x86_64-freestanding` and
`aarch64-freestanding` (checked by `zig build test`). Built and tested with the forge's patched
Zig 0.17.0 on x86_64 Linux and arm64 macOS; nothing else has been run. Audited:
[AUDIT.md](AUDIT.md).

| build module | what is in it |
|---|---|
| `huffman` | the Huffman code of RFC 7541 Appendix B, which QPACK shares: `encodedLen`, `encode`, `maxDecodedLen`, `decode`. One file, no imports |
| `http2` | everything else, below |

| in `http2` | what it is |
|---|---|
| `Connection` | one connection, client or server, no I/O: `receive(octets)` gives events, `pendingOutput` / `outputSent` the octets to send. Streams, both flow-control windows, SETTINGS, GOAWAY, trailers, 1xx |
| `Server`, `serve` | whole requests to a handler, responses back; content from memory or from a `Source` read as the peer takes it. `Server` does no I/O; `serve` runs it over a `std.Io.Reader` and `std.Io.Writer` |
| `Client` | blocking: `fetch`, or `start` and `finish` for several requests at once, over a `std.Io.Reader` and `std.Io.Writer` |
| `serveSecure`, `SecureStream` | `Server` over a TLS connection, and one as the reader and writer that `Client` takes. The connection is a parameter with the interface of `programs/zig_tls`, on which nothing here depends |
| `hpack`, `frame`, `fields` | the codec, the frames, and what makes a header list malformed |

```zig
const http2 = @import("http2");

fn handle(_: *anyopaque, arena: std.mem.Allocator, r: *const http2.server.Request) anyerror!http2.server.Response {
    return .{ .body = .{ .bytes = try std.fmt.allocPrint(arena, "you asked for {s}\n", .{r.head.path}) } };
}

var server = try http2.Server.init(gpa, .{}, clock, .{ .context = &app, .handleFn = handle });
defer server.deinit();
const failure = try http2.serve(&server, reader, writer); // null, or how the peer broke the rules

var client = try http2.Client.init(gpa, reader, writer, .{}, clock);
defer client.deinit();
var response = try client.fetch(.{ .authority = "example.com", .path = "/" });
defer response.deinit();
```

```sh
zig build test                                  # everything that needs nothing from outside
zig build example-server -- 8080                # then: curl --http2-prior-knowledge http://127.0.0.1:8080/
zig build example-client -- 127.0.0.1 8080 / /trailers
cd examples/tls && zig build run -- 8443 chain.pem key.pem      # TLS 1.3 and ALPN, through zig_tls
cd examples/tls && zig build run-client -- 127.0.0.1 8443 localhost roots.pem /
```

## Limits

Each is a field of `Config` (or `server.Options`) and has a test. Going past one of the
"connection" kind sends GOAWAY with ENHANCE_YOUR_CALM.

| attack | limit | default | what happens |
|---|---|---|---|
| rapid reset, CVE-2023-44487; and making the server reset, CVE-2025-8671 | `resets` | 200 at once, then 33/s | connection |
| CONTINUATION flood | `max_continuations`, `max_header_block` | 8 frames, 32 KiB | connection |
| HPACK bomb | `max_header_list_size` | 32 KiB, counted as RFC 9113 §6.5.2 | request answered 431; the connection goes on, unless there are many (`overhead`) or the block makes the table copy more than 4 times the limit and the block together |
| memory held by compression | `header_table_size`, `encoder_table_size` | 4 KiB each | the peer cannot raise them |
| PING, SETTINGS, PRIORITY, empty DATA, WINDOW_UPDATE and unknown-frame floods, header lists over the limit | `overhead` | 1000 at once, then 200/s | connection |
| replies the peer never reads | `max_queued_replies` | 1000 frames | connection |
| too many streams | `max_concurrent_streams` | 100 | REFUSED_STREAM |
| request smuggling, response splitting | `fields.zig` | always on | malformed request: RST_STREAM, never reaches the handler |
| large or many uploads | `max_request_body`, `max_buffered` | 1 MiB, 8 MiB a connection | 413, 503 |

Header validation refuses more than §8.2.1 requires: names must be RFC 9110 tokens, values may
hold no control but tab, `content-length` must be one plain number that matches the content,
`host` must agree with `:authority`, an http or https request must have one of them, trailers
may hold neither `content-length` nor `host`, and `:path` may hold no blank, control or `#`. The same
checks run on what we send.

## Not supported

- **TLS 1.2.** Both sides have been run with `zig_tls` alone, which speaks TLS 1.3 only, so the
  cipher rules of RFC 9113 §9.2.2 do not come up and are not checked.
- **Connecting.** The caller resolves the name, connects, does the TLS handshake and checks that
  ALPN chose "h2"; `examples/tls/h2_client.zig` is all of it.
- The HTTP/1.1 `Upgrade: h2c` way in. Plain TCP works with prior knowledge.
- Server push: a client switches it off, a server cannot send it.
- Priorities: RFC 7540's are read and ignored, RFC 9218's are ignored.
- Extended CONNECT (RFC 8441, WebSocket) and tunnels in the drivers. `Connection` accepts a
  plain CONNECT.
- Changing our own SETTINGS after the start.
- Timeouts. A peer that goes quiet holds `serve` until the reader fails; set them on the socket.
  The TLS examples do; the plain ones have none.
- Handlers that run at the same time, or see a request before all of it has arrived, in
  `Server`. `Connection` has no such limit.
- Content coding, cookies, redirects, retries, connection pools.

## Tests from outside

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
122 mutations, all caught ([MUTATIONS.md](MUTATIONS.md)).

`zig build soak -Doptimize=ReleaseSafe -- 45 99` ran 34,194,000 mutated conversations without a
panic or a broken bound. Zig's coverage-guided fuzzer has two targets here:
`zig build test-unit -Doptimize=ReleaseSafe --fuzz=600K` (header blocks) and the same with
`test-property` (whole conversations). It needs a release mode: Debug has no coverage data on
x86_64. 611,592 and 600,258 runs found no failure, and few new paths: the coverage hardly grew.
