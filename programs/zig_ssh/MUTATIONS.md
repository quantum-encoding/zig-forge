# Mutations

Each row breaks one check in the source; `red` means that the named tests then fail. Made by `tools/mutate.py` from `tools/mutations.json`, whose entries have the exact edits.

| File | Broken | Tests | Result |
|---|---|---|---|
| `src/wire.zig` | mpint keeps leading zeros | anchors | red |
| `src/wire.zig` | mpint without the sign byte | anchors | red |
| `src/wire.zig` | empty names in a name-list | anchors | red |
| `src/wire.zig` | name-list may end in a comma | anchors | red |
| `src/wire.zig` | control characters in names | anchors | red |
| `src/wire.zig` | trailing bytes accepted | hostile | red |
| `src/cipher.zig` | chacha20 payload starts at block 0 | anchors | red |
| `src/cipher.zig` | chacha20 keys swapped | anchors | red |
| `src/cipher.zig` | sequence number little-endian | anchors | red |
| `src/cipher.zig` | chacha20 tag not checked | anchors, transport | red |
| `src/cipher.zig` | GCM tag not checked | transport | red |
| `src/cipher.zig` | GCM nonce does not advance | recordings | red |
| `src/cipher.zig` | GCM counter in the wrong bytes | recordings | red |
| `src/kex.zig` | hybrid secrets in the wrong order | recordings | red |
| `src/kex.zig` | hybrid secret as an mpint | recordings | red |
| `src/kex.zig` | point of small order accepted | anchors | red |
| `src/kex.zig` | client value of the wrong length | hostile | red |
| `src/kex.zig` | exchange hash leaves out a KEXINIT | recordings | red |
| `src/kex.zig` | second key block without the first | recordings | red |
| `src/kex.zig` | key letter ignored | recordings | red |
| `src/keys.zig` | signature not checked | recordings, hostile | red |
| `src/transport.zig` | strict: messages of other layers in the exchange | hostile | red |
| `src/transport.zig` | strict: something before KEXINIT | hostile | red |
| `src/transport.zig` | strict: send sequence not reset | recordings, transport | red |
| `src/transport.zig` | strict: receive sequence not reset | recordings, transport | red |
| `src/transport.zig` | strict: our own names count for the peer's | hostile | red |
| `src/transport.zig` | chacha20 without strict key exchange | hostile | red |
| `src/transport.zig` | wrong guess not skipped | hostile | red |
| `src/transport.zig` | right guess skipped | hostile | red |
| `src/transport.zig` | compression not negotiated | hostile | red |
| `src/transport.zig` | host key algorithm not negotiated | hostile | red |
| `src/transport.zig` | server's order decides | transport | red |
| `src/transport.zig` | NEWKEYS at any time | hostile | red |
| `src/transport.zig` | KEXINIT twice | hostile | red |
| `src/transport.zig` | keys renewed before there is a user | hostile, transport | red |
| `src/transport.zig` | upper layers during the exchange | hostile | red |
| `src/transport.zig` | EXT_INFO at any time | hostile | red |
| `src/transport.zig` | host key may change | hostile | red |
| `src/transport.zig` | host key signature not looked at | recordings, hostile | red |
| `src/transport.zig` | no wait for the word on the host key | transport | red |
| `src/transport.zig` | no limit on a packet's length | hostile | red |
| `src/transport.zig` | length not in whole blocks | hostile | red |
| `src/transport.zig` | padding too short | hostile | red |
| `src/transport.zig` | padding longer than the packet | hostile | red |
| `src/transport.zig` | no limit on output | hostile | red |
| `src/transport.zig` | no limit on packets under one key | hostile | red |
| `src/transport.zig` | keys not renewed by bytes | transport | red |
| `src/transport.zig` | keys not renewed by packets | transport | red |
| `src/transport.zig` | messages do not wait for new keys | transport | red |
| `src/transport.zig` | a session id for each exchange | transport | red |
| `src/transport.zig` | a client may say 1.99 | hostile | red |
| `src/transport.zig` | control characters in the version | hostile | red |
| `src/transport.zig` | no limit on lines before the version | hostile | red |
| `src/transport.zig` | no limit on the length of a line | hostile | red |
