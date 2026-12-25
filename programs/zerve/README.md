# zerve

`zerve` is an HTTP/1.1 server core for Zig: it reads requests, calls one handler function and
writes its response, over plain TCP or TLS 1.3. Non-blocking sockets, one readiness event loop
per worker, and a per-connection state machine.

It serves no files, has no routing, and does not speak HTTP/2. Audited: [AUDIT.md](AUDIT.md).

This is the design the thread-per-connection `std.http.Server` model (used by the
`zig_ai_server` gateway) structurally can't match: no thread-per-connection, no
accept lock, no per-request heap allocation at steady state.

## Concurrency model

```
                       :8080 (SO_REUSEPORT)
        ┌──────────────────┼──────────────────┐
   worker 0           worker 1            worker N-1
   own listener       own listener        own listener
   own event loop     own event loop      own event loop
   conn freelist      conn freelist       conn freelist
```

- **SO_REUSEPORT multi-worker.** Each worker thread opens its *own* listening
  socket on the same `addr:port`. The kernel load-balances incoming connections
  across the workers — no shared accept lock, no thundering herd, near-linear
  scaling across cores (the nginx/Zap design).
- **One event loop per worker.** A readiness reactor (kqueue on macOS/BSD,
  epoll on Linux) watches the listener and every live connection. Read filters are
  level-triggered and persistent; write filters are one-shot and only armed when
  a socket write returns `EAGAIN`, so idle keep-alive connections burn zero
  wakeups.
- **Per-connection state machine.** Each connection is `read → parse → handle →
  write → keep-alive`, fully non-blocking. Partial reads/writes resume on the
  next readiness event.
- **Zero-alloc steady state.** Connection structs (with inline 16 KiB read/write
  buffers) come from a per-worker freelist, so serving an established connection
  does no heap allocation. The HTTP parser returns slices into the read buffer.

## Features

- HTTP/1.1 request line + header parsing, `Content-Length` bodies
- Keep-alive (1.1 default) and `Connection: close`, request **pipelining**
- `TCP_NODELAY`, configurable backlog and worker count
- Allocation-free response builder
- `Expect: 100-continue`, `HEAD`, half-closed clients, absolute-form targets
- **Strict framing:** a request that RFC 9112 does not allow is answered `400` and the
  connection closed, never repaired: more than one `Content-Length` or one that is not plain
  digits, a blank before a colon, a folded line, a stray CR, LF or NUL, a missing or second
  `Host`. `Transfer-Encoding` is not supported: `411` for chunked, `501` for another coding,
  `400` beside a `Content-Length`
- **Bounded:** a request head larger than the read buffer gets a `431`, a body that can't
  fit gets a `413`, each step of a connection has one `idle_timeout_ms` in all, and
  `max_connections` bounds the per-worker connection pool. Out of descriptors, a worker
  stops accepting for 100 ms at a time
- Response-header-injection guard on `Response.content_type`

- **HTTPS** (TLS 1.3 only) through the in-tree `zig_tls`: set `Config.tls`

## HTTPS

```zig
const tls = zerve.tls;
const credentials = [_]tls.Credential{try .fromPem(gpa, chain_pem, key_pem)};
const tls_config: tls.Config = .{
    .entropy = tls.system.entropy,
    .clock = tls.system.clock,
    .credentials = &credentials, // several: chosen by SNI
    .alpn = &.{"http/1.1"},
};
var server = zerve.Server.init(.{ .port = 8443, .tls = &tls_config }, handle);
```

The listener is then HTTPS and nothing else: a client that speaks plain HTTP or TLS 1.2 gets
an alert. Certificates are Ed25519 or ECDSA P-256; `../zig_tls/README.md` has the full scope
and what it does not support. TLS adds
about 17 KiB per connection, allocated when it is accepted. Handlers cannot yet see whether a
request came over TLS. The bench binary takes `--cert chain.pem --key key.pem`.

### Replacing certificates while serving

Set `Config.live_tls` instead of `tls`:

```zig
var live: zerve.LiveTls = try .init(gpa, tls_config); // its credentials are ignored
var files: zerve.TlsFiles = .{ .live = &live, .io = io, .chain_path = "site.pem", .key_path = "site.pem" };
_ = try files.poll(); // again every second or so, from any one thread
var server = zerve.Server.init(.{ .port = 8443, .live_tls = &live }, handle);
```

