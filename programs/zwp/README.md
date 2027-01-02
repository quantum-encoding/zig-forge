# zwp

`zwp` is the zigix window protocol library: the message definitions, an encoder and a
decoder that enforce every validation rule, per-connection session state (handshake,
version negotiation, object ownership and limits), and a transport interface with an
in-memory fake. It is the protocol of GUI_SPEC §3.2 in zigix-os; zcomp and its clients both
use it.

The core is freestanding-safe: no OS calls, no `std.posix`, `std.fs` or libc, allocators
passed in. The codec never touches a socket. zigix supplies the real transport (an AF_UNIX
`SOCK_SEQPACKET` socket with SCM_RIGHTS) behind `Transport`; macOS has no `SOCK_SEQPACKET`
for AF_UNIX, so the tests use `FakePair`.

```sh
zig build test                    # unit, property, fuzz corpus, transport, end-to-end; freestanding check
zig build freestanding            # the core for x86_64-freestanding and aarch64-freestanding
zig build test --fuzz=1M          # Zig's fuzzer (works with Zig 0.17 on macOS; not with 0.16)
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig     # mutation tests (MUTATIONS.md)
```

Builds and passes with Zig 0.16.0 and 0.17.0.

## Wire format

Every datagram is one message (SEQPACKET keeps the boundaries). Little-endian.

| bytes | field |
|---|---|
| 0..4 | `length`: the whole message, header included; a multiple of 8, at most 4096 |
| 4..6 | `opcode` |
| 6..8 | `fd_count`: descriptors sent with this datagram (SCM_RIGHTS) |
| 8..12 | `object_id`: the target; 0 is the connection |
| 12..16 | `serial`: the sender's message counter, echoed in `protocol_error` |

The payload starts at 16. Each integer sits at an offset aligned to its size; a string is a
`u32` byte count, the bytes, then zero padding to the next multiple of 8; a list is a `u32`
count then its items. Every padding byte must be zero, so a valid message has exactly one
encoding (the tests check that decoding and re-encoding gives the same bytes).

## Messages

Requests (client → zcomp), opcodes from `0x0001`:

