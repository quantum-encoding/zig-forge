# Audit, 26 December 2026

By a Claude session that did not write the library, against `d7467cf0`, on Debian 12 (x86_64), with Zig 0.17.0 and the forge's patches. No person has reviewed it.

## Read

All of `websocket.zig`, `client.zig` and `lib.zig`; of `std.http.Client`, what `connect` uses. `main.zig` and `bench.zig` in passing.

## Found and mended

| Where | What |
|---|---|
| `Connection` | No limit on a message in many frames, only on each frame (64 MiB). `max_message_size` now, 16 MiB unless set. |
| `Connection` | Frames were taken without the mask that a client must use, and with one from a server. |
| `Connection` | An empty first fragment was forgotten, messages were given out before their last frame, and data after a close was taken. |
| `FrameHeader` | Reserved bits, lengths that are not the shortest, and lengths with the highest bit were taken. |
| `Connection`, `Client` | Text was not checked for UTF-8. |
| `CloseCode` | 1015 was taken from the wire, 3000 to 4999 were refused. |
| `Client.receive` | Fragments were given out as messages. A ping of 16 MiB was answered with a pong of the same size. The server's close was not answered. After an error the connection stayed open, out of step with the server. |
| `Client.connect` | An extension or subprotocol that nobody asked for was taken, and so were several `Sec-WebSocket-Accept`. A second `connect` leaked. The library wrote to stderr. |
| `zig_socket` | Held a copy of these files with the same faults. It uses these now. |

Shown by the tests in `websocket.zig` and `client.zig`, each with its mutation. The interface differs: `Client` gives whole messages, so `Message.fin` is gone, and `Connection.getReassembledMessage` is `getMessage`.

## Run

| What | How much | Result |
|---|---|---|
| Autobahn's suite to `websocket-echo_server` | 301 cases (all but compression) | 294 OK, 4 non-strict, 3 informational, none failed |
| Autobahn's suite to `websocket-echo_client` | 301 cases | the same |
| `websocket-fuzz`: frames in any order and damaged, `Connection` against a second reading of the RFC | 2,914,698,600 connections, 317,851,422 of them with several messages, 16 processors for 10 minutes | no difference |
| `tools/partner.py`: the Python package websockets 17.4 both ways, with and without an offer of compression, up to 3 MB, whole and in fragments | | works |
| RFC 6455 §1.3 and §5.7 examples | in `zig build test` | pass |
| `tools/mutate.py` | 35 mutations | all red |

The four non-strict cases (6.4.1 to 6.4.4) want wrong UTF-8 refused before the message is complete; it is refused at its end.

`zig-lens --strict` has no gating finding.

## Who uses it

Nobody in this repository but `zig_socket`, whose WebSocket part has no user either.

## Not looked at

- TLS below `wss://`, which is `std.crypto.tls`, and `std.http` beyond what is said above.
- Time limits: there were none. `Client.timeout_ms` came on 31 December 2026, with tests in `client.zig`.
- `zig_socket/src/tcp.zig`, and speed.
