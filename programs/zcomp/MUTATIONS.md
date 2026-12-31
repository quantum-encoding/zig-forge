# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the suite and records what turned
red (at most three tests are named). Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig <empty dir>
```

Recorded 24 Dec 2026 with Zig 0.16.0: 127 mutations, 127 red. A mutant
that does not compile is reported as invalid, never as caught.

Of the panel's, three survived their first run: `panel-anyone-docks` (nobody asked for the
place where there was no panel), `panel-framed` and `bar-half-character`.

Of the first 77, two survived their first run, and each was closed by a stronger test: `repeat-leak` (the test
let go of the held key before looking) and `gpu-busy` (nothing checked that a busy device is not
reported as lost). One, `close-no-timer`, hung the suite instead of failing it: a deadline that
stays in the past now fails the test at once, as it would have the process spin.

A fourth was no gap in the tests but in the rule: with code of its own for a new window's place, for
the focus and for a menu's end, breaking one was made good by another, and a window that hid and
came back was over the one in use. There is one rule in one place now (`focusNew`).

`launch-again` survived too: the test clicked in between, which ends the permission by itself.

On 31 Dec 2026, with Zig 0.17.0, the 11 that are new or changed were run: all red. `child-no-focus`
survived at first: nobody named a child without the keyboard and had it back in time.

| mutation | what breaks | tests that turned red |
|---|---|---|
| `peer-uid` | any uid may connect | access: a connection of any other uid is refused, root's included |
| `peer-root` | root may connect | access: a connection of any other uid is refused, root's included; §3.1: only the session user's uid may connect, root included in the refusal |
| `dir-mode` | the socket directory's mode is not checked | §3.1: the socket directory must be a directory, 0700, and the session user's |
| `dir-owner` | the socket directory may be anyone's | §3.1: the socket directory must be a directory, 0700, and the session user's |
| `dir-symlink` | the socket directory may be a symlink | §3.1: the socket directory must be a directory, 0700, and the session user's |
| `fd-leak` | descriptors of a refused message stay open | buffers: a buffer past the end of its memfd is refused, overflow included; buffers: a memfd without F_SEAL_SHRINK is refused, as is a descriptor that is no memfd; framing: a fd count that disagrees with the descriptors received is refused, none leaked (+5) |
| `error-continues` | a protocol error does not disconnect | clipboard: it goes with its owner; close: one client can neither close another's window nor answer for it; framing: a datagram shorter than the header is refused (+11) |
| `seal` | F_SEAL_SHRINK is not required | buffers: a memfd without F_SEAL_SHRINK is refused, as is a descriptor that is no memfd |
| `layout` | a buffer is not checked against its memfd's size | buffers: a buffer past the end of its memfd is refused, overflow included |
| `offset-in-page` | a buffer's offset inside its page is ignored | buffers: an offset inside a page and a wide stride read the right pixels |
| `release-early` | buffer_release is sent at attach | buffers: a destroyed buffer stays on screen, mapped and counted, until replaced; buffers: buffer_release comes when zcomp is done reading, not before |
| `release-never` | buffer_release is never sent | buffers: buffer_release comes when zcomp is done reading, not before; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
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
| `focus-steal` | a new window takes the focus | clipboard: it goes with its owner; clipboard: it is read only when the user pastes, once, and only by whom they paste into; clipboard: the focused client copies and another pastes through a pipe (+21) |
| `cover` | a background client's new window goes on top | focus: a new window takes neither the focus nor the top from another client; launch: other windows that open at the same moment, before it, after it or around it, get nothing; launch: the program the user chose in the panel gets the keyboard, once, and no other does (+3) |
| `raise-any` | any client may raise itself | focus: a client may ask to be raised, and only a recent input event of its own counts |
| `serial-client` | another client's serial counts | clipboard: a background client can neither read nor set it, whatever serial it gives; clipboard: it is read only when the user pastes, once, and only by whom they paste into; focus: a client may ask to be raised, and only a recent input event of its own counts |
| `serial-age` | an old serial counts for ever | clipboard: it is read only when the user pastes, once, and only by whom they paste into; clipboard: the focused client too needs the serial of a recent key or button of its own; focus: a client may ask to be raised, and only a recent input event of its own counts (+2) |
| `serial-hover` | moving the pointer in is a user action | clipboard: the focused client too needs the serial of a recent key or button of its own |
| `keys-to-hover` | keys go to the window under the pointer | keyboard: keys go to the focused window and to no other; menu key: tapped by itself it is the panel's; no window sees it; with another key it is a modifier |
| `release-leak` | a release goes to a window that never saw the press | keyboard: a key held across a focus change shows the new window nothing of it |
| `repeat-leak` | a held key goes on repeating into the next window | keyboard: a key held across a focus change shows the new window nothing of it |
| `grab-lost` | a second button's release ends the pointer grab | pointer: a press holds the pointer for its window until every button is up |
| `click-through` | a click reaches a covered window | bar: a click beside the menu closes it, and reaches no window; clipboard: it is read only when the user pastes, once, and only by whom they paste into; clipboard: the focused client too needs the serial of a recent key or button of its own (+11) |
| `close-anyone` | any client may answer another's close | close: an answer nobody asked for, or given twice, is refused; close: one client can neither close another's window nor answer for it |
| `close-kills` | one click ends the client | close: a client that answered is never ended for staying open; close: a client that does not answer is marked, and the next click ends it alone; close: a late answer clears the mark, and the next click asks again (+7) |
| `close-timer-kills` | a client that does not answer is ended by the timer | close: a client that does not answer is marked, and the next click ends it alone; close: a late answer clears the mark, and the next click asks again |
| `close-no-timer` | a client that does not answer is never marked | close: a client that does not answer is marked, and the next click ends it alone; close: a late answer clears the mark, and the next click asks again |
| `close-late` | a late answer does not clear the mark | close: a late answer clears the mark, and the next click asks again |
| `close-repeat` | each click asks again before the answer | close: the button asks the window's own client, which decides; no other client hears of it |
| `close-v1` | version 1 clients are sent a message they do not know | close: a version 1 client is sent nothing it does not know; a second click ends it |
| `close-slide` | releasing off the button closes | close: only a press and a release on the button count |
| `close-hold` | holding the button never ends the client | close: holding the button ends even a client that answers, after a warning |
| `close-hold-slide` | time off the button counts as held | close: holding the button ends even a client that answers, after a warning |
| `close-hold-gone` | a held button outlives its window | close: a window that goes while its button is held leaves nothing behind |
| `close-hover-damage` | the button stays lit after the pointer leaves | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; property: damage-only frames on two buffers show every window composed from scratch; the script does what the goldens show |
| `clip-read` | a client may read the clipboard without the focus | clipboard: a background client can neither read nor set it, whatever serial it gives; clipboard: it is read only when the user pastes, once, and only by whom they paste into |
| `clip-any-key` | any key lets a client read the clipboard | clipboard: it is read only when the user pastes, once, and only by whom they paste into |
| `clip-any-serial` | a paste may be claimed with another serial | clipboard: it is read only when the user pastes, once, and only by whom they paste into |
| `clip-again` | one paste reads the clipboard again and again | clipboard: it is read only when the user pastes, once, and only by whom they paste into |
| `clip-altgr` | Ctrl+Alt+V is a paste | clipboard: it is read only when the user pastes, once, and only by whom they paste into |
| `clip-set` | a background client may set the clipboard | clipboard: a background client can neither read nor set it, whatever serial it gives; clipboard: the focused client too needs the serial of a recent key or button of its own |
| `clip-stale` | the clipboard outlives its owner | clipboard: it goes with its owner |
| `cursor-anywhere` | a client may set the cursor from outside | cursor: a client sets it only while the pointer is over its window, and it reverts |
| `cursor-stays` | a client's cursor stays after the pointer leaves | cursor: a client sets it only while the pointer is over its window, and it reverts |
| `kiosk-bar` | the login screen has a title bar to drag and close | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; kiosk: one client, one window, in the middle, with nothing to move, resize or close |
| `kiosk-clients` | a second program may connect to the login screen's compositor | kiosk: one client, one window, in the middle, with nothing to move, resize or close |
| `kiosk-windows` | a second window may cover the login screen | kiosk: one client, one window, in the middle, with nothing to move, resize or close |
| `login-keeps` | the password stays in the field after it is sent | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `login-shows` | the password is shown as typed | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `login-tells` | a refusal says which part was wrong | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `limit-bytes` | mapped bytes are not limited | limits: destroying a buffer that is still shown does not free its allowance; limits: mapped bytes are counted in whole pages, per client, and given back |
| `limit-bytes-shown` | a shown buffer's bytes are given back when destroyed | buffers: a destroyed buffer stays on screen, mapped and counted, until replaced; limits: destroying a buffer that is still shown does not free its allowance |
| `limit-rate` | the message rate is not limited | limits: the message rate disconnects a flood and leaves a steady client alone |
| `limit-queue` | a client that does not read is queued for without end | limits: a client that does not read is queued for, motion merged, then disconnected |
| `limit-turn` | one client may hold the loop | limits: one client's messages are handled a turn at a time |
| `age` | a two-frame-old buffer gets only the newest damage | close: a client that does not answer is marked, and the next click ends it alone; damage: a small change repaints and presents only itself, plus the frame before's; frames: nothing pending shows before the commit, and then all of it does (+5) |
| `move-damage` | a moved window leaves its old place on screen | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; gpu: the host shows every window composed from scratch, from damage-only presents, across a display resize; the script does what the goldens show |
| `focus-damage` | a window losing the focus keeps its bright border | close: a client that does not answer is marked, and the next click ends it alone; frames: nothing pending shows before the commit, and then all of it does; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 (+3) |
| `occlusion` | a see-through window hides what is below | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; property: damage-only frames on two buffers show every window composed from scratch |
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
| `panel-anyone-docks` | any client may take the panel's place | panel: where there is none, nobody can make themselves it |
| `panel-anyone-activates` | any client may bring another's window forward | panel: anybody else who asks for its place or names another's window is refused |
| `panel-no-click` | the panel brings windows forward with no click behind it | panel: a click on it leaves the keyboard where it is, and brings forward what it names |
| `panel-two` | a second panel is taken in | panel: one at a time, none in a kiosk, and one window |
| `panel-kiosk` | the login screen has a panel | panel: one at a time, none in a kiosk, and one window |
| `panel-second-window` | the panel docks a second window | panel: one at a time, none in a kiosk, and one window |
| `panel-covered` | a raised window goes over the panel | bar: a click beside the menu closes it, and reaches no window; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; launch: other windows that open at the same moment, before it, after it or around it, get nothing (+5) |
| `panel-steals-focus` | a click on the panel takes the keyboard | panel: a click on it leaves the keyboard where it is, and brings forward what it names |
| `panel-menu-no-keys` | an open menu has no keyboard | bar: logging out asks when something is open; restarting and shutting down always do; bar: the key opens the menu, closes it, and leaves a question alone; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 (+4) |
| `panel-keeps-keys` | the keyboard stays with the panel when its menu closes | bar: a click beside the menu closes it, and reaches no window; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; launch: other windows that open at the same moment, before it, after it or around it, get nothing (+5) |
| `panel-newcomer-hides` | a window that opens under a menu gets the keyboard after it | launch: other windows that open at the same moment, before it, after it or around it, get nothing; panel: what a menu borrowed goes back to its owner, however many windows come and go meanwhile; panel: with a menu open it has the keyboard, and gives it back |
| `panel-newcomer-keys` | a new window of the program in use closes the menu's hold on the keyboard | launch: other windows that open at the same moment, before it, after it or around it, get nothing; launch: with the menu still open the keyboard goes to the new program as it closes; panel: what a menu borrowed goes back to its owner, however many windows come and go meanwhile |
| `panel-no-reserve` | windows go under the panel out of reach | panel: along the bottom, as wide as the output, over the others, with no frame |
| `panel-framed` | a click at its edge resizes the panel | panel: along the bottom, as wide as the output, over the others, with no frame |
| `panel-lists-itself` | the panel is told of its own window | bar: logging out asks when something is open; restarting and shutting down always do; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; panel: hundreds of windows that come and go do not drown one that is slow to read (+1) |
| `panel-unpaced` | every change of a title is told at once | panel: a program that does nothing but change its title is told of a few times a second |
| `panel-drowned` | a panel that does not read is sent more and more | panel: hundreds of windows that come and go do not drown one that is slow to read |
| `panel-old` | a panel of an older version is sent what it does not know | panel: one that speaks an older version is told nothing |
| `panel-menu-is-focus` | opening a menu shows as a change of the keyboard's place | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; launch: other windows that open at the same moment, before it, after it or around it, get nothing; panel: it hears of windows, titles and the keyboard's place, and nobody else does (+2) |
| `panel-gone-untold` | the panel is not told of windows that went | panel: it hears of windows, titles and the keyboard's place, and nobody else does |
| `launch-anyone` | any client may name a process for the keyboard | launch: only the panel can say so, and only for what the user did in it just now |
| `launch-no-click` | the panel may do so with nothing the user did | launch: only the panel can say so, and only for what the user did in it just now |
| `launch-late-word` | what the user pressed since the choice is not looked at | launch: whatever the user presses first ends it, wherever; moving the pointer does not |
| `launch-anybody` | any program's window takes the permission | launch: other windows that open at the same moment, before it, after it or around it, get nothing; launch: the program the user chose in the panel gets the keyboard, once, and no other does; launch: whatever the user presses first ends it, wherever; moving the pointer does not |
| `launch-unknown` | a process that is not known may be named | launch: whatever the user presses first ends it, wherever; moving the pointer does not |
| `launch-again` | the permission is not used up | launch: the program the user chose in the panel gets the keyboard, once, and no other does |
| `launch-forever` | it never runs out | launch: whatever the user presses first ends it, wherever; moving the pointer does not |
| `launch-typed` | typing or clicking elsewhere does not end it | launch: whatever the user presses first ends it, wherever; moving the pointer does not |
| `launch-clicked` | clicking elsewhere does not end it | launch: whatever the user presses first ends it, wherever; moving the pointer does not; menu key: tapped by itself it is the panel's; no window sees it; with another key it is a modifier |
| `menu-key-leaks` | windows see the menu's key | menu key: tapped by itself it is the panel's; no window sees it; with another key it is a modifier |
| `menu-key-combo` | the menu opens after Super with another key | menu key: tapped by itself it is the panel's; no window sees it; with another key it is a modifier |
| `menu-key-drag` | the menu opens in the middle of a drag | menu key: tapped by itself it is the panel's; no window sees it; with another key it is a modifier |
| `bar-key-only-opens` | the key does not close the menu | bar: the key opens the menu, closes it, and leaves a question alone |
| `bar-key-question` | the key opens the menu over a question | bar: the key opens the menu, closes it, and leaves a question alone |
| `bar-ring` | the menu's button looks focused without the keyboard | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `bar-moved-press` | a press follows the button that moves under it | bar: a press on one window's button never becomes a click on another's |
| `bar-drag-click` | letting go on another button clicks it | bar: a press on one window's button never becomes a click on another's |
| `bar-no-question` | logging out never asks | bar: logging out asks when something is open; restarting and shutting down always do; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `bar-default-out` | Enter logs out when asked | bar: logging out asks when something is open; restarting and shutting down always do; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `bar-power-unasked` | shutting down with nothing open is not asked | bar: logging out asks when something is open; restarting and shutting down always do; bar: the key opens the menu, closes it, and leaves a question alone |
| `bar-power-mixed` | the answer is taken for another question | bar: logging out asks when something is open; restarting and shutting down always do |
| `bar-stays-open` | the panel keeps the whole screen after its menu closes | bar: a click beside the menu closes it, and reaches no window; bar: logging out asks when something is open; restarting and shutting down always do; bar: the key opens the menu, closes it, and leaves a question alone (+1) |
| `bar-clock-room` | the clock's room is fixed | bar: the clock has the room it needs, and takes it from the windows |
| `bar-half-character` | a title is cut inside a character | bar: a title too long for its button ends in an ellipsis, after a whole character |
| `login-no-random` | a password is taken before there are random numbers | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `login-stays-shut` | the login screen does not open when they come | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `child-stranger` | a process that is no child of the client's may be named | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-second-window` | a child's later window gets the keyboard too | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-lost` | a client that lost the keyboard passes it on | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-many` | one press is good for many | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-late-word` | what the user pressed since is not looked at | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-no-focus` | a client without the keyboard may name one | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-of-unknown` | a client that is not known may name one | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-dangling` | what a client named outlives it | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