| opcode | message | target | fds | payload |
|---|---|---|---|---|
| `0x0001` | `hello` | connection | 0 | `protocol_version u32`, `client_name` (1..64 bytes UTF-8, no controls) |
| `0x0002` | `window_create` | connection | 0 | `new_id u32` |
| `0x0003` | `window_destroy` | window | 0 | |
| `0x0004` | `set_title` | window | 0 | `title` (≤ 256 bytes UTF-8; controls stripped on decode) |
| `0x0005` | `set_min_size` | window | 0 | `width u32`, `height u32` (0 = none, ≤ 16384) |
| `0x0006` | `set_max_size` | window | 0 | as `set_min_size` |
| `0x0007` | `buffer_create` | connection | 1 (memfd) | `new_id`, `format` (fourcc `AR24` / `XR24`), `offset u64`, `width`, `height`, `stride` |
| `0x0008` | `buffer_destroy` | buffer | 0 | |
| `0x0009` | `attach` | window | 0 | `buffer u32` (0 = none) |
| `0x000A` | `damage` | window | 0 | up to 64 × `{x, y, width, height}` i32 |
| `0x000B` | `commit` | window | 0 | |
| `0x000C` | `ack_configure` | window | 0 | `serial u32` |
| `0x000D` | `request_raise` | window | 0 | `serial u32` (of the input event behind it) |
| `0x000E` | `clipboard_offer` | connection | 0 | `serial u32`, up to 16 MIME types |
| `0x000F` | `clipboard_request` | connection | 1 (pipe write end) | `serial u32`, `mime` |
| `0x0010` | `set_cursor` | connection | 0 | `buffer u32` (0 = hide), `hot_x i32`, `hot_y i32` |
| `0x0011` | `ack_close` | window | 0 | `serial u32` (version 2) |
| `0x0012` | `panel_dock` | window | 0 | `reserve u32` (1..16384), `height u32` (0 = the output's, else ≥ `reserve`) (version 3, the panel) |
| `0x0013` | `panel_activate` | connection | 0 | `window u32`, `serial u32` (version 3, the panel) |
| `0x0014` | `panel_launch` | connection | 0 | `pid u32`, `serial u32` (version 4, the panel) |
| `0x0015` | `launch` | connection | 0 | `pid u32`, `serial u32` (version 5) |
| `0x0016` | `panel_shape` | window | 0 | `x u32`, `y u32`, `width u32`, `height u32`, each at most 16384 (version 7, the panel) |
| `0x0017` | `close_state` | window | 0 | `serial u32`, `state u32` (0 asking, 1 kept) (version 8) |
| `0x0018` | `panel_close_all` | connection | 0 | `serial u32` (version 8, the panel) |
| `0x0019` | `panel_keep` | connection | 0 | (version 8, the panel) |
| `0x001A` | `panel_end_window` | connection | 0 | `window u32`, `serial u32` (version 8, the panel) |

Events (zcomp → client), opcodes from `0x8001`:

| opcode | message | target | fds | payload |
|---|---|---|---|---|
| `0x8001` | `welcome` | connection | 0 | `version`, `scale`, `keymap_name` (1..64 printable ASCII) |
| `0x8002` | `configure` | window | 0 | `serial`, `width`, `height`, `states` (maximized, fullscreen, activated, resizing) |
| `0x8003` | `frame_done` | window | 0 | `timestamp_ns u64` (CLOCK_MONOTONIC) |
| `0x8004` | `buffer_release` | buffer | 0 | |
| `0x8005` | `focus_in` | window | 0 | |
| `0x8006` | `focus_out` | window | 0 | |
| `0x8007` | `key` | window | 0 | `serial`, `keycode` (evdev), `state` (released, pressed, repeated), `keysym`, `modifiers`, `utf8` (≤ 16 bytes) |
| `0x8008` | `pointer_enter` | window | 0 | `serial`, `x`, `y` (24.8 fixed) |
| `0x8009` | `pointer_leave` | window | 0 | `serial` |
| `0x800A` | `pointer_motion` | window | 0 | `x`, `y` (24.8 fixed) |
| `0x800B` | `pointer_button` | window | 0 | `serial`, `button` (evdev), `state` |
| `0x800C` | `pointer_axis` | window | 0 | `axis` (vertical, horizontal), `value` (24.8 fixed) |
| `0x800D` | `clipboard_send` | connection | 1 (pipe write end) | `mime` |
| `0x800E` | `selection` | connection | 0 | up to 16 MIME types on offer |
| `0x800F` | `protocol_error` | connection | 0 | `code`, `object_id`, `message_serial` |
| `0x8010` | `close` | window | 0 | `serial` (version 2) |
| `0x8011` | `panel_window` | connection | 0 | `window`, `flags` (focused; minimised from version 7 on), `title` (version 3, the panel) |
| `0x8012` | `panel_window_gone` | connection | 0 | `window` (version 3, the panel) |
| `0x8013` | `panel_menu` | connection | 0 | `serial` (version 4, the panel) |
| `0x8014` | `describe` | window | 1 (memory) | (version 6) |
| `0x8015` | `theme` | connection | 0 | `name` (1..64 printable ASCII) (version 7) |
| `0x8016` | `panel_program` | connection | 0 | `window`, `name` (as `client_name`) (version 7, the panel) |
| `0x8017` | `panel_closing` | connection | 0 | `window u32`, `state u32` (0 closed, 1 asking, 2 silent, 3 kept) (version 8, the panel) |

A MIME type is 1..127 bytes of printable ASCII without spaces, quotes or backslashes, with a
`/`. Reserved flag bits and out-of-range enumerations are refused.

## What is refused

`codec.decodeRequest` and `codec.decodeEvent` refuse, in this order: a datagram shorter
than the header; a `length` that is not the datagram's, not a multiple of 8, or over 4096;
an `fd_count` that is not the number of descriptors received, or not the opcode's; an
unknown opcode (an event opcode is unknown to the request decoder and the other way round);
a payload shorter or longer than its fields; non-zero padding; and every field rule (string
lengths and characters, list caps, damage rectangles with a negative size or an edge past
`i32`, buffer dimensions, stride and offset, enumerations).

`ServerSession.receive` adds the session rules: `hello` first and only once; the version is
the lower of the client's and `version_max`, and a client below `version_min` is refused;
the target `object_id` is the client's and of the kind the opcode acts on; buffer arguments
(`attach`, `set_cursor`) are 0 or the client's buffers; a new id is non-zero, below
`0x8000_0000` and unused; windows and buffers per client stay within `Limits`. A request
that passes is applied (creates and destroys); a refused one changes nothing.

`validateBufferLayout(buffer, memfd_size)` checks `offset + stride * height <= memfd_size`
in overflow-checked 64-bit arithmetic. Only the transport adapter knows the memfd's size
(after it has confirmed `F_SEAL_SHRINK`), so zcomp calls it after decoding `buffer_create`.

Every refusal is a `ProtocolError`; `errors.code(err)` gives the `protocol_error` code. The
caller ends that client's connection and nothing else (the end-to-end test shows two
clients, one refused, the other carrying on).

On the client side, `ClientSession` checks that `welcome` comes first with a version this
library speaks, and that events name the client's objects with the right kind. An event for
a window or buffer the client has already destroyed is returned with `stale = true` (it
crossed the destroy in flight) rather than as an error.

## Transport

