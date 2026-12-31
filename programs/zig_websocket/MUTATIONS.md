# Mutations

Each row breaks one check in the source; `red` means that `zig build test` then fails. Made by `tools/mutate.py` from `tools/mutations.json`, whose entries have the exact edits.

| File | Broken | Result |
|---|---|---|
| `src/websocket.zig` | reserved bits pass | red |
| `src/websocket.zig` | 16-bit length need not be minimal | red |
| `src/websocket.zig` | 64-bit length need not be minimal | red |
| `src/websocket.zig` | top bit of the length passes | red |
| `src/websocket.zig` | fragmented control frame in the parser | red |
| `src/websocket.zig` | mask direction | red |
| `src/websocket.zig` | frames after close | red |
| `src/websocket.zig` | continuation of nothing | red |
| `src/websocket.zig` | new message inside another | red |
| `src/websocket.zig` | no limit on a message | red (does not end) |
| `src/websocket.zig` | limit is per frame | red (does not end) |
| `src/websocket.zig` | messages not checked for UTF-8 | red |
| `src/websocket.zig` | binary messages checked for UTF-8 | red |
| `src/websocket.zig` | message given out before its last frame | red |
| `src/websocket.zig` | message given out twice | red |
| `src/websocket.zig` | 1015 may be sent | red |
| `src/websocket.zig` | codes of applications refused | red |
| `src/websocket.zig` | our close not masked | red |
| `src/websocket.zig` | close with any code sent | red |
| `src/websocket.zig` | close too long sent | red |
| `src/websocket.zig` | pong lost without memory | red |
| `src/websocket.zig` | keys of any form | red |
| `src/websocket.zig` | mask key not turned | red |
| `src/websocket.zig` | GUID of the handshake | red |
| `src/client.zig` | second accept header passes | red |
| `src/client.zig` | accept not checked | red |
| `src/client.zig` | extension nobody asked for | red |
| `src/client.zig` | another upgrade beside ours | red |
| `src/client.zig` | line breaks in the URL | red |
| `src/client.zig` | fragment in the URL | red |
| `src/client.zig` | header not checked before the payload | red |
| `src/client.zig` | no answer to ping | red |
| `src/client.zig` | close not answered | red |
| `src/client.zig` | server not told of an error | red |
| `src/client.zig` | connection kept after an error | red |
| `src/client.zig` | no end to waiting | red (does not end) |
| `src/client.zig` | connect has no time limit | red (does not end) |
