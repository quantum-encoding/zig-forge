# The serial console as a terminal

Zigix's console (fd 0-2 of every process, the UART on aarch64, COM1 and the
PS/2 keyboard on x86_64) is a Linux-style terminal: a line discipline with
canonical and raw modes, echo, signals, VMIN/VTIME, and the terminal ioctls.
Programs written for Linux terminals — a shell's line editor, `zig-tui`'s
full-screen interface — run on it unchanged.

## Where it lives

| file | what |
|---|---|
| `kernel/tty/ldisc.zig` | the line discipline, shared by both kernels; no locks, hardware or processes; unit tests run on the host (`zig test kernel/tty/ldisc.zig`) |
| `kernel/arch/aarch64/tty.zig` | aarch64: the console's state and lock, the receive path from `uart.zig`, read/readv/poll, the ioctls |
| `kernel/drivers/tty.zig` | x86_64: the same over COM1 and the PS/2 keyboard (the kernel lock serializes it) |
| `userspace/zinit/main.zig` `[tty-test]` | boot self-test: the calls a full-screen program makes, typed input simulated with TIOCSTI, echo measured with TIOCGICOUNT |
| `tools/tty-drive.py` | host driver: `zig-tui --demo` on Zigix over the serial console, screens compared with Linux running the same binary |

## What a program gets

- `TCGETS`, `TCSETS`, `TCSETSW`, `TCSETSF` (the 36-byte `struct termios`), `TCFLSH`, `TCSBRK`
  (drain: output is never queued), `TIOCGPGRP`, `TIOCSPGRP`, `TIOCGWINSZ`, `TIOCSWINSZ`,
  `FIONREAD`, `TIOCOUTQ`, `TIOCSTI` (root), `TIOCGICOUNT` (rx, tx). Anything else: `ENOTTY`, as
  on any file that is not a terminal.
- Canonical mode: one line per read; ERASE (DEL), WERASE (^W), KILL (^U), EOF (^D), EOL, EOL2,
  LNEXT (^V), REPRINT (^R); echo with ECHOCTL (`^C`), ECHOE, ECHOK, ECHOKE, ECHONL; erase
  takes a whole UTF-8 character under IUTF8 and a tab's real width.
- Raw mode: VMIN/VTIME as on Linux (including the inter-byte timer), `poll` readiness that
  agrees with `read`, O_NONBLOCK.
- ISIG: ^C, ^\, ^Z send SIGINT, SIGQUIT, SIGTSTP to the foreground group and flush the line.
- OPOST: ONLCR, OCRNL, ONOCR, ONLRET, OLCUC.

## Decisions

One line each: the question, the choice, why.

- Where the line discipline lives: one arch-independent module and a thin driver per
  architecture. Why: one behaviour on both kernels, unit tests on the host, and small hunks
  in the files other work is changing (`syscall.zig`, `syscall_table.zig`).
- Default settings: Linux's `tty_std_termios` (canonical, echo, ISIG, ICRNL, OPOST ONLCR) at
  B115200 CS8 CREAD CLOCAL, with IUTF8 and without IXON. Why: what programs expect of a Linux
  terminal; IXON is left off because flow control is not provided (below).
- Flow control (IXON, IXOFF, TCXONC): not provided; ^S and ^Q are data. Why: output goes to
  the UART as it is written, so stopping it would mean making writers sleep; nothing needs it.
- Window size of a serial line: 0 rows, 0 columns until set, as Linux reports for a serial
  port. Why: the kernel cannot know the size of the terminal at the other end; a made-up
  80x24 draws wrongly on any other size.
- Who sets it: `zlogin`, after a login, when no size is set: it moves the cursor to 999;999,
  asks for its position (`ESC [ 6 n`) and sets the answer with TIOCSWINSZ; a terminal that
  does not answer within a second leaves it unset. Why: what systemd does for serial
  consoles; the user gets the real size without a command.
- TIOCSWINSZ with a new size sends SIGWINCH to the foreground group; SIGWINCH and SIGURG are
  ignored by default. Why: Linux; before this, SIGWINCH's default action ended the process.
- Who echoes: the kernel, in canonical mode. `zsh` edits its own command line, so it turns
  canonical mode and echo off while a line is typed and puts the saved settings back before
  running a command (what readline does). `zlogin` puts the line in a sane canonical state at
  each `login:` (what getty does) and lets the kernel echo and edit the user name.
- TIOCSTI: provided, for root only. Why: the self-test types into the console with it;
  typing into a terminal as another user is a known privilege escalation (Linux with
  `dev.tty.legacy_tiocsti=0` refuses it without CAP_SYS_ADMIN).
