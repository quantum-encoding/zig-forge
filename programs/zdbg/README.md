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

## Tests

`zig build test` compares with LLVM 21's answers for nine programs in `tests/data`, with
gdb's about four that crashed (`tools/fixtures.py` made them) and with strace's text. It reads
damaged copies, repeats the lookups with every buffer against an unreadable page, and compiles
the library without an operating system.

Larger comparisons need compilers, LLVM, gdb and strace. Those with the last two ran on
Debian 12 on both processors:

| Command | Result on 25 December 2026 |
|---|---|
| `tools/compare-symbols.py` with `llvm-symbolizer` 14 and 21 | 212,107 of 212,107 addresses the same in 58 builds with GCC and Clang; 14,923 of 14,923 with dSYMs; 80,000 of 80,000 in programs that Zig built; 39,957 of 40,000 in glibc, where the rest are functions with several names |
| `tools/compare-unwind.py` with `llvm-dwarfdump` 21 | 72,278 unwind rows of 16 programs, glibc among them: all the same |
| `tools/compare-compact.py` | The compact entry and the DWARF of the same function, at 3,076 calls: all the same |
| `tools/compare-strace.py` with strace 6.1 | Lines of 17 commands: x86_64 15,379 of 15,424 the same, and 16,045 of 16,101 with `-f`; AArch64 15,173 of 15,260 and 15,869 of 15,930. The rest: structures that `ztrace` shows as an address, and what `ps` read about processes that had changed |
| `tools/compare-gdb.py variables` with gdb 13.1 | Variables in the frames of core files of 36 builds with GCC and Clang: x86_64 3,869 of 3,936 the same, AArch64 3,702 of 3,811. The rest: empty objects, arrays whose length the compiler did not keep, objects that gdb calls synthetic, and optimized C++ on AArch64, where gdb says `argc = 65535` of a program without arguments |
| `tools/compare-gdb.py steps` | The places where the program stops, up to the first difference. `finish`: the same in all 36 builds. `next`: the same to the end in 29 (AArch64: 31), `stepi` in 22 (15), `step` in 2 (2). See below |
| `tools/compare-gdb.py places` | The addresses of breakpoints for each line and function of three programs: x86_64 3,433 of 3,624 the same; of the 191 others, 185 are in optimized C++. AArch64 3,343 of 3,624; in one build gdb puts nearly all of them at one address near the end of `main` |
| `tools/check-live.py` | Threads, `fork`, `vfork`, `exec`, signals, attaching, detaching, atomic operations, functions in assembler, core files that name devices and pipes: all checks pass on both processors, five times in a row. Repeated 25 times on each, `new_processes` and `let_go` lost no child, no program after 1,500 times `detach`, and no signal |
| `tools/fuzz.zig` | 2,370,508 damaged files on x86_64 and 5,754,713 on AArch64: no crash, the slowest took 41 ms |

`KERNEL.md` lists what `ztrace` and `zdbg` need from a kernel other than Linux.
`MUTATIONS.md` says which tests notice when the code is broken.
