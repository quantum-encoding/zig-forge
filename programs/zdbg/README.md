# zdbg

Reads debugging information of x86_64 and AArch64 programs, ELF and Mach-O, in Zig without C
or other packages: symbols, source lines, functions and inlined calls, and stack unwinding.
With it comes `zsym`, which tells the function and source line of an address.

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
while (w.next()) |frame| { // frame.registers of each caller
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

## Not supported

- 32-bit and big-endian files; other processors.
- Split DWARF (`.dwo`, `.dwp`), supplementary files of `dwz -m`, `.gnu_debugdata`.
- Debugging information in object files: neither `.o` files, which need relocation, nor the
  ones a Mach-O program refers to when it has no dSYM.
- Demangling. Both the source name and the linker name are given.
- Compact unwind describes a function after its prologue. At another instruction the caller
  can be wrong, as it is for every reader of that format.
- arm64e's compact mode for signed return addresses.

## Tests

`zig build test` compares with LLVM 21's answers for nine programs in `tests/data`
(`tools/fixtures.py` made them), reads damaged copies, repeats the lookups with every buffer
against an unreadable page, and compiles the library without an operating system.

Larger comparisons need compilers and LLVM:

| Command | Result on 25 December 2026 |
|---|---|
| `tools/compare-symbols.py` with `llvm-symbolizer` 14 and 21 | 212,107 of 212,107 addresses the same in 58 builds with GCC and Clang; 14,923 of 14,923 with dSYMs; 80,000 of 80,000 in programs that Zig built; 39,957 of 40,000 in glibc, where the rest are functions with several names |
| `tools/compare-unwind.py` with `llvm-dwarfdump` 21 | 72,278 unwind rows of 16 programs, glibc among them: all the same |
| `tools/compare-compact.py` | The compact entry and the DWARF of the same function, at 3,076 calls: all the same |
| `tools/fuzz.zig` | 404,666 damaged files with four seeds: no crash, the slowest took 8 ms |

`MUTATIONS.md` says which tests notice when the code is broken.
