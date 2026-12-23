# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the suite and records what turned
red (at most three tests are named). Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig <empty dir>
```

Recorded 23 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 59 mutations, 59 red. A mutant
that does not compile is reported as invalid, never as caught.

The first full run left two survivors, each closed by a stronger test and run again:
- `repeat-leak`: the test released the held key before looking, and the release itself ends the
  repeat. It looks while the key is still down now.
- `gpu-busy`: nothing checked that a busy device is not reported as lost, which would end the
  process. The host-copy property does now.

Seven others did not compile as first written; their rows come from the second run.

| mutation | what breaks | tests that turned red |
|---|---|---|
| `peer-uid` | any uid may connect | access: a connection of any other uid is refused, root's included |
| `peer-root` | root may connect | access: a connection of any other uid is refused, root's included; §3.1: only the session user's uid may connect, root included in the refusal |
| `dir-mode` | the socket directory's mode is not checked | §3.1: the socket directory must be a directory, 0700, and the session user's |
| `dir-owner` | the socket directory may be anyone's | §3.1: the socket directory must be a directory, 0700, and the session user's |
| `dir-symlink` | the socket directory may be a symlink | §3.1: the socket directory must be a directory, 0700, and the session user's |
| `fd-leak` | descriptors of a refused message stay open | buffers: a buffer past the end of its memfd is refused, overflow included; buffers: a memfd without F_SEAL_SHRINK is refused, as is a descriptor that is no memfd; framing: a fd count that disagrees with the descriptors received is refused, none leaked (+5) |
| `error-continues` | a protocol error does not disconnect | clipboard: it goes with its owner; framing: a datagram shorter than the header is refused; framing: a fd count that disagrees with the descriptors received is refused, none leaked (+9) |
| `seal` | F_SEAL_SHRINK is not required | buffers: a memfd without F_SEAL_SHRINK is refused, as is a descriptor that is no memfd |
| `layout` | a buffer is not checked against its memfd's size | buffers: a buffer past the end of its memfd is refused, overflow included |
| `offset-in-page` | a buffer's offset inside its page is ignored | buffers: an offset inside a page and a wide stride read the right pixels |
| `release-early` | buffer_release is sent at attach | buffers: a destroyed buffer stays on screen, mapped and counted, until replaced; buffers: buffer_release comes when zcomp is done reading, not before |
| `release-never` | buffer_release is never sent | buffers: buffer_release comes when zcomp is done reading, not before; goldens: two clients draw, take focus, move and resize, at scales 1 and 2 |
| `release-dead` | a destroyed buffer is released to the client | buffers: a destroyed buffer stays on screen, mapped and counted, until replaced |
| `xrgb-alpha` | XR24's fourth byte is taken as alpha | buffers: an offset inside a page and a wide stride read the right pixels |
| `commit-atomic` | damage takes effect before the commit | damage: a small change repaints and presents only itself, plus the frame before's; frames: nothing pending shows before the commit, and then all of it does |
| `size-mismatch` | a commit need not match the acknowledged size | resize: a commit whose buffer is not the acknowledged size is refused |
| `size-unasked` | a client may change its size unasked | resize: a client cannot change its size without a configure |
| `not-configured` | a buffer may come before the first ack | resize: the first configure leaves the size to the client; no buffer before its ack |
| `ack-serial` | any serial acknowledges | resize: an ack of a serial zcomp did not send, or of one already acknowledged, is refused |
| `configure-flood` | a configure per pointer motion | resize: one configure is outstanding at a time, and the last size asked for wins |
| `anchor` | a resize from the left moves the right edge | resize: configure, ack, and the next commit at that size; the opposite corner stays |
| `min-size` | the client's minimum size is ignored | windows: a resize stays within the client's minimum and maximum size |
| `focus-steal` | a new window takes the focus | clipboard: it goes with its owner; clipboard: the focused client copies and another pastes through a pipe; clipboard: the focused client too needs the serial of a recent key or button of its own (+13) |
| `cover` | a background client's new window goes on top | focus: a new window takes neither the focus nor the top from another client; pointer: a covered window gets nothing through the one above it |
| `raise-any` | any client may raise itself | focus: a client may ask to be raised, and only a recent input event of its own counts |
| `serial-client` | another client's serial counts | clipboard: a background client can neither read nor set it, whatever serial it gives; focus: a client may ask to be raised, and only a recent input event of its own counts |
| `serial-age` | an old serial counts for ever | clipboard: the focused client too needs the serial of a recent key or button of its own; focus: a client may ask to be raised, and only a recent input event of its own counts |
| `serial-hover` | moving the pointer in is a user action | clipboard: the focused client too needs the serial of a recent key or button of its own |
| `keys-to-hover` | keys go to the window under the pointer | keyboard: keys go to the focused window and to no other |
| `release-leak` | a release goes to a window that never saw the press | keyboard: a key held across a focus change shows the new window nothing of it |
| `repeat-leak` | a held key goes on repeating into the next window | keyboard: a key held across a focus change shows the new window nothing of it |
| `grab-lost` | a second button's release ends the pointer grab | pointer: a press holds the pointer for its window until every button is up |
| `click-through` | a click reaches a covered window | clipboard: the focused client too needs the serial of a recent key or button of its own; goldens: two clients draw, take focus, move and resize, at scales 1 and 2; limits: a client that does not read is queued for, motion merged, then disconnected (+3) |
| `clip-read` | a background client may read the clipboard | clipboard: a background client can neither read nor set it, whatever serial it gives |
| `clip-set` | a background client may set the clipboard | clipboard: a background client can neither read nor set it, whatever serial it gives; clipboard: the focused client too needs the serial of a recent key or button of its own |
| `clip-stale` | the clipboard outlives its owner | clipboard: it goes with its owner |
| `cursor-anywhere` | a client may set the cursor from outside | cursor: a client sets it only while the pointer is over its window, and it reverts |
| `cursor-stays` | a client's cursor stays after the pointer leaves | cursor: a client sets it only while the pointer is over its window, and it reverts |
| `limit-bytes` | mapped bytes are not limited | limits: destroying a buffer that is still shown does not free its allowance; limits: mapped bytes are counted in whole pages, per client, and given back |
| `limit-bytes-shown` | a shown buffer's bytes are given back when destroyed | buffers: a destroyed buffer stays on screen, mapped and counted, until replaced; limits: destroying a buffer that is still shown does not free its allowance |
| `limit-rate` | the message rate is not limited | limits: the message rate disconnects a flood and leaves a steady client alone |
| `limit-queue` | a client that does not read is queued for without end | limits: a client that does not read is queued for, motion merged, then disconnected |
| `limit-turn` | one client may hold the loop | limits: one client's messages are handled a turn at a time |
| `age` | a two-frame-old buffer gets only the newest damage | damage: a small change repaints and presents only itself, plus the frame before's; frames: nothing pending shows before the commit, and then all of it does; goldens: two clients draw, take focus, move and resize, at scales 1 and 2 (+3) |
| `move-damage` | a moved window leaves its old place on screen | goldens: two clients draw, take focus, move and resize, at scales 1 and 2; gpu: the host shows every window composed from scratch, from damage-only presents, across a display resize; property: damage-only frames on two buffers show every window composed from scratch (+1) |
| `focus-damage` | a window losing the focus keeps its bright border | frames: nothing pending shows before the commit, and then all of it does; goldens: two clients draw, take focus, move and resize, at scales 1 and 2; gpu: the host shows every window composed from scratch, from damage-only presents, across a display resize (+2) |
| `occlusion` | a see-through window hides what is below | property: damage-only frames on two buffers show every window composed from scratch |
| `pace` | frames are not paced | frames: commits are paced, and one that changes nothing is paced too |
| `busy-drop` | damage is dropped when the device is busy | gpu: the host shows every window composed from scratch, from damage-only presents, across a display resize |
| `frame-early` | frame_done is sent before the flip | flips: no new frame until the last is on screen, and a lost flip is given up on; frames: frame_done comes once per commit, when the frame is on screen, with its time |
| `gpu-rects` | the last damage rectangle is not transferred | gpu: the host shows every window composed from scratch, from damage-only presents, across a display resize |
| `gpu-age` | the other buffer does not age | gpu: the host shows every window composed from scratch, from damage-only presents, across a display resize |
| `gpu-resize-leak` | a resize never lets go of the old buffers | gpu: a failed resize keeps the buffers there were; gpu: the host shows every window composed from scratch, from damage-only presents, across a display resize |
| `gpu-format` | scanout buffers are imported with alpha | gpu: the cursor is the hardware plane's, moved without a present; gpu: the host shows every window composed from scratch, from damage-only presents, across a display resize |
| `gpu-busy` | a full queue counts as a lost device | gpu: the host shows every window composed from scratch, from damage-only presents, across a display resize |
| `syn-dropped` | events after SYN_DROPPED are believed | SYN_DROPPED: the packet is discarded and the key state read back |
| `motion-order` | a button comes before the motion it came with | SYN_DROPPED: the packet is discarded and the key state read back; nothing comes out before SYN_REPORT, and motion comes before the button |
| `caps-digits` | Caps Lock shifts digits | anchor: every key agrees with libxkbcommon's us layout |
| `ctrl-text` | Control does not change the text | anchor: every key agrees with libxkbcommon's us layout |
