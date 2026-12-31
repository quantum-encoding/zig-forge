# jesternet-server

The server of Jesternet, in Zig. **It is unfinished and not for use yet.** It answers
`GET /api/notifications/recent` and `POST /api/notifications/seen`; most other paths answer `501`.

Nothing in the program issues tokens yet. Without one in its log, every request that needs a login gets `401`. Git over
HTTP, pull requests, the stream of events and the differences between commits are not there.

## Use

```sh
zig build
zig-out/bin/jesternet-server --help
zig-out/bin/jesternet-server --host 127.0.0.1 --port 8080 --data-dir ./data
```

## Limits

| | |
|---|---|
| Connections at once | 64 (`--workers`), further ones are closed |
| For a request head | 10 s, 8 KiB |
| From there to the end of the answer | 30 s. `std` has no time limits, so `src/server.zig` ends what is late |
| Requests on a connection | 100. After a body that no handler read, and with HTTP/1.0, it is closed |
| Bodies | With `Content-Length` only. Chunks get 411: the parser for them in `std` is not strict enough. Pushes with git will need another |

No limit by address: behind a proxy all clients have one.

## More

- [How it is built](docs/DESIGN.md), and its log
- [Installing it as a service](deploy/README.md)
- `zig build test` runs the tests. What was checked: [AUDIT.md](AUDIT.md)
