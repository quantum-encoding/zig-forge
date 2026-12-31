# zig_websocket

RFC 6455 WebSocket frames, handshake keys and message rules for both ends, and a client for `ws://` and `wss://`, in Zig on `std` alone. It has no server: that brings its own socket and HTTP. [Audit](AUDIT.md), [mutations](MUTATIONS.md).

Module `zig-websocket`, root `src/lib.zig`. Needs the forge's Zig 0.17.0 (`scripts/patch-zig-0.17.sh`); another one is refused at compile time.

## Client

```zig
var client = try websocket.Client.init(allocator);
defer client.deinit();
client.max_message_size = 1 << 20; // default 16 MiB, over all frames of a message
client.timeout_ms = 30_000; // default 0, no limit
try client.connect("wss://example.com/feed");
try client.sendText("hello");
while (try client.receive()) |received| {
    var message = received;
    defer message.deinit();
    if (message.isText()) std.debug.print("{s}\n", .{message.payload});
}
```

`receive` gives whole messages. It answers pings and the server's close itself, and gives that close as the last message. After any error the connection is closed. `timeout_ms` limits `connect`, each send, and the wait for each message; then it is `error.Timeout`. It is 0 unless set, which waits for ever. One thread at a time.

## Server

`tools/echo_server.zig` is a whole one. The parts:

1. Check the key of the request with `Handshake.isKey` and answer with `Handshake.acceptFor`. Browsers send `Origin`: refuse those you don't know, because a WebSocket isn't held back by the same-origin policy.
2. `var conn = Connection.init(allocator, true)`, with `max_message_size` as you need it.
3. For each frame: read 2 bytes, then up to `FrameHeader.length`; `FrameHeader.fromBytes`; `conn.checkHeader` **before** making room for the payload; read it, `applyMask`, `conn.processFrame`.
4. Then look at `conn.close_received`, `conn.getPendingPong()` and `conn.getMessage()`.
5. After an error send `conn.createCloseFrame(closeCodeOf(err), "")` and close the socket.

`Frame.toBytes` writes a frame; a client's are made by `Frame.initMasked`, with a key from the system's random numbers.

## Not there

- permessage-deflate (RFC 7692) and subprotocols. The client asks for neither and refuses a server that answers with one.
- Redirects, and headers of your own in the client's request.
- UTF-8 is checked when a text message is complete, not at the first wrong byte.

## Build

```
zig build            # websocket-demo and websocket-bench
zig build test
zig build tools      # echo server and client, and the fuzzer
tools/autobahn.sh zig-out/bin DIR
```
