# zig_socket

A thin layer over TCP sockets for Linux, macOS and BSD, together with the WebSocket client of
[zig_websocket](../zig_websocket) in one import. For WebSocket alone use zig_websocket itself.

```zig
const socket = @import("zig-socket");

const fd = try socket.createTcpSocket();
defer socket.close(fd);
try socket.setRecvTimeout(fd, 5000); // milliseconds
try socket.connectFromString(fd, "127.0.0.1", 8080);

const sent = try socket.send(fd, "hello\n");
var buf: [4096]u8 = undefined;
const n = try socket.recv(fd, &buf);
```

`send` and `recv` may handle fewer bytes than you gave: look at the number they return.

The module is `zig-socket`, root `src/lib.zig`; its build needs `../zig_websocket` next to it. There are also
`connect` with four numbers, `setNoDelay`, `setNonblocking`, `createTcpSocketNonblock` and `recvNonblock`, and the
WebSocket names `Client`, `Frame`, `Handshake` and `Connection`.

## Limits

- IPv4 addresses only, no host names. No server side: there is no `listen` or `accept`.
- The TCP part has no encryption. The WebSocket client can use `wss://`.

```sh
zig build test
zig build demo -- tcp
zig build bench
```

## License

MIT, see [LICENSE](LICENSE). Copyright (c) 2026 QUANTUM ENCODING LTD, info@quantumencoding.io
