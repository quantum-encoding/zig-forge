# zig_reverse_proxy

An HTTP/1.1 reverse proxy, as a library (`ProxyServer`) and a program (`edge-proxy`): it reads each request whole, checks it, and writes it anew for a backend chosen by path, host, method and headers.

```sh
zig build -Doptimize=ReleaseSafe
zig-out/bin/edge-proxy -c proxy.json     # -p PORT, -b ADDRESS
```

```json
{
  "listen": { "addr": "0.0.0.0", "port": 8080 },
  "backends": { "api": [{ "host": "10.0.0.1", "port": 8001, "weight": 100 }] },
  "routes": [{ "path": "/api/", "backend": "api" }]
}
```

As a library: the example at the top of `src/lib.zig`. The module is `proxy`, and needs libc. Routes with hosts, methods, headers, fixed answers or redirects are for the library only.

## What a backend gets

- One request line, one `Host`, and one `Content-Length` or none. Never chunks, and never the client's own bytes for any of these.
- `X-Forwarded-For`, `-Host`, `-Proto` and `Via` from the proxy. Those of the client are dropped, as are `X-Real-IP` and its like, names with `_` in them, headers for one connection only, and all that `Connection` names.
- The path as the client wrote it. Routes are compared with the path decoded, without empty segments. One with `.` or `..` in it, escaped once or more, gets 400.

Requests that two readers could read differently get 400: two lengths, a length and chunks, chunks under HTTP/1.0, blanks before a colon, folded lines, bare CR or LF, other codings than `chunked`.

## Limits

| | |
|---|---|
| Clients at once | 512, and 128 from one address. Each has a thread |
| For a request, and again for its answer | 30 s |
| Headers | 64 KiB, 100 lines |
| Body, either way | 16 MiB, held whole |
| All that is held at once | 512 MiB, then 503 |
| Connections to one backend | 100, then 503 |

All but the 100 lines can be set in `ProxyConfig` and `BackendConfig`.

A backend that can't be reached three times in a row gets no requests for 10 s. No request is sent twice: what fails gets 502, 503 or 504.

## What it doesn't do

TLS on either side, HTTP/2, WebSocket and other upgrades, streaming, more than one request per client connection, IPv6, names of backends (addresses only), health checks of its own.

## Tests

```sh
zig build test
zig build tools                                   # proxy-fuzz
python3 tools/smuggle.py zig-out/bin/edge-proxy   # and h11_partner.py, live.py
```

`AUDIT.md` has what was checked, and what wasn't. `MUTATIONS.md` has what the tests notice.
