# zdbg

Reads debugging information of x86_64 and AArch64 programs, ELF and Mach-O, in Zig without C
or other packages: symbols, source lines, functions and inlined calls, variables and types,
core files, and stack unwinding. With it come three tools: `zsym` tells the function and
source line of an address, `ztrace` shows the system calls of a program, and `zdbg` is a
debugger. The last two run on Linux.

The library works on bytes that the caller has read, takes the caller's allocator, and
compiles for freestanding targets. The files may be hostile: every length, count and depth
is bounded, and a damaged part does not spoil the rest.

## Library

```zig
const zdbg = @import("zdbg");

const im = try zdbg.parse(arena, file, null); // ELF or Mach-O
var s: zdbg.Symbolizer = try .init(gpa, arena, im, im, .{}); // the second one has the debug sections
defer s.deinit();
const r = try s.lookup(address, arena);
for (r.locations) |l| { // the innermost inlined function first
    // l.function, l.file, l.line, l.column, l.inlined
}

const modules = [_]zdbg.unwind.Module{try .init(arena, gpa, &im, &im, slide)};
var w: zdbg.unwind.Walker = .init(&modules, memory, registers);
var frame: ?*const zdbg.unwind.Frame = &w.frame; // where the thread is
while (frame) |f| : (frame = w.next()) { // f.registers of each caller
}
```

| Part | What it reads |
|---|---|
| `elf`, `macho` | 64-bit little-endian files; `.symtab`, `.dynsym`, `LC_SYMTAB`, `LC_FUNCTION_STARTS`; build ID, UUID, debug link; universal files |
| `image.contents` | Debug sections packed with zlib or zstd (`SHF_COMPRESSED`, `.zdebug_*`) |
| `dwarf`, `line` | DWARF 2 to 5, 32-bit and 64-bit: units, functions, inlined calls, ranges, line tables, names in other units, as `dwz` makes them |
| `cfi` | `.eh_frame` and `.debug_frame`, all instructions of DWARF 5, signed return addresses of AArch64 |
| `compact` | `__unwind_info` of Mach-O |
| `expression` | DWARF expressions, with the typed operations of DWARF 5 and their GNU forms |
| `variables` | The variables of a function, an inlined call or a block: location lists, entry values, objects in pieces; their types and values as text; paths such as `a.b->c[2]` |
| `places` | The addresses at which a line or a function begins |
| `core` | Core files of Linux: threads, registers, memory, mapped files |
| `trace`, `trace_calls` | The arguments and results of about 250 system calls as text |
| `unwind` | The walk: tables first, then frame pointers. Each frame says how it was found |

`std.debug` has parts of this for a program that prints its own stack trace. It stops where
a debugger starts: it refuses files with type units or partial units, reports an inlined
function instead of the chain of calls, looks through all functions for each address, and
checks sizes for damage only here and there.

## zsym

```
$ zsym program 0x12b1
0x12b1: square at /src/sample.c:43:9, inlined into
    sum_of_squares at /src/sample.c:50:12, inlined into
    area at /src/sample.c:58:20
```

Addresses come as arguments or on standard input, also as `SYMBOL+OFFSET`. With `--base` they
are from a run that was loaded there, `--return` is for return addresses, `--json` for
programs. It finds separate debug files by build ID, by debug link, and next to the program
as a `.dSYM`.

## ztrace

```
$ ztrace -f -e %file cat /etc/hostname
execve("/usr/bin/cat", ["cat", "/etc/hostname"], 0x7ffc5d0f1b20 /* 21 vars */) = 0
...
openat(AT_FDCWD, "/etc/hostname", O_RDONLY) = 3
+++ exited with 0 +++
```

The options are those of strace: `-f` follows children, `-e` selects calls by name or by class
(`%file`, `%network`, `%process`, `%memory`, `%signal`, `!` for all others), `-s` sets the
length of strings, `-T` shows the time in each call, `-k` the stack, `-c` counts, `-o` writes
to a file and `-p` attaches. `-R` gives a program the same addresses in each run. It needs
Linux 5.3 for `PTRACE_GET_SYSCALL_INFO`.

## zdbg

```
$ zdbg ./program
(zdbg) break crash
(zdbg) run
Breakpoint 1, crash (n=0x7fffffffea20, depth=3, seen=0x7fffffffe070) at /src/state.c:35
35	    int local = depth * 2;
(zdbg) print n->next->at
{x = -3, y = 4}
```

`zdbg -c CORE [PROGRAM]` opens a core file, `zdbg -p PID` attaches, `-e COMMAND` and `-b` run
it from a script. The commands are named as in gdb: `help` lists them. When one thread stops,
all do, and breakpoints are in the code only while the program runs. Children are let go
without breakpoints. A program that zdbg started ends with it, one that it attached to goes on
and gets the signals that were still waiting.

A core file and a program name other files. Only regular files are read, up to 4 GiB in all;
zdbg says how many of a core file's were left out for that.

## Tests and details

`zig build test` runs the tests.

- [How it is tested, and against what](docs/TESTING.md)

## Not supported

- 32-bit and big-endian files; other processors.
- Split DWARF (`.dwo`, `.dwp`), supplementary files of `dwz -m`, `.gnu_debugdata`.
- Debugging information in object files: neither `.o` files, which need relocation, nor the
  ones a Mach-O program refers to when it has no dSYM.
- Expressions beyond paths to a value: no arithmetic, no calls, no casts. `set` writes whole
  numbers into memory, not into registers.
- Conditions of breakpoints, watchpoints, following a child, 32-bit programs, attaching to a
  process whose first thread has ended.
- Thread-local variables of libraries; those of the program are found on x86_64. On AArch64
  Linux neither GCC nor Clang records where they are.
- The frames of functions that ended by calling another one, which gdb adds.
- `ztrace` shows some structures as an address: netlink messages, `statfs`, capabilities.
- Demangling. Both the source name and the linker name are given.
- Compact unwind describes a function after its prologue. At another instruction the caller
  can be wrong, as it is for every reader of that format.
- arm64e's compact mode for signed return addresses.

### Where `step` differs from gdb

zdbg stops inside an inlined call that begins on the same line, enters constructors that the
compiler wrote (`= default`), stops where Clang says that the prologue ends, and in optimized
code sometimes finds other rows of a line worth a stop. In a program with standard library
debugging information, `step` therefore soon goes another way through it than gdb.
