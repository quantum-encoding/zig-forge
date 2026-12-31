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

## Tests and details

`zig build test` runs the tests.

- [How it is tested, and against what](docs/TESTING.md)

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