- TIOCSPGRP: the group must exist (ESRCH), and a caller that is not root may only name a group
  with a process of its own user in it (EPERM). Why: the foreground group receives every
  signal typed on the console, and any process could aim them at any group; Linux requires
  a group in the caller's session, and there are no sessions yet.
- TIOCGICOUNT tx: bytes the terminal sent (what processes wrote, after OPOST, and echo), not
  kernel log lines. Why: the self-test measures echo with it, as on Linux.
- The x86_64 kernel log's command channel (`>help` typed on the console): sees input only in
  canonical mode and never takes it away. Why: it swallowed the Enter after any `>` typed (a
  shell redirection, a `>` in zig-tui) and ran it as a kernel command.
- Readers waiting on the console: up to 16 listed, all woken when input arrives; past that, a
  reader re-checks every tick. Why: the single `waiting_pid` woke only the last reader.
- VMIN 0 / VTIME > 0 needs the tick a read started at across its replays: kept in the
  process's poll bookkeeping fields (`poll_sig`, `poll_deadline`). Why: no new process
  fields; a process waits in one call at a time.
- readv on the console: one terminal read into the first non-empty buffer. Why: a terminal
  read returns one line or what is there; musl's stdio reads stdin with readv.
- Echo is sent under the console lock (aarch64: the UART TX lock nests inside it); what
  processes write is processed under the lock and sent after it. Why: echo is a few bytes;
  a 4 KiB frame must not hold interrupts off while the UART drains.
- aarch64 signal handlers return to the caller's `sa_restorer` when SA_RESTORER is set. Why:
  the trampoline the kernel wrote on the user stack faults (the stack is not executable), so
  every handler, zig-tui's SIGWINCH handler included, crashed its process on return; every C
  library and Zig's std pass a restorer.
- aarch64 epoll: the debug lines printed on every epoll block and wake are gone. Why: they
  went to the console in the middle of whatever a program was drawing.
- x86_64 `[mmap] pid=` debug lines (every anonymous mapping) are gone, and the network
  poller's `poll_alive` heartbeat is trace level (compiled out by default). Why: both landed
  in the middle of zig-tui's screen on x86_64 and failed the comparison with Linux.
- x86_64 init: read whole into a 1 MiB buffer (was 64 KiB), and a file that does not fit is
  refused instead of loaded cut short. Why: zinit with this test passed 64 KiB and failed
  to start (`create_failed`, halt).
- Host driver transport: QEMU's serial on a local TCP socket (`server=on,wait=on`), firmware
  variables opened `snapshot=on`. Why: no socket file or variables copy to clean up, and no
  output is lost before the driver connects.
- The oracle: the same zig-tui binary on Linux, in a 24x80 pseudo-terminal; on an arm64 host
  the x86_64 binary runs through `qemu-x86_64` (qemu-user takes the word after the binary as
  argv[0]; Rosetta refuses the static binary). Why: Linux's behaviour is the reference, and
  under qemu-user the system calls still go to Linux.
- The emulator answers a cursor-position request (zlogin's measurement) and not DECRQM
  (zig-tui's synchronized-output probe), in both runs. Why: like a terminal without mode
  2026; the same answers on both sides keep the byte streams comparable.
- When a screen is taken: after 3 s with no output following the keys of a step. Why: the
  demo's agent streams with gaps of at most 120 ms; Zigix under emulation is slower.
- The emulator is strict: a sequence it does not know, an autowrap, a stray C0/C1 byte are
  reported. Why: zig-tui never relies on them, so any of them is a defect somewhere.

## Not provided yet

- Pseudo-terminals (`/dev/ptmx`): an SSH session (zsshd) has no terminal.
- Sessions and controlling terminals: TIOCSCTTY, TIOCNOTTY, TIOCGSID, SIGTTIN/SIGTTOU for
  background groups, hang-up. Every process shares the one console.
- `termios2` (TCGETS2, arbitrary baud rates), TCXONC, ECHOPRT, parity and break handling.
- A signal ends a sleeping call with EINTR when a handler without SA_RESTART is about to
  run (kernel-wide since 2026-12-15, checked for a pipe `read` and `nanosleep`); a read from
  the console has not been checked for it specifically.
- Kernel diagnostics still go to the console at run time: `[execve]` and `[fs]` lines on
  every exec, `[exit]` lines on every exit, `[rq] ... stole` on aarch64. They land outside a
  full-screen program while it only reads and draws, and inside it as soon as it runs
  something; they belong in the kernel log ring, not on the terminal.
