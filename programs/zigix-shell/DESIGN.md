# Design

```
text -> parser -> ast -> shell (runs it) -> expand (words) -> utils, builtins, or fork and exec
                                 |-> jobs (process groups, the terminal)
startup: command line, environment, where commands come from
edit, history, complete: the interactive side
posix: the only file that calls the operating system
```

- **`sys.zig`** is the boundary: a table of functions and the numbers that differ between systems.
  Nothing else in the core knows an operating system, so it compiles for freestanding targets and
  the fuzzer runs whole scripts on a system that does nothing. Signal handlers only set flags.
- **`parser.zig`** reads one complete command at a time and is one recursive descent with the
  tokenizer inside it, because in the shell language what a character means depends on where the
  parser is: aliases, here-documents and `$(...)` cannot be tokenized ahead. `$(...)` is parsed when
  it is read, not kept as text, except where an alias may change it before it runs.
- **`ast.zig`**: a program is one arena with a reference count; a function keeps its program alive.
- **`expand.zig`** makes segments that remember whether they were quoted, literal or to be split.
  Splitting and pathname expansion work on those, so no character is reserved as a marker.
- **`shell.zig`** walks the tree. `break`, `continue`, `return`, `exit` and failures are Zig errors.
  `set -e` is held back by a count of the tested contexts around the command.
- **`mem.zig`**: words live on a stack allocator, released when the command ends. A guard compares
  the depth of the native stack with a budget wherever recursion follows the input.
- **`jobs.zig`** has one place that waits. Both parent and child set the process group and give
  away the terminal, since either may run first. Signals are blocked from the fork until the child
  has its own actions, so that a key typed at once is not lost.
- **`edit.zig`** redraws the whole line for every key that is not a plain addition at the end. The
  layout is computed by the same rules as the terminal's, wide characters and margins included,
  and tested against an emulator of it.

## For Zigix

The binary makes system calls directly: `wait4`, `getrusage`, `statx`, `faccessat2`, `ppoll`,
`prlimit64`, `rt_sigsuspend`, `dup3`, `pipe2`, `getdents64` and the terminal `ioctl`s are the less
common ones. It needs no libc and no start-up files.