`files.poll()` loads the files when they have changed; after an error the old certificate stays.
`live.replace(arena, credentials)` takes credentials from anywhere else. Open connections go on
with the certificate they began with, whose key is wiped when the last of them closes; new
connections get the new one. Until there is a certificate, clients get an alert.

`../zig_acme` gets and renews certificates for such a server.

## Limits & configuration

`Config` (all fields optional):

| Field | Default | Meaning |
|---|---|---|
| `host` / `port` | `0.0.0.0:8080` | Bind address, a dotted IPv4 address. `run` returns an error for anything else, and when it cannot listen. |
| `workers` | `0` (= CPU count) | SO_REUSEPORT worker threads. |
| `backlog` | `1024` | `listen()` backlog per worker. |
| `idle_timeout_ms` | `30000` | The longest a connection may take for any one of: the TLS handshake and the wait for a first request, the wait for a next one, one request arriving, one response leaving. Progress does not extend it. `0` disables the limit. Monotonic clock. |
| `tls` | `null` | Serve HTTPS with this `zig_tls` configuration. |
| `live_tls` | `null` | Serve HTTPS with certificates that can be replaced; goes before `tls`. |
| `max_connections` | `4096` | Per-worker live-connection ceiling, about 33 KiB each; `0` is unlimited. At the cap, new accepts are drained and closed immediately instead of growing the pool. |

**Hard size ceiling.** The request **head and body share a fixed 16 KiB
per-connection buffer.** A header block that exceeds it is answered with `431
Request Header Fields Too Large`; a declared body that would overflow it is
answered with `413 Content Too Large`. Both then close the connection. This is
a deliberate zero-allocation trade-off — for large uploads, terminate/spool at
a proxy in front of zerve.

## Layout

| File | Role |
|---|---|
| `src/reactor.zig` | Readiness event loop. kqueue on macOS/BSD, epoll on Linux, behind one interface. |
| `src/http.zig` | Allocation-free HTTP/1.1 request parser + response builder (with tests). |
| `src/server.zig` | Server core: SO_REUSEPORT workers, accept loop, connection state machine, freelist pool. |
| `src/live_tls.zig` | Certificates that can be replaced while serving (`LiveTls`, `TlsFiles`). |
| `src/lib.zig` | Public module surface (`Server`, `Config`, `Handler`, `Request`, `Response`). |
| `src/main.zig` | Benchmark binary serving `GET /api/devices`. |

## Use as a library

```zig
const zerve = @import("zerve");

fn handle(req: *const zerve.Request, res: *zerve.Response) void {
    if (req.method == .GET and req.pathEquals("/api/devices")) {
        res.json("[]");
    } else {
        res.notFound();
    }
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    var server = zerve.Server.init(.{ .port = 8080 }, handle);
    try server.run(); // blocks; spawns workers = CPU count
}
```

## Build & run

```sh
zig build              # build the zerve-bench binary
zig build test         # parser, response and loopback tests
zig build run          # serve on 0.0.0.0:8080 (workers = CPU count)
zig build run -- 9000  # override the port
```

Measured 25 Dec 2026 with ab (`-c 50`, 20,000 requests; 5,000 for the last) on a cloud VM with 8
vCPUs (e2-standard-8), ReleaseSafe, client on the same machine, none failed: 77,100 requests/s
over HTTP and 45,300 over HTTPS with `-k`; with a new connection per request 12,600/s over HTTP
and 1,270/s over HTTPS (a P-256 certificate).

Checks against a running server and against Node's parser: `tools/wire_probe.py`,
`tools/diff_node.py`.

## Platform

- **macOS / BSD:** kqueue. The HTTPS listener is compiled for macOS but has only been run on Linux.
- **Linux:** epoll.

## Scope / not yet

- No chunked **request** body decoding (responses use `Content-Length`).
- `CONNECT` is answered `501`. Handlers see the method, target and path, not the header fields.
- The path is not percent-decoded or normalised: a handler that maps it to files must do both.
- Request head **and** body must fit the 16 KiB per-connection buffer; larger
  requests are rejected with `431`/`413` (see *Limits* above), not spooled.
- HTTP/1.1 only.
