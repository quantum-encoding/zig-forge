# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the suite and records what turned
red (at most three tests are named). Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <empty dir>
```

Recorded 24 Dec 2026 with Zig 0.16.0: 127 mutations, 127 red. A mutant
that does not compile is reported as invalid, never as caught.

The `ask-` rows are of 31 Dec 2026 with Zig 0.17.0, ReleaseSafe: 10 mutations, 10 red.

The `pause-`, `back-`, `away-` and `large-` rows are of 31 Dec 2026 with Zig 0.17.0: 26 mutations, 26 red. Four of them
survived their first run, and the tests were made to look: at a frame on its way, a cursor still to be moved, a window
that loses the keyboard meanwhile, and the display code asked while it has no buffers.

The `leave-` rows are of Zig 0.17.0: 21 mutations, 21 red. Two of them survived their first run: nothing looked whether a
program says that it asks, or whether the bar's question goes when its program answers.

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

On the same day all 173 were run with the windows' arranging in. Of those, four needed a stronger test: `hidden-covers`,
`list-area` and `list-area-end` (the frame before had painted the whole screen, which made up for what the next left
out), `panel-framed` (the click fell on the new maximise button). `drag-want`, `snap-on-way` and `switch-gone` had none that
looked. All are red.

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
| `configure-flood` | a configure per pointer motion | keys: maximised again before the program has drawn its own size, it still has that to go back to; resize: one configure is outstanding at a time, and the last size asked for wins |
| `anchor` | a resize from the left moves the right edge | resize: configure, ack, and the next commit at that size; the opposite corner stays |
| `min-size` | the client's minimum size is ignored | limits: a window that cannot be as large as its part keeps its title's buttons on the screen; windows: a resize stays within the client's minimum and maximum size |
| `focus-steal` | a new window takes the focus | activate: a program that was being started does not take the keyboard from it; clipboard: it goes with its owner; clipboard: it is read only when the user pastes, once, and only by whom they paste into (+22) |
| `cover` | a background client's new window goes on top | focus: a new window takes neither the focus nor the top from another client; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; launch: other windows that open at the same moment, before it, after it or around it, get nothing (+4) |
| `raise-any` | any client may raise itself | focus: a client may ask to be raised, and only a recent input event of its own counts |
| `serial-client` | another client's serial counts | clipboard: a background client can neither read nor set it, whatever serial it gives; clipboard: it is read only when the user pastes, once, and only by whom they paste into; focus: a client may ask to be raised, and only a recent input event of its own counts |
| `serial-age` | an old serial counts for ever | clipboard: it is read only when the user pastes, once, and only by whom they paste into; clipboard: the focused client too needs the serial of a recent key or button of its own; focus: a client may ask to be raised, and only a recent input event of its own counts (+2) |
| `serial-hover` | moving the pointer in is a user action | clipboard: the focused client too needs the serial of a recent key or button of its own |
| `keys-to-hover` | keys go to the window under the pointer | Alt+Tab: the program left does not see Alt let go alone; keyboard: keys go to the focused window and to no other; menu key: tapped by itself it is the panel's; no window sees it; with another key it is a modifier |
| `release-leak` | a release goes to a window that never saw the press | Alt+Tab: the program left does not see Alt let go alone; Alt+Tab: to the last one used, further with each Tab, back with Shift; Escape leaves it; keyboard: a key held across a focus change shows the new window nothing of it (+2) |
| `repeat-leak` | a held key goes on repeating into the next window | keyboard: a key held across a focus change shows the new window nothing of it |
| `grab-lost` | a second button's release ends the pointer grab | pointer: a press holds the pointer for its window until every button is up |
| `click-through` | a click reaches a covered window | clipboard: it is read only when the user pastes, once, and only by whom they paste into; clipboard: the focused client too needs the serial of a recent key or button of its own; dock: a window under it can be clicked beside it, and is not covered there (+6) |
| `close-anyone` | any client may answer another's close | close: an answer nobody asked for, or given twice, is refused; close: one client can neither close another's window nor answer for it |
| `close-kills` | one click ends the client | close: a client that answered is never ended for staying open; close: a client that does not answer is marked, and the next click ends it alone; close: a late answer clears the mark, and the next click asks again (+9) |
| `close-timer-kills` | a client that does not answer is ended by the timer | close: a client that does not answer is marked, and the next click ends it alone; close: a late answer clears the mark, and the next click asks again |
| `close-no-timer` | a client that does not answer is never marked | close: a client that does not answer is marked, and the next click ends it alone; close: a late answer clears the mark, and the next click asks again |
| `close-late` | a late answer does not clear the mark | close: a late answer clears the mark, and the next click asks again |
| `close-repeat` | each click asks again before the answer | close: the button asks the window's own client, which decides; no other client hears of it |
| `close-v1` | version 1 clients are sent a message they do not know | close: a version 1 client is sent nothing it does not know; a second click ends it |
| `close-slide` | releasing off the button closes | close: only a press and a release on the button count |
| `close-hold` | holding the button never ends the client | close: holding the button ends even a client that answers, after a warning |
| `close-hold-slide` | time off the button counts as held | close: holding the button ends even a client that answers, after a warning |
| `close-hold-gone` | a held button outlives its window | close: a window that goes while its button is held leaves nothing behind; close: holding the button ends even a client that answers, after a warning |
| `close-hover-damage` | the button stays lit after the pointer leaves | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; hostile: keys, drags and clicks at random; no picture is stale and no window is lost; property: damage-only frames on two buffers show every window composed from scratch (+1) |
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
| `login-keeps` | the password stays in the field after it is sent | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; the form for repairing asks for one password, says one thing of a wrong one, and lets one go back |
| `login-shows` | the password is shown as typed | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `login-tells` | a refusal says which part was wrong | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `limit-bytes` | mapped bytes are not limited | limits: destroying a buffer that is still shown does not free its allowance; limits: mapped bytes are counted in whole pages, per client, and given back |
| `limit-bytes-shown` | a shown buffer's bytes are given back when destroyed | buffers: a destroyed buffer stays on screen, mapped and counted, until replaced; limits: destroying a buffer that is still shown does not free its allowance |
| `limit-rate` | the message rate is not limited | limits: the message rate disconnects a flood and leaves a steady client alone |
| `limit-queue` | a client that does not read is queued for without end | limits: a client that does not read is queued for, motion merged, then disconnected |
| `limit-turn` | one client may hold the loop | limits: one client's messages are handled a turn at a time |
| `age` | a two-frame-old buffer gets only the newest damage | Alt+Tab: a minimised window comes back, and one that goes meanwhile is not chosen; buttons: they work when let go on them, and not beside them; close: a client that does not answer is marked, and the next click ends it alone (+11) |
| `move-damage` | a moved window leaves its old place on screen | dragging: a size that comes on the way does not take the window off the pointer; dragging: to an edge and let go, it takes that part; dragged away, it has its own size; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 (+3) |
| `focus-damage` | a window losing the focus keeps its bright border | buttons: they work when let go on them, and not beside them; close: a client that does not answer is marked, and the next click ends it alone; frames: nothing pending shows before the commit, and then all of it does (+5) |
| `occlusion` | a see-through window hides what is below | bar: opening the menu takes memory for the menu, once, and shows it with the first frame; bar: the key three times at once leaves the menu open, and whole; dock: a window under it can be clicked beside it, and is not covered there (+4) |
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
| `panel-anyone-activates` | any client may bring another's window forward | launch: a child that is not one, or not any more, or named wrongly, gets nothing; panel: anybody else who asks for its place or names another's window is refused |
| `panel-no-click` | the panel brings windows forward with no click behind it | panel: a click on it leaves the keyboard where it is, and brings forward what it names |
| `panel-two` | a second panel is taken in | panel: one at a time, none in a kiosk, and one window |
| `panel-kiosk` | the login screen has a panel | panel: one at a time, none in a kiosk, and one window |
| `panel-second-window` | the panel docks a second window | panel: one at a time, none in a kiosk, and one window |
| `panel-covered` | a raised window goes over the panel | activate: a window by its number, but no panel and none that shows nothing; bar: a click beside the menu closes it, and reaches no window; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 (+7) |
| `panel-steals-focus` | a click on the panel takes the keyboard | panel: a click on it leaves the keyboard where it is, and brings forward what it names |
| `panel-menu-no-keys` | an open menu has no keyboard | bar: logging out asks when something is open; restarting and shutting down always do; bar: the key opens the menu, closes it, and leaves a question alone; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 (+4) |
| `panel-keeps-keys` | the keyboard stays with the panel when its menu closes | bar: a click beside the menu closes it, and reaches no window; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; launch: other windows that open at the same moment, before it, after it or around it, get nothing (+5) |
| `panel-newcomer-hides` | a window that opens under a menu gets the keyboard after it | launch: other windows that open at the same moment, before it, after it or around it, get nothing; panel: what a menu borrowed goes back to its owner, however many windows come and go meanwhile; panel: with a menu open it has the keyboard, and gives it back |
| `panel-newcomer-keys` | a new window of the program in use closes the menu's hold on the keyboard | launch: other windows that open at the same moment, before it, after it or around it, get nothing; launch: with the menu still open the keyboard goes to the new program as it closes; panel: what a menu borrowed goes back to its owner, however many windows come and go meanwhile |
| `panel-no-reserve` | windows go under the panel out of reach | panel: along the bottom, as wide as the output, over the others, with no frame; the screen changes: what is maximised or in a half changes with it |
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
| `launch-anybody` | any program's window takes the permission | launch: a child of the window in use gets the keyboard, for its first window alone; launch: a child that is not one, or not any more, or named wrongly, gets nothing; launch: other windows that open at the same moment, before it, after it or around it, get nothing (+2) |
| `launch-unknown` | a process that is not known may be named | launch: whatever the user presses first ends it, wherever; moving the pointer does not |
| `launch-again` | the permission is not used up | launch: a child that is not one, or not any more, or named wrongly, gets nothing; launch: the program the user chose in the panel gets the keyboard, once, and no other does |
| `launch-forever` | it never runs out | launch: a child that is not one, or not any more, or named wrongly, gets nothing; launch: whatever the user presses first ends it, wherever; moving the pointer does not |
| `launch-typed` | typing or clicking elsewhere does not end it | launch: a child that is not one, or not any more, or named wrongly, gets nothing; launch: whatever the user presses first ends it, wherever; moving the pointer does not |
| `launch-clicked` | clicking elsewhere does not end it | launch: whatever the user presses first ends it, wherever; moving the pointer does not; menu key: tapped by itself it is the panel's; no window sees it; with another key it is a modifier |
| `child-stranger` | a process that is no child of the client's may be named | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-second-window` | a child's later window gets the keyboard too | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-lost` | a client that lost the keyboard passes it on | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-many` | one press is good for many | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-late-word` | what the user pressed since is not looked at | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-no-focus` | a client without the keyboard may name one | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-of-unknown` | a client that is not known may name one | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `child-dangling` | what a client named outlives it | launch: a child that is not one, or not any more, or named wrongly, gets nothing |
| `menu-key-leaks` | windows see the menu's key | menu key: tapped by itself it is the panel's; no window sees it; with another key it is a modifier |
| `menu-key-combo` | the menu opens after Super with another key | menu key: tapped by itself it is the panel's; no window sees it; with another key it is a modifier |
| `menu-key-drag` | the menu opens in the middle of a drag | menu key: tapped by itself it is the panel's; no window sees it; with another key it is a modifier |
| `bar-key-only-opens` | the key does not close the menu | bar: the key opens the menu, closes it, and leaves a question alone |
| `bar-key-question` | the key opens the menu over a question | bar: the key opens the menu, closes it, and leaves a question alone |
| `bar-ring` | the menu's button looks focused without the keyboard | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `login-no-random` | a password is taken before there are random numbers | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `login-stays-shut` | the login screen does not open when they come | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `early-press` | a press from before the menu was shown closes it | a program's menu and dialog: a press from before each was on the display is not for it; bar: a click from before a question was on the display does not answer it; bar: a press or a key from b
| `early-key` | the key from before the menu was shown closes it | bar: a press or a key from before the menu was on the display does not close it |
| `early-drawn` | a menu that was drawn counts as shown | bar: a click from before a question was on the display does not answer it; bar: a press or a key from before the menu was on the display does not close it |
| `early-undrawn` | a question that follows the menu counts as shown before it is drawn | a program's menu and dialog: a press from before each was on the display is not for it |
| `early-first` | the first menu counts as shown at once | a program's menu and dialog: a press from before each was on the display is not for it |
| `early-always` | no press reaches a menu | a program's menu and dialog: a press from before each was on the display is not for it; bar: a click beside the menu closes it, and reaches no window; bar: a click from before a question was on the display does not 
| `place-stays` | the pointer stays where it was in a window that moved | a program's menu and dialog: a press from before each was on the display is not for it; bar: a click from before a question was on the display does not answer it; bar: a menu that fills 
| `place-held` | the same for one that holds the pointer | bar: the pointer's place is right as soon as the bar is higher, and when it is low again; pointer: a press holds the pointer for its window until every button is up |
| `place-across` | a move straight up or down is not told | a program's menu and dialog: a press from before each was on the display is not for it; bar: the pointer's place is right as soon as the bar is higher, and when it is low again; goldens: two clients d
| `bar-late-menu` | the higher window is shown without its menu first | bar: opening the menu takes memory for the menu, once, and shows it with the first frame |
| `bar-whole` | the bar takes the whole output for its menu | bar: a click from before a question was on the display does not answer it; bar: opening the menu takes memory for the menu, once, and shows it with the first frame; bar: the pointer's place is right as soon as the bar is higher, and when it is low again (+1) |
| `bar-anew` | the menu's memory is new each time | bar: opening the menu takes memory for the menu, once, and shows it with the first frame |
| `bar-keeps-all` | the memory of a question is kept | bar: opening the menu takes memory for the menu, once, and shows it with the first frame |
| `bar-low-menu` | the menu opens in the low bar after an earlier answer | bar: the key three times at once leaves the menu open, and whole |
| `bar-beside` | a click beside the menu goes to the window there | bar: a click beside the menu closes it, and reaches no window; bar: a press or a key from before the menu was on the display does not close it; bar: opening the menu takes memory for the menu, once, and shows it with the first frame (+1) |
| `bar-no-answer` | a size the bar has already is not answered | bar: a menu that fills a small output, and a question after it |
| `bar-moved-press` | a press follows the button that moves under it | bar: a press on one window's button never becomes a click on another's; dock: a dot for each window brings that one; the icon goes round them, and starts what is not open; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 (+1) |
| `bar-drag-click` | letting go on another button clicks it | bar: a press on one window's button never becomes a click on another's |
| `bar-no-question` | logging out never asks | bar: logging out asks when something is open; restarting and shutting down always do; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `bar-default-out` | Enter logs out when asked | bar: logging out asks when something is open; restarting and shutting down always do; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `bar-power-unasked` | shutting down with nothing open is not asked | bar: logging out asks when something is open; restarting and shutting down always do; bar: the key opens the menu, closes it, and leaves a question alone |
| `bar-power-mixed` | the answer is taken for another question | bar: logging out asks when something is open; restarting and shutting down always do |
| `bar-stays-open` | the panel keeps the whole screen after its menu closes | bar: a click beside the menu closes it, and reaches no window; bar: logging out asks when something is open; restarting and shutting down always do; bar: opening the menu takes memory for the menu, once, and shows it with the first frame (+5) |
| `bar-clock-room` | the clock's room is fixed | bar: a button for each window, in order, at most 180 wide, all of them while there is room; bar: the clock has the room it needs, and takes it from the windows; dock: a dot for each window brings that one; the icon goes round them, and starts what is not open (+2) |
| `half-gap` | the halves leave a pixel between them | halves: they fill the area, whatever its width, and leave nothing between |
| `switch-shifts` | a window that goes moves the choice | switch: it goes round both ways, and a window that goes does not move the choice to another |
| `hidden-hit` | a minimised window is clicked on | buttons: they work when let go on them, and not beside them; minimised: brought back under the pointer, it has the pointer at once |
| `hidden-painted` | a minimised window is painted | Alt+Tab: a minimised window comes back, and one that goes meanwhile is not chosen; hostile: keys, drags and clicks at random; no picture is stale and no window is lost |
| `hidden-covers` | a minimised window hides what is below it | Alt+Tab: a minimised window comes back, and one that goes meanwhile is not chosen; buttons: they work when let go on them, and not beside them; hostile: keys, drags and clicks at random; no picture is stale and no window is lost (+1) |
| `hidden-focus` | the keyboard goes to a minimised window | Alt+Tab: a minimised window comes back, and one that goes meanwhile is not chosen |
| `bring-hidden` | a minimised window that is chosen stays away | Alt+Tab: a minimised window comes back, and one that goes meanwhile is not chosen; minimised: brought back under the pointer, it has the pointer at once; minimised: chosen by its number, it is on the screen again (+1) |
| `bring-pointer` | a window brought back under the pointer does not know of it | minimised: brought back under the pointer, it has the pointer at once |
| `minimise-order` | what was minimised last comes last | Alt+Tab: a minimised window comes back, and one that goes meanwhile is not chosen |
| `activate-hidden` | a minimised window named by its number has the keyboard and stays away | minimised: chosen by its number, it is on the screen again |
| `raise-hidden` | a program gives the keyboard to its minimised window, which stays away | minimised: its program asks for it, and it is on the screen before it has the keyboard |
| `drag-want` | a size that is still to be asked for moves the window that is dragged | dragging: a size that waits for the one before it does not take the window off the pointer |
| `drag-sent` | a size that was asked for moves the window that is dragged | dragging: a maximised window taken by its lower border has its title under the pointer; dragging: a size that comes on the way does not take the window off the pointer |
| `drag-acked` | a size the program is drawing moves the window that is dragged | dragging: a size that comes on the way does not take the window off the pointer |
| `tile-forgets` | a maximised window put in a half forgets the size it had | buttons: they work when let go on them, and not beside them; dragging: a size that comes on the way does not take the window off the pointer; edges: a half is pulled at its inner one alone, and one that is only touched changes nothing (+3) |
| `tile-way-back` | maximised again too soon, a window forgets the size it had | keys: maximised again before the program has drawn its own size, it still has that to go back to |
| `tile-limits` | a window that is too wide for its half runs off the screen | limits: a window that cannot be as large as its part keeps its title's buttons on the screen |
| `tile-narrow` | a narrow window in the right half stands at the middle | limits: a window that cannot be as large as its part keeps its title's buttons on the screen |
| `tile-centre` | a narrow maximised window stands in the corner | limits: a window that cannot be as large as its part keeps its title's buttons on the screen |
| `half-outer` | a half is pulled at the edge of the screen | edges: a half is pulled at its inner one alone, and one that is only touched changes nothing |
| `edge-touched` | touching an edge undoes a size on its way | edges: a half is pulled at its inner one alone, and one that is only touched changes nothing |
| `drag-below` | a window taken by its lower border is far from the pointer | dragging: a maximised window taken by its lower border has its title under the pointer |
| `list-area` | the list stays where it was when the panel comes | the panel comes while the list is there: the list is drawn where it belongs now, and nowhere else |
| `tile-resize` | what is maximised keeps its size when the panel comes | the screen changes: what is maximised or in a half changes with it |
| `tile-edge` | the top pixel of a maximised window resizes it | dragging: to an edge and let go, it takes that part; dragged away, it has its own size; hostile: keys, drags and clicks at random; no picture is stale and no window is lost |
| `snap-on-way` | a window dragged to an edge has the size back that it had there | dragging: to an edge and let go, it takes that part; dragged away, it has its own size |
| `snap-damage` | the preview stays on the screen | hostile: keys, drags and clicks at random; no picture is stale and no window is lost |
| `double-slow` | two slow clicks are a double click | title: a double click fills the screen and gives the place back; two slow ones do not |
| `double-far` | two clicks far apart are a double click | dragging: to an edge and let go, it takes that part; dragged away, it has its own size |
| `tool-slide` | letting go beside a button works it | buttons: they work when let go on them, and not beside them |
| `tool-hover-damage` | a button stays lit after the pointer leaves | hostile: keys, drags and clicks at random; no picture is stale and no window is lost |
| `keys-leak` | a window sees the desktop's keys | Alt+Tab: the program left does not see Alt let go alone; Alt+Tab: to the last one used, further with each Tab, back with Shift; Escape leaves it; keys: Super with an arrow fills the screen or a half; Down gives the place back, and then minimises (+1) |
| `keys-held` | with a button held a window sees the desktop's keys | keys: with a button held the desktop's keys do nothing, and no window sees them |
| `switch-place` | the list is drawn smaller than it is said to be | Alt+Tab: the list lies where it says, and nowhere when it is gone; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `switch-click` | a click on the list is one on what is below it | Alt+Tab: a click while the list is there ends it, and is for no window |
| `switch-alt` | the program left sees Alt pressed and let go | Alt+Tab: the program left does not see Alt let go alone |
| `switch-escape` | Escape takes the choice | Alt+Tab: the program left does not see Alt let go alone; Alt+Tab: to the last one used, further with each Tab, back with Shift; Escape leaves it |
| `list-area-end` | the list stays where it was when the panel goes | the panel comes while the list is there: the list is drawn where it belongs now, and nowhere else |
| `switch-gone` | a window that goes stays in the list | Alt+Tab: a minimised window comes back, and one that goes meanwhile is not chosen |
| `bar-half-character` | a title is cut inside a character | bar: a title too long for its button ends in an ellipsis, after a whole character |
| `describe-hidden` | a minimised window tells what it would show | describe: only a client whose version has it, and a window that shows something |
| `pause-click` | a button that is held at a pause is let go where it is | pause: the clients hear that everything was let go, nothing is shown or asked for, and then all of it is painted |
| `pause-button` | a client's button stays down through a pause | pause: the clients hear that everything was let go, nothing is shown or asked for, and then all of it is painted |
| `pause-focus` | a client is not told of a pause | pause: the clients hear that everything was let go, nothing is shown or asked for, and then all of it is painted |
| `pause-mods` | Shift stays down through a pause | pause: the clients hear that everything was let go, nothing is shown or asked for, and then all of it is painted |
| `pause-keys` | a key stays down through a pause | pause: at any moment of any use, no picture is stale after it and no key is left down; pause: the clients hear that everything was let go, nothing is shown or asked for, and then all of it is painted |
| `pause-switch` | the list of windows outlives a pause | pause: whatever the pointer had hold of, it does nothing |
| `pause-frame` | who waits for a frame at a pause waits for ever | pause: who waits for a frame that was on its way is told of the first one after |
| `pause-typed` | what is typed for another program reaches a client | pause: the clients hear that everything was let go, nothing is shown or asked for, and then all of it is painted |
| `pause-drawn` | frames are drawn on another program's display | pause: the clients hear that everything was let go, nothing is shown or asked for, and then all of it is painted |
| `pause-busy` | it does not sleep in a pause | pause: the clients hear that everything was let go, nothing is shown or asked for, and then all of it is painted |
| `pause-cursor` | a cursor that has to wait keeps it awake in a pause | pause: the clients hear that everything was let go, nothing is shown or asked for, and then all of it is painted |
| `pause-raised` | a window is raised in a pause | pause: the clients hear that everything was let go, nothing is shown or asked for, and then all of it is painted |
| `pause-told` | a window tells what it shows in a pause | pause: the clients hear that everything was let go, nothing is shown or asked for, and then all of it is painted |
| `pause-early` | a window has the keyboard in a pause | pause: windows that come and go meanwhile, and a smaller display after |
| `back-held` | the key that ended the question is typed into a window | pause: a key that is held at the end is nobody's until it was let go |
| `back-forever` | a key that was held is nobody's for good | pause: a key that is held at the end is nobody's until it was let go |
| `back-old` | after a pause only what changed is painted | gpu: given away and taken back: no memory is kept meanwhile, and a try without memory changes nothing; pause: windows that come and go meanwhile, and a smaller display after |
| `back-cursor` | after a pause there is no cursor | gpu: given away and taken back: no memory is kept meanwhile, and a try without memory changes nothing |
| `back-focus` | after a pause no window has the keyboard | pause: the clients hear that everything was let go, nothing is shown or asked for, and then all of it is painted; pause: windows that come and go meanwhile, and a smaller display after |
| `back-twice` | a second end of a pause does something | pause: windows that come and go meanwhile, and a smaller display after |
| `away-kept` | the display's memory is kept while another has it | gpu: given away and taken back: no memory is kept meanwhile, and a try without memory changes nothing |
| `away-lost` | a display that was given away is lost | gpu: given away and taken back: no memory is kept meanwhile, and a try without memory changes nothing |
| `large-new` | a new window may be larger than the display | a new window that is larger than the display is made to fit, and its close button can be reached |
| `large-off` | its close button is beyond the edge | a new window that is larger than the display is made to fit, and its close button can be reached |
| `large-low` | its lower end is beyond the edge | a new window that is larger than the display is made to fit, and its close button can be reached |
| `large-min` | it is told a size it cannot have | a new window that is larger than the display is made to fit, and its close button can be reached |
| `ask-early` | what was typed before a question opened answers it | question: it takes nothing before it begins, one password at a time, and a no at any other moment |
| `ask-kept` | letters typed before it are in the password | question: it takes nothing before it begins, one password at a time, and a no at any other moment |
| `ask-focus` | a click before it takes the keys from the password | question: it takes nothing before it begins, one password at a time, and a no at any other moment |
| `ask-left` | the password stays in the field after a no | question: by the button for no; question: it takes nothing before it begins, one password at a time, and a no at any other moment |
| `ask-sent` | the password stays in the field once it is sent | question: it takes nothing before it begins, one password at a time, and a no at any other moment |
| `ask-again` | there can be two noes | question: it takes nothing before it begins, one password at a time, and a no at any other moment |
| `ask-cut` | a program's file is cut where the line ends | question: all of what is asked is on it, or there is none |
| `ask-text` | a program's file can look like another's | question: all of what is asked is on it, or there is none |
| `ask-control` | it can have control characters | question: all of what is asked is on it, or there is none |
| `ask-empty` | no password is one | question: it takes nothing before it begins, one password at a time, and a no at any other moment |
| `reserve-same` | a bar that needs other room leaves the windows as they are | panel: a bar that needs more room moves what is maximised, and one that needs less gives it back; styles: another while the session runs; what is maximised has its room, and nothing old is left |
| `look-busy` | the bar changes under an open menu | styles: one that is chosen with the menu or a question open waits until that is closed |
| `look-shape` | beside the dock clicks are the bar's | dock: a window under it can be clicked beside it, and is not covered there |
| `look-menu-shape` | a menu over the dock is not drawn | bar: a press or a key from before the menu was on the display does not close it; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `look-early-shape` | the bar's place changes before its picture | panel: beside a bar that is smaller than its window, clicks are for what is below, and that is seen; styles: one that is chosen with the menu or a question open waits until that is closed |
| `look-shape-anyone` | any client may say where it is clicked | panel: beside a bar that is smaller than its window, clicks are for what is below, and that is seen |
| `look-untold` | open programs are not told of another theme | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; themes: a client of an older version is not told, and lives; themes: another while the session runs is in every window, the frames, the bar and the background |
| `look-late` | a program that starts is not told the theme | themes: a client of an older version is not told, and lives; themes: another while the session runs is in every window, the frames, the bar and the background |
| `look-old` | a client that does not know themes is told | themes: a client of an older version is not told, and lives |
| `look-tiles` | what is maximised keeps its size in a theme with other frames | themes: one with other sizes keeps the windows, and fits what is maximised |
| `look-cycle` | the icon brings the window in use | dock: a dot for each window brings that one; the icon goes round them, and starts what is not open |
| `look-start` | the icon starts a second one | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2 |
| `look-dots` | a dot is the whole program's | dock: a dot for each window brings that one; the icon goes round them, and starts what is not open; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; styles: another while the session runs; what is maximised has its room, and nothing old is left (+1) |
| `look-back` | the background stays as it was | goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; themes: another while the session runs is in every window, the frames, the bar and the background |
| `look-corner-solid` | the rows of the round corners hide what is below | dock: a window under it can be clicked beside it, and is not covered there; goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2; property: damage-only frames on two buffers show every window composed from scratch (+3) |
| `look-cut-lost` | a part beside a window is not painted | Alt+Tab: a minimised window comes back, and one that goes meanwhile is not chosen; Alt+Tab: to the last one used, further with each Tab, back with Shift; Escape leaves it; a busy device: the frame and the cursor are tried again, nothing is lost (+53) |
| `leave-all` | all windows are asked at once | leaving: a question that nobody answers does not end the session hours later; leaving: a window that asks comes forward, also one that was minimised; where it is kept the others are left alone; leaving: one that answers late goes on as any other; one that says nothing more is named, too (+2) |
| `leave-back` | the window at the back is asked first | leaving: a pause in any part of it is a no, and nothing is asked or told after it; leaving: a program of an older version is waited for, as its question cannot be told; leaving: a program that does not answer is named, with Cancel for Enter (+9) |
| `leave-kills` | a window that is silent is ended unasked | leaving: a pause in any part of it is a no, and nothing is asked or told after it; leaving: a program that answers while it is named leaves the question; Wait shows what it asks; leaving: a program that does not answer is named, with Cancel for Enter (+2) |
| `leave-end-any` | the panel may end a window that is not silent | leaving: who does not answer is named, and ended only when the panel's user says so |
| `leave-end-other` | the panel may end another window | leaving: who does not answer is named, and ended only when the panel's user says so |
| `leave-anyone` | any client may have all windows closed | leaving: only the panel may ask for it, and only right after its user did something |
| `leave-old-click` | all windows are closed without a click | leaving: only the panel may ask for it, and only right after its user did something |
| `leave-pause` | the windows are asked on while nobody is there | leaving: a pause in any part of it is a no, and nothing is asked or told after it |
| `leave-paused` | it begins while nobody is there | leaving: a pause in any part of it is a no, and nothing is asked or told after it |
| `leave-hours` | a question left alone ends the session hours later | leaving: a question that nobody answers does not end the session hours later |
| `leave-stale` | an answer to an earlier close counts | leaving: what a window says of another close, or unasked, changes nothing |
| `leave-behind` | a window that asks stays where it is | leaving: a window that asks comes forward, also one that was minimised; where it is kept the others are left alone |
| `leave-early` | the session ends before the windows have closed | bar: logging out asks when something is open; restarting and shutting down always do; leaving: a program that does not answer is named, with Cancel for Enter; leaving: the session ends when all is closed; a note half typed is asked about first, and Cancel keeps the session |
| `leave-kept-goes` | the session ends though a window was kept | leaving: the session ends when all is closed; a note half typed is asked about first, and Cancel keeps the session; leaving: whatever the windows say, the user can end the session |
| `leave-dead-default` | Enter ends a program that does not answer | leaving: a program that answers while it is named leaves the question; Wait shows what it asks; leaving: a program that does not answer is named, with Cancel for Enter |
| `leave-dead-stays` | the question stays when its program has gone | leaving: a program that goes while it is named takes the question with it, and the next can ask |
| `leave-start` | a program is started, and the session still ends | leaving: who starts a program meanwhile does not want to leave |
| `leave-untold` | a program does not say that it asks | leaving: the session ends when all is closed; a note half typed is asked about first, and Cancel keeps the session |
| `leave-steals` | a window takes the keyboard from the bar's question | leaving: a program that answers while it is named leaves the question; Wait shows what it asks; leaving: whatever the windows say, the user can end the session |
| `leave-no-way` | a window that keeps the session keeps it for ever | leaving: the session ends when all is closed; a note half typed is asked about first, and Cancel keeps the session; leaving: whatever the windows say, the user can end the session |
| `leave-again-default` | Enter ends all without asking | leaving: the session ends when all is closed; a note half typed is asked about first, and Cancel keeps the session; leaving: whatever the windows say, the user can end the session |
