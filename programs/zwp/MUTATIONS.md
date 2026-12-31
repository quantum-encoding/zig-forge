# Mutation tests

Each mutation breaks one rule in the source, runs the whole suite (`zig build test`), and
records which tests turned red; the file is restored after each run. A mutation that does
not compile counts as a failure of the tool, not as caught. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig      # from programs/zwp, clean tree
```

Recorded 16 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 40 mutations, 40 red, none
survived. Every decoder rule, every session rule, the codec layout and the fake transport's
semantics each have at least one.

Two mutants were replaced while writing the list, and why:

- "the encoder aligns u64 fields to 4" was an equivalent mutant: every `u64` in the
  protocol already falls on an 8-byte offset, so no output changes. It became
  `codec-string-pad` (strings padded to 4), which does change the bytes.
- Five snippets first left a parameter or local unused and did not compile; each now keeps
  the name alive with `_ = x;` so the mutant compiles and the suite decides.

Tests first: the suite was written against stubs (types complete, every behaviour
returning a wrong answer) and run before any implementation. 59 of 62 tests were red. The
three green ones were the empty root `test {}`, the opcode-range test (the opcode table is a
declaration, not a behaviour), and the too-short test, which the stub's `error.TooShort`
satisfied by coincidence; `frame-too-short` below shows it red against a real defect.

`launch-in-v4` was added and `opcode-unknown` changed on 31 Dec 2026; both were run: red.
`describe-in-v5` was added that day, and all 49 were run again: red.

| mutation | file | result | tests red |
|---|---|---|---|
| `frame-too-short`: a datagram shorter than the header is read anyway | `src/codec.zig` | red | 2: reject: datagram shorter than a header; property: the decoders never crash on random bytes or mutated messages (120000 datagrams) |
| `frame-length`: the header length is not compared with the datagram | `src/codec.zig` | red | 2: reject: header length disagrees with the datagram; end to end: a lying sender's fd count, length or descriptors are refused |
| `frame-unaligned`: a length that is not a multiple of 8 is accepted | `src/codec.zig` | red | 1: reject: length not a multiple of 8 |
| `frame-max`: no maximum message size | `src/codec.zig` | red | 1: reject: length over the maximum message size |
| `fd-count`: fd_count is not compared with the descriptors received | `src/codec.zig` | red | 3: reject: fd count disagrees with the descriptors received; codec errors surface through the session; end to end: a lying sender's fd count, length or descriptors are refused |
| `fd-arity`: a request may carry descriptors its opcode does not take | `src/codec.zig` | red | 2: reject: fd count that is not the opcode's; property: the decoders never crash on random bytes or mutated messages (120000 datagrams) |
| `opcode-unknown`: an unknown opcode decodes as commit | `src/protocol.zig` | red | 2: reject: unknown opcode, and an event opcode sent as a request; opcode ranges do not overlap and round-trip through requestOp/eventOp |
| `payload-trailing`: bytes after the last field are ignored | `src/wire.zig` | red | 1: reject: payload longer or shorter than the message's fields |
| `payload-padding`: non-zero padding is accepted | `src/wire.zig` | red | 1: reject: non-zero padding after a string or at the end |
| `codec-string-pad`: the encoder pads strings to 4 bytes, not 8 | `src/wire.zig` | red | 2: property: every event round-trips through encode and decode (20000 random, every opcode); property: every request round-trips through encode and decode (20000 random, every opcode) |
| `codec-field-order`: buffer_create's width and height are swapped by the encoder | `src/codec.zig` | red | 4: reject: stride below width * 4 or not a multiple of 4; offset not a multiple of 4; wire: buffer_create puts the u64 offset at an 8-aligned position and counts its fd; property: every request round-trips through encode and decode (20000 random, every opcode); property: the decoders never crash on random bytes or mutated messages (120000 datagrams) |
| `enum-range`: a key/button state or axis out of range is accepted | `src/codec.zig` | red | 1: reject: values outside their enumerations |
| `flags-reserved`: reserved flag bits are accepted | `src/codec.zig` | red | 2: reject: values outside their enumerations; property: the decoders never crash on random bytes or mutated messages (120000 datagrams) |
| `utf8`: invalid UTF-8 is accepted | `src/validate.zig` | red | 3: reject: client name empty, too long, with a control character, or not UTF-8; title: invalid UTF-8 is refused; property: the decoders never crash on random bytes or mutated messages (120000 datagrams) |
| `title-length`: titles over 256 bytes are encodable | `src/validate.zig` | red | 1: title: at most 256 bytes |
| `title-strip`: control characters are kept in titles | `src/validate.zig` | red | 1: title: C0, DEL and C1 controls are stripped; other text is kept |
| `title-c1`: C1 controls (U+0080..U+009F) are not controls | `src/validate.zig` | red | 1: title: C0, DEL and C1 controls are stripped; other text is kept |
| `mime-slash`: a MIME type without '/' is accepted | `src/validate.zig` | red | 1: reject: MIME type without a slash, with a space, empty or too long |
| `rect-negative`: negative damage sizes are accepted | `src/validate.zig` | red | 1: reject: damage rectangle with a negative size or an edge past i32 |
| `rect-overflow`: x + width may pass i32 | `src/validate.zig` | red | 1: reject: damage rectangle with a negative size or an edge past i32 |
| `damage-count`: the damage rectangle cap is 1 higher | `src/codec.zig` | red | 1: reject: more damage rectangles than allowed |
| `buffer-stride`: a stride below width * 4 is accepted | `src/validate.zig` | red | 2: buffer layout: offset + stride * height must fit the memfd, in overflow-checked arithmetic; reject: stride below width * 4 or not a multiple of 4; offset not a multiple of 4 |
| `buffer-zero`: a zero width or height is accepted | `src/validate.zig` | red | 1: reject: zero or oversized buffer dimensions |
| `buffer-u32-size`: stride * height computed in wrapping u32 | `src/validate.zig` | red | 1: buffer layout: offset + stride * height must fit the memfd, in overflow-checked arithmetic |
| `buffer-offset-wrap`: offset + size wraps in u64 | `src/validate.zig` | red | 1: buffer layout: offset + stride * height must fit the memfd, in overflow-checked arithmetic |
| `buffer-bounds`: the buffer may end one byte past the memfd | `src/validate.zig` | red | 2: buffer layout: offset + stride * height must fit the memfd, in overflow-checked arithmetic; end to end: handshake, a window, a buffer with its memfd, a frame |
| `hello-first`: requests are accepted before hello | `src/session.zig` | red | 1: handshake: nothing before hello |
| `hello-version-min`: a client below the minimum version is accepted | `src/session.zig` | red | 1: handshake: versions are negotiated, never assumed |
| `hello-version-assumed`: the client's version is taken, not negotiated | `src/session.zig` | red | 1: handshake: versions are negotiated, never assumed |
| `owner`: a message for an object the client does not own is accepted | `src/session.zig` | red | 6: a refused request leaves the object table unchanged; client: sent() refuses what the server would refuse; destroy: the id is gone afterwards and may be reused; hello must target the connection; and 2 more |
| `owner-kind`: a message for an object of the wrong kind is accepted | `src/session.zig` | red | 1: ownership: an object of the wrong kind for the message |
| `owner-buffer-arg`: attach and set_cursor accept a window as the buffer | `src/session.zig` | red | 1: ownership: object arguments of attach and set_cursor |
| `destroy-noop`: destroying an object leaves it owned | `src/session.zig` | red | 3: client: events for its own objects, of the right kind; destroyed ones are stale; destroy: the id is gone afterwards and may be reused; limits: windows and buffers per client |
| `client-stale`: a late event for a destroyed object is an error | `src/session.zig` | red | 1: client: events for its own objects, of the right kind; destroyed ones are stale |
| `id-range`: new ids in the server's range are accepted | `src/objects.zig` | red | 1: new ids: fresh, non-zero, and in the client's range |
| `id-in-use`: a new id already in use is accepted | `src/objects.zig` | red | 2: client: sent() refuses what the server would refuse; new ids: fresh, non-zero, and in the client's range |
| `limits`: the per-client window and buffer limits are not enforced | `src/objects.zig` | red | 2: a refused request leaves the object table unchanged; limits: windows and buffers per client |
| `send-arity`: sendRequest sends whatever descriptors it is given | `src/transport.zig` | red | 1: sendRequest refuses descriptors that do not match the message, and sends nothing |
| `fake-trunc-flag`: the fake never reports MSG_TRUNC | `src/transport.zig` | red | 1: fake transport: a short buffer truncates one datagram (MSG_TRUNC), the next is whole |
| `fake-fault-sticky`: a fault applies to every later datagram | `src/transport.zig` | red | 1: end to end: a lying sender's fd count, length or descriptors are refused |
| `version-request`: a version 1 connection may send version 2's requests | `src/session.zig` | red | 1: versions: a version 1 connection has no close or ack_close |
| `version-event`: a version 1 client accepts version 2's events | `src/session.zig` | red | 1: versions: a version 1 connection has no close or ack_close |
| `panel-in-v2`: an older connection may send the panel's requests | `src/protocol.zig` | red | 1: versions: a version 2 connection has no panel messages |
| `panel-events-in-v2`: an older client takes the panel's events | `src/protocol.zig` | red | 1: versions: a version 2 connection has no panel messages |
| `launch-in-v3`: a version 3 connection may send version 4's request | `src/protocol.zig` | red | 1: versions: launching and the menu's key are version 4's |
| `menu-in-v3`: a version 3 client takes version 4's event | `src/protocol.zig` | red | 1: versions: launching and the menu's key are version 4's |
| `panel-low`: a panel may be lower than its reserve | `src/validate.zig` | red | 1: panel: a dock names a window, the rest the connection, and the sizes are checked |
| `launch-in-v4`: a version 4 connection may send version 5's request | `src/protocol.zig` | red | 1: versions: a client that is not the panel names what it started from version 5 on |
| `describe-in-v5`: a version 5 client takes version 6's event | `src/protocol.zig` | red | 1: versions: describe is version 6's, and to a window |

The two `version-` rows were added and run on 23 Dec 2026, the three `panel-` rows on 24 Dec.
