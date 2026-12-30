# How zdbg is tested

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
