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

**The pictures are kept over one colour, and checked with the light as well.** A soft light with its pattern does not
compress: thirty screens of it are 14 MB. The PNGs in `goldens/` have the ground that zcomp uses without memory for the
light, and two small ones show the light alone. `goldens/shown.txt` has the hashes, and no pictures, of the same frames as
a display shows them, light and all: that is what the guest's display is compared with.

**Decorations are the compositor's.** The protocol gives a client no way to move or resize its
window, and a client that drew its own title bar could draw a false one.

**Closing asks; ending is the user's act.** A client may have work to save, so the close button
only asks. The answer separates a client that is asking about that work from one that hangs: only
the latter is offered up to be ended by a click. A client that answers and then stays would
otherwise be impossible to close, so holding the button ends it; three seconds, with a warning,
is hard to do by accident. zcomp closes the connection and does not kill the process: it knows only
a pid from connect time, which may name another process by now.

**A new window does not take the focus from another client.** Otherwise a background program could
open a window under someone's typing and read a password. The program the
user just started from the panel is the exception (`panel_launch`). The panel names the process it
made, and the kernel says which process a connection is from, so there is no token that another
program could copy. It holds for one window, for ten seconds, and only while the user presses
nothing: a key or button that goes down in between was meant for something else.

**The window in use may pass its keyboard on, to a child.** A terminal opened from the file browser
would otherwise appear behind it. A client has nothing to give away but what it has, so it must have
the keyboard both when it names the child and when the child's window comes, and it must name it for a
key or click of its own, one for each. A process id may be another process's by then; so the parent is
looked at too, as the kernel has it when the child connects.

**Pasting is a key, not a request.** Any program in front of the user could otherwise read what was
copied elsewhere, a password perhaps, at the next key they press. The compositor knows the three
ways to paste by key and lets the program that got the key read once. A "Paste" in a menu needs
the user to press one of them; if that is ever too little, the compositor has to draw the button.

**The Super key by itself opens the panel's menu, and no program sees it.** Terminals and toolkits
use it only together with other keys, and then it reaches them as a modifier.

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

**The panel is a connection, not a request.** All programs of a session run as one user, so
neither a uid nor a name tells the panel from a program that says it is one. The process that
starts the session makes the panel's connection and hands over both ends; nobody else can come by
it. So the protocol needs no "make me the panel", and there is nothing to race for at the start.

**A menu is the panel's own window, grown.** It covers the output while a menu or a question is
open, see-through where nothing is drawn. So a click anywhere else closes the menu and reaches no
window, a question can dim the screen, and the protocol needs no popups.

**What is in the bar and how it looks are apart.** `bar/model.zig` has the programs, windows, clock and
ways out, and what a click on each does; it knows no places and no colours. A style puts them in places and
draws them, and nothing else: the menu, the questions, the keys and what a screen reader is told are
`panel.zig`'s and the same for every style. So a style cannot behave otherwise than another, and a new one is
one file and a line in the list in `bar/style.zig`.

**A program's name is its own word.** The panel groups windows by what each client called itself. A program can
say it is another and get that one's icon, as it can take its title; nothing but the icon follows from it.

**The dock keeps its height free of other windows.** It could float over a maximised window, but it would cover that
window's last rows: a terminal's prompt, a program's status line and buttons, which nothing can scroll into sight. Hiding
the dock until the pointer comes to the edge would give the rows back at the price of a bar that is not seen. So a
maximised window ends above the dock; who wants the 52 pixels more has the taskbar. A window that is moved there by hand
lies under the dock and can be seen and clicked beside it.

**The theme is told by name.** The compositor has the setting, and one event reaches every program that is open. It
carries a name and no colours: a list of colours on the wire would have to grow with every new use of one, and a program
of another version would have to guess.

**The window in use has the wider line, and no window moves for it.** The border has the room of the wider line always;
the thinner one is drawn against the content, and the background shows outside of it.

**The login screen has the light of the system's start.** Its background is the theme's `[login]`, by the rule that the
boot picture is drawn with (no grain, 2048 pieces from the middle to a corner), so that nothing behind the form changes when
one follows the other. The seat's questions have it, too. The desktop's own light comes with the session.

**With a menu open no click is a window's.** `panelTakes` says where a click is the panel's: the bar, and all of the screen
while a menu or a question is open, though the windows can be seen beside it. Who offers places for a click goes by that.

**The login screen's first frame has its window.** With only the background to show, what was on the display before is better:
the picture of the system's start, or the login screen that this one follows. So a kiosk presents nothing until its window is
there, and after 20 seconds without one the background. Whoever starts it can tell by the first frame that it works.

**The way to the command line is a button and a key.** The button only asks the service, which may refuse: a program that drives
the pointer could press it. Its label names the key, which the system sees before any program does.

**A session's windows are asked one after another.** All at once would be quicker, and would leave the user with a question in
each window after the first Cancel. The bar ends the session only when zcomp has said that none is left. So no click can end it
over a question: a second "Log out" shows that question again, and offers "End all" beside it, with Cancel for Enter. So a
program that always asks, always says no or opens window after window cannot keep the session. What does end it at once are the key for that, Ctrl+Alt+Backspace,
and the machine's own button; a program that can lose something keeps it for these.
