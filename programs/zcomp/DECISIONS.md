# zcomp: decisions

**Home: the core here, the process in zigix-os.** GUI_SPEC §3 puts the Layer 3 code in zig-forge
as freestanding-safe modules that zigix's userspace imports, and §3.7 wants zcomp to run headless
on the host under `zig build test`. §3.1 makes zcomp a process of zigix, whose sources live in
zigix-os `userspace/`. So every decision (protocol, focus, damage, the use of `/dev/gpu0`) is
here, behind interfaces with no system calls, and `userspace/zcomp` holds only the calls. The
`gpu` backend is here too: the seam is the ioctl, so its buffer ages, rectangles and errors are
tested on the host against a device that keeps the host's copy of each buffer.

**One script, one set of goldens, for the host and for QEMU.** The host plays
`goldens/session.txt` on the memory backend; zigix-os plays it on the real kernel and display and
compares pixels exactly. Neither side makes the picture the other is checked with. The demo
programs are therefore library code that both run.

**Decorations are the compositor's.** The protocol gives a client no way to move or resize its
window, and a client that drew its own title bar could draw a false one. There is no close
button: zwp has no event to ask a client to close, and cutting its connection would lose its work.

**A new window does not take the focus from another client.** Otherwise a background program could
open a window under someone's typing and read a password. Launching from a panel needs an explicit
hand-over of focus; that belongs with zpanel (Phase 6).

**Out-of-date requests are ignored; malformed ones disconnect.** A clipboard, raise or cursor
request can be honest and late, because focus or the pointer moved. A wrong size, serial of a
configure, or object id cannot.

**A destroyed buffer on screen still counts.** Its mapping lives until the window shows something
else, so the mapped-bytes limit counts it until then. Counting only live objects would let a
client map without limit by destroying each buffer after committing it.

**Commits are paced even when nothing is visible.** A client that commits again on each
`frame_done` would otherwise spin with the compositor.

**The client library copies damage from a private picture.** zui paints into one surface; each
shared buffer is brought up to date from it. The two buffers are never the same age, and zui
reports only the newest damage.
