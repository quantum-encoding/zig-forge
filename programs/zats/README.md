# zats

A NATS server for one machine, and a client library, written in Zig, without TLS and with a part of JetStream.

Implements the core [NATS protocol](https://docs.nats.io/reference/reference-protocols/nats-protocol) over TCP: publish/subscribe messaging with subject-based routing, wildcard matching, queue groups, request/reply, authentication, headers (HPUB/HMSG), and a single-node **JetStream** implementation (streams, consumers, persistence).

## Features

- **Full NATS text protocol** — INFO, CONNECT, PUB, SUB, UNSUB, MSG, HPUB, HMSG, PING/PONG, +OK/-ERR
- **Message headers** — NATS/1.0 header frames (HPUB / HMSG)
- **Subject wildcards** — `*` (single token) and `>` (full wildcard)
- **Queue groups** — round-robin delivery across group members
- **Request/reply** — inbox pattern with timeout
- **Backpressure** — who reads too slowly is told `Slow Consumer` and disconnected; limits for each connection and for all together
- **Authentication** — token, or user and password for the whole server (constant-time secret comparison); nothing is done before the login
- **JetStream** — streams, pull + push consumers, dedup, retention, memory or file/WAL storage, and a `$JS.API.*` JSON admin surface
- **Dual subscription model** — callback-based and channel-based (bounded queue)
- **Cross-platform** — macOS and Linux (poll-based I/O)
- **Zero-allocation protocol parsing**

## Building

```bash
zig build           # Build all binaries
zig build test      # Run the test suite
zig build attack -Doptimize=ReleaseSafe   # Build the fuzzer: tools/attack.zig
```

Requires Zig 0.16+ (the code uses Zig 0.16 std APIs — `std.Io.Writer`, `std.json.Stringify`, `std.process.Init`).

## CLI Tools

### zats-server

```bash
zig build run-server -- --port 4222 --name myserver
zig build run-server -- --token s3cret         # with auth
zig build run-server -- --jetstream --store-dir ./data   # JetStream with file storage
```

Options (an unknown one, or one without its value, ends the program):
- `--host ADDRESS` — IPv4 address to listen on (default: 0.0.0.0, every interface)
- `--port PORT` — Listen port (default: 4222)
- `--name NAME` — Server name (default: zats)
- `--token TOKEN` — Require auth token. Other users of the machine can see it in the list of processes
- `--jetstream`, `-js` — Enable JetStream (streams/consumers/persistence)
- `--store-dir DIR` — JetStream file-store directory (memory store if omitted)

### zats-pub

```bash
zig build run-pub -- hello "Hello, World!"
zig build run-pub -- -s 192.168.1.10:4222 events.login "user=alice"
```

### zats-sub

```bash
zig build run-sub -- hello
zig build run-sub -- "events.>"              # wildcard subscribe
zig build run-sub -- -s 192.168.1.10:4222 orders
```

## Library API

Import as a Zig module:

```zig
const zats = @import("zats");
```

### Client

```zig
var client = try zats.NatsClient.init(allocator, .{
    .host = "127.0.0.1",
    .port = 4222,
    .auth_token = "s3cret",  // optional
});
defer client.deinit();
try client.connect();

// Publish
try client.publish("events.login", "alice");

// Subscribe with channel (bounded queue)
const ch = try client.subscribeChannel("events.>", 1024);
while (client.connected) {
    client.wait(100);  // until something comes, 100 ms at most
    try client.poll(); // an error when the connection is over
    while (ch.next()) |msg_val| {
        var msg = msg_val;
        defer msg.deinit();
        // process msg.subject, msg.payload
    }
}

// Subscribe with callback
// The handler owns the message: msg.deinit() frees it.
_ = try client.subscribe("events.login", myHandler);

// Request/reply (5 second timeout)
var reply = try client.request("service.echo", "ping", 5000);
defer reply.deinit();

client.close();
```

### Server

```zig
var server = try zats.NatsServer.init(allocator, .{
    .port = 4222,
    .max_payload = 1024 * 1024,
    .auth_token = "s3cret",
});
defer server.deinit();
try server.listen();
try server.run();  // blocks until server.stop()
```

## Architecture

```
protocol.zig   — NATS wire protocol parser + encoder
connection.zig — Per-client state machine, recv buffer, send queue, backpressure
trie.zig       — Subject trie with wildcard matching (pure data structure)
subject.zig    — What a subject may be, matching and overlap of patterns
hash.zig       — Hash tables keyed with a secret
router.zig     — Subscription lifecycle, queue groups, message routing
server.zig     — Event loop, client management, limits
client.zig     — TCP client, handshake, pub/sub/request
stream.zig, consumer.zig, jetstream.zig, js_api.zig, store/ — JetStream
lib.zig        — Module root, re-exports
```

### Subject Trie

O(k) lookup where k = number of dot-separated tokens. Supports:
- `foo.bar` — exact match
- `foo.*` — matches `foo.bar` but not `foo.bar.baz`
- `foo.>` — matches `foo.bar`, `foo.bar.baz`, etc.

### Limits

Defaults of `ServerConfig` and `JetStreamConfig`; the first five are those of nats-server.

| | |
|---|---|
| Control line | 4096 bytes |
| Payload | 1 MiB |
| Waiting for one connection | 64 MiB, then `Slow Consumer` |
| Time for the login | 2 s |
| PING | every 2 minutes of silence, two may stay unanswered |
| Waiting for all connections | 1 GiB, then the slowest goes |
| Connections | 1024 |
| Memory for subscriptions | 32 MiB for a connection, 512 MiB for all |
| JetStream | 1 GiB of memory, 16 GiB of files, 1000 streams, 10,000 consumers |

## JetStream

Requests: stream create, delete, info, list, names, purge (with a filter), message get and delete;
consumer create, delete, info, list, names; pull (`MSG.NEXT`) and push; `+ACK`, `-NAK`, `+WPI`, `+NXT`, `+TERM`.

What differs from nats-server:

- A pull request does not wait: what there is comes at once, then a status 404 or 408.
- `-NAK` with a delay delivers at once, and `+NXT` only acknowledges.
- Retention is by limits only. Other retention, sources, mirrors, updates, consumers without a name,
  `by_start_time`, `last_per_subject` and `headers_only` are refused.
- The bytes of a stream are those of payloads and headers.
- **After a restart a stream is there again when it is created again under its name**, with the messages of its
  file. Consumers begin anew.
- An answer to a publish says that the message is in the file, not that it is on the disk: that is so within a second.

A log that was cut or damaged is read as far as it can be. A damaged record is skipped; an end that cannot be
read is moved to `stream.wal.damaged-N` beside the log. A file of another format is left as it is, and the stream
is not created.

## Compatibility

`tools/official_client.py` does the same things with nats-py 2.17.0 at this server and at nats-server 2.15.4: core
messages, headers, queue groups, requests, streams, pull and push consumers. The answers are the same except for the
bytes of a stream. Wire-level compatibility is anchored by `src/protocol_anchors.zig`, whose frames are copied
byte-for-byte (including the spec's own HPUB/HMSG header/total byte counts) from the
[published NATS protocol spec](https://docs.nats.io/reference/reference-protocols/nats-protocol).

Not implemented: TLS, clustering, accounts and permissions, user keys (NKEY, JWT).

[AUDIT.md](AUDIT.md) says what was attacked and what stays.

## License

MIT
