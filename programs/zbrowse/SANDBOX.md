# The page process

**Status: a plan. None of it is built.** Until it is, everything runs in one process, so do not open
sites you do not trust.

A web page is a large pile of input from a stranger, read by a lot of code. This plan puts that code
in a process that can reach nothing, so that a fault in it costs a page and not the computer.

## Who does what

| | parent | page process |
|---|---|---|
| does | window, address bar, files, clipboard, fetching, TLS, the address rules | HTML, CSS, SVG, fonts and pictures: reading, layout, drawing, `check`, `tree` |
| may touch | what the user's account may | two handles given at its start: a socket pair and shared memory |
| never does | decode anything from a page | open a file, connect, start a program, reach the window server, keychain or clipboard |

- One page process for each page load. Nothing carries over from one page to the next. The window may
  keep a spare one ready.
- It is the same executable, started again. It gets an empty environment, no terminal, and no open
  files but its two handles (`POSIX_SPAWN_CLOEXEC_DEFAULT` closes the rest). Its output streams go
  to `/dev/null`.
- It confines itself before it reads the first byte from the parent, says that it has, and only then
  is sent a page. The fonts it needs are built in or come through shared memory.
- There are no cookies or passwords. If there ever are, the page process will not see them.
- Fetching moves to a process of its own later, as HTTP and TLS replies are from strangers too. The
  messages do not change.

## Confinement on macOS

| way | supported | for a command-line program | will it last |
|---|---|---|---|
| `sandbox_init` with rules of our own | no: deprecated since 10.8, and the rule language is undocumented | yes: no signing, no bundle | no promise, but Chromium's page processes use the same family of calls |
| App Sandbox | yes | badly: needs signing, and a child has its parent's sandbox | yes |
| Enhanced Security helper extension, macOS 26 | yes, and made for data from strangers | no: needs an app bundle and Swift | yes |
| a virtual machine | yes | too heavy for `shot` | yes |

The choice is `sandbox_init` with `(deny default)`, behind one function, `confine()`, so that it can
be replaced. **It fails closed: when confinement cannot be had, no page is read.** The helper
extension is the way on if zbrowse becomes an app.

Tried on macOS 27.4 with a small program:

- Allowed before `(deny default)` and refused after it: opening files to read and to write,
  connecting, `fork`, looking up the window server, keychain and clipboard services.
- Refused after it, and not tried before: running a program, signalling the parent.
- Still allowed: memory, threads, and the two handles. That is all a page process needs.
- Still allowed and to be closed: `socket()` itself. `(deny system-socket)`, together with a list of
  allowed system calls, refused it. The list needs work: with the short one tried, the program could
  not exit cleanly.
- `sandbox_init` inside another sandbox is refused with "Operation not permitted", even when the
  outer one allows everything.

### Already inside a sandbox

Agents are often run in one, and then ours cannot start.

- The folder or `localhost` address the agent names still runs, unconfined by us, with a warning.
  Nothing is loaded from anywhere else, and what was left out is listed as a gap.
- Any other address is refused, and the message says why. There is no flag to override it.
- Later, and not before it has been agreed: a small helper outside the sandbox, started by launchd
  and never by the agent, that does the confined page work. It is itself a way out of the caller's
  sandbox, so it must take an address and give back a picture or findings, and nothing else.

## What crosses

Every message from the page process counts as hostile. The parent's reader is fuzzed on its own.

- **Frames.** A fixed header (kind, length), fixed little-endian fields, no pointers, a greatest
  length for each kind, and a greatest number waiting. A malformed, oversized or unexpected message
  ends the page process.
- **Pixels.** Shared memory of a size the parent sets. The parent copies out the rectangle it asked
  for and takes no size, stride or offset from the page process. PNG files are written by the parent.
- **Fetches.** The page process asks for an address. The parent applies today's rules: `http` and
  `https` only, and a public page cannot reach local or private addresses, by redirect either.
- **Clicks.** The parent sends the click; the page process answers with an address. An address that
  answers no click is dropped. The address bar shows where the window really goes.
- **Text.** Control and direction characters are removed. The clipboard is written only after the
  user's own copy command.
- **Text for agents.** It stays marked as the page's in every form of output: between « and » in
  text, and under keys that start with `page_` in JSON. That covers class names, addresses and
  everything else a page can choose. The parent does the marking, not the page process.

## Limits

| | limit | how |
|---|---|---|
| memory | 1 GB | the parent reads the process's footprint every 100 ms (0.1 ms each) and ends it. macOS refused both `setrlimit` limits on memory that were tried. A quick page can go over for a moment |
| processor time | 10 s for commands | `RLIMIT_CPU`, which works, and a clock in the parent for a process that waits |
| in the window | "Stop" or "Wait" after 5 s | the window has its own process, so it never stops answering |

When a page process ends early, the window, address and history stay. The page's place says "This
page stopped", why, and offers Reload; nothing is tried again by itself. Commands exit with 4,
"cannot be judged", which is never a pass.

Expected cost: about 13 ms a run (3.5 ms to start a process and 9 ms to confine it, on a busy
8-core Mac). `shot` of a small page took 47 ms and `check` 9 ms without it.

## Tests that try to get out

`zbrowse self-test` runs them on the installed program, so that they can be repeated after every
macOS update. Each attempt is made twice: **before confinement it must succeed, and after it must
fail.** An attempt that fails before proves nothing, and counts as a failed test.

1. Read `/etc/hosts` and a file in the home folder; write to the temporary folder; list a folder.
2. Make a socket; connect to a local server the test runs; look up a name.
3. Run a program; `fork`; signal the parent; read another process's memory or arguments.
4. Look up the window server, keychain, clipboard, launch services and notification services.
5. Find an environment variable, a terminal, or an open file other than the two handles.
6. Go over the memory and time limits; close the handles; ask to be confined more loosely.

Then a page process that lies: messages cut short, too long, out of order and too many; false sizes;
addresses nobody clicked; requests for `localhost` from a public page; silence; and death in the
middle of a message. The parent must stay up and say what happened.

And where confinement cannot be had: nothing is loaded, and the exit code is not 0.

## Other systems

- **Linux:** `no_new_privs`, a seccomp list of allowed calls, and Landlock. These can be used inside
  another sandbox, and memory limits work.
- **Zigix:** needs a way to start a process with only the handles given to it, shared memory, a list
  of allowed system calls for a process, and a limit on its memory. Which of these exist is still to
  be asked.

## What it does not stop

A fault in the macOS kernel or in its sandbox. A page that takes over its own process can also lie
about itself, in its picture and in its own `check` results.

## Order of work

1. `confine()`, the page process and the messages, with `shot`, `check`, `tree` and `diff` on them.
2. `self-test`, the lying page process and the fuzzing of the parent's reader, in the same change.
3. The window.
4. Fetching in a process of its own.
5. A proposal for the helper outside the sandbox.