`Transport` is a vtable: `send(bytes, fds)` sends one datagram with its descriptors;
`recv(buf, fds)` receives one, reporting `truncated` (MSG_TRUNC) and `fds_truncated`
(MSG_CTRUNC, the excess closed). `sendRequest` and `sendEvent` encode and refuse
descriptors that do not match the message. `FakePair` is two connected in-memory ends with
those semantics, plus one-shot faults (truncate the next datagram, drop or add a
descriptor) and hang-up.

## Tests

| kind | what |
|---|---|
| unit | wire vectors byte by byte (commit, hello, buffer_create, damage, key); one test per decoder and session rule showing the refusal; title sanitising; layout arithmetic |
| property | 20,000 random requests and 20,000 random events (every opcode) round-trip and re-encode to identical bytes; 5,000 of each stay within the size and alignment rules; 120,000 random and mutated datagrams through every decoder and both sessions never crash, and whatever is accepted re-encodes to the same message |
| fuzz | `std.testing.fuzz` over a short conversation fed to every decoder and both sessions, with a corpus of real messages (the corpus runs in every `zig build test`) |
| transport, end to end | message boundaries, truncation, descriptor overflow, hang-up, lying senders, a full window-buffer-frame exchange, one client refused while another continues |
| mutation | `tools/mutate.py`; every mutation turns at least one test red (MUTATIONS.md) |

## Beyond the text of GUI_SPEC §3.2

These are choices the spec leaves open, recorded here and in zigix-os's GUI_SPEC notes:

- `buffer_destroy` (request): the spec lists `buffer_create` but no way to free a buffer.
- `request_raise {serial}`: the spec says a client "may ask to be raised"; this is that
  request, with the serial of the input event that justifies it.
- `selection {mime_types}` (event): how a client learns what the clipboard owner offers.
- `clipboard_request` carries the requester's pipe write end, and `clipboard_send` is the
  event that forwards it to the owner; the spec names both but not their direction.
- `protocol_error {code, object_id, message_serial}` (event): sent before disconnecting.
- `close {serial}` (event) and `ack_close {serial}` (request), version 2: the user asked for a
  window to close, and the client has the message. The client closes, saves or asks as it likes;
  what the compositor does about one that never answers is its own rule (`programs/zcomp`). A
  version 1 connection has neither: there each is an unknown opcode.
- The panel's messages, version 3: a panel docks its window along the bottom edge, learns which
  windows there are, and brings one forward. The numbers in `panel_window` are the server's and
  name nothing anywhere else. Which connection is the panel is not asked for on the wire: the
  compositor is given it (`programs/zcomp`), and refuses these requests from any other.
- Version 4: `panel_launch {pid, serial}` says that the panel started that process for its user,
  whose first window may then take the keyboard. A program cannot present it: it names a process,
  and which process a connection is from is the kernel's word. `panel_menu {serial}` is the key for
  the panel's menu.
- Version 5: `launch {pid, serial}` is the same for a child of the client in use, as a terminal
  opened from a file browser. When it counts is the server's rule (`programs/zcomp`).
- Version 6: `describe` (event) asks a window what it shows, for a screen reader or a test. The
  client writes roles, names and places into the memory that comes with it (`programs/zui`,
  `describe.zig`), and answers with nothing on the wire. Only the process that runs the server
  can start it; there is no request for it.
- Version 7: `theme {name}` (event) says how the desktop looks, after `welcome` and whenever the user
  chooses another, so that one process reads the setting and every program follows. It is a name and
  no list of colours: the toolkit has those, and a program that draws by itself may read it its own way.
  `panel_program {window, name}` says what the client of a window calls itself, for an icon.
  `panel_shape {x, y, width, height}` says where there is something in the panel's window, for a bar that
  does not reach from edge to edge: beside it nothing is drawn, and clicks go to the windows below.
- Version 8: `close_state {serial, state}` says what came of a `close`: the user has a question to answer first,
  or was asked and keeps the window. A window that closes says nothing. With it the panel can ask for all windows
  before a session ends: `panel_close_all {serial}`, and `panel_closing {window, state}` says how it goes on, until
  none is left or one is kept. `panel_keep` gives it up, and `panel_end_window` ends a window that does not answer.
- The header `serial` is the sender's message counter; the serials the spec puts in
  payloads (`configure`, `key`, clipboard) are separate.
- Formats are DRM fourcc codes: `AR24` (B8G8R8A8 premultiplied) and `XR24` (B8G8R8X8).
- Pointer coordinates and axis values are 24.8 fixed point.
- Titles longer than 256 bytes or not UTF-8 are refused as a protocol error; control
  characters are stripped, not refused.
- Limits on mapped bytes and message rate (§3.2 "Limits") are zcomp's (`programs/zcomp`): the
  library enforces the window and buffer counts. `ErrorCode` carries codes for zcomp's own
  refusals (from `buffer_not_sealed` on) after the library's.
- A `configure` of 0×0 leaves the size to the client: a window's first one is.
