# Mutations

`tools/mutate.py ZIG WORKDIR` breaks one check at a time (`tools/mutations.txt`) and runs the
tests. On 25 December 2026 all 52 changes were noticed; "endless" means that the tests did not
finish, because the change removed what ends a loop.

| Place | Change | Tests that failed |
|---|---|---|
| `bytes:28` | `if (n > c.left()) return error.Truncated;` → `if (n > c.left() +| 1) return error.Truncated;` | LEB128 at the edge of 64 bits, padded, and beyond |
| `bytes:74` | `if ((bits << s) >> s != bits) return error.Malformed;` → `{}` | LEB128 at the edge of 64 bits, padded, and beyond |
| `bytes:97` | `if (shift < 64 and x & 0x40 != 0)` → `if (shift < 64 and x & 0x20 != 0)` | the examples of DWARF 5, D.1.3 and 2.6.1.1 |
| `bytes:106` | `if (offset >= table.len) return null;` → `if (offset > table.len + 4096) return null;` | damaged files |
| `image:189` | `if (size > max) return error.TooLarge;` → `if (size > max +| 1000) return error.TooLarge;` | compressed sections that lie about their size |
| `image:202` | `if (out.len != size) return error.Malformed;` → `{}` | compressed sections that lie about their size |
| `image:121` | `if (addr - s.addr < s.size) return s;` → `if (addr - s.addr <= s.size) return s;` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `image:122` | `s.addr == nearest and im.sameSection(s.addr, addr)` → `s.addr <= nearest and im.sameSection(s.addr, addr)` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `image:84` | `if (im.format == .macho and !s.read and !s.write and !s.exec) continue;` → `{}` | a program starts at __TEXT and not at __PAGEZERO |
| `elf:218` | `if (index == 0 or index == 0xfff1 or index == 0xfff2) continue;` → `if (index == 0xfff2) continue;` | a program starts at __TEXT and not at __PAGEZERO |
| `elf:222` | `2, 10 => .function,` → `10 => .function, 2 => continue,` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `elf:167` | `if (sh_count > table.left() / sh_size) return error.Truncated;` → `{}` | damaged files |
| `elf:116` | `if (ph_count > table.left() / ph_size) return error.Truncated;` → `{}` | damaged files |
| `macho:225` | `s.size = @min(s.size, n - s.addr);` → `s.size = @max(s.size, n - s.addr);` | a symbol ends where the next function or symbol starts |
| `abbrev:129` | `if (code -% 1 < t.list.len)` → `if (code -% 1 <= t.list.len)` | damaged files |
| `abbrev:154` | `if (form == DW.FORM.implicit_const) try c.sleb() else 0` → `0` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `abbrev:153` | `if (attrs.items.len == attrs_max) return error.Malformed;` → `{}` | entries whose attributes take no bytes |
| `dwarf:292` | `if (n > d.work) return error.TooMuchWork;` → `{}` | tables that are read again and again are given up |
| `dwarf:426` | `if (v.isAddress()) d.address(u, v) orelse return error.Malformed else low +| v.n` → `v.n` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page; strx3 and addrx3, a function inside a function, and what an inlined call says |
| `dwarf:431` | `if (high <= low or low < d.code_start) return;` → `if (high <= low or low < d.code_start / 2) return;` | .debug_ranges, DWARF 4 section 2.17.3: offsets, a new base, and dropped functions |
| `dwarf:448` | `try d.addRange(gpa, out, base +| low, base +| high);` → `try d.addRange(gpa, out, low, high);` | .debug_ranges, DWARF 4 section 2.17.3: offsets, a new base, and dropped functions |
| `dwarf:471` | `low = base +| try c.uleb();` → `low = try c.uleb();` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `dwarf:474` | `5 => base = try c.sized(u.address_size), // base_address` → `5 => _ = try c.sized(u.address_size),` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `dwarf:616` | `if (e.children) try parents.append(gpa, at);` → `try parents.append(gpa, at);` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `dwarf:715` | `const next = e.get(.abstract_origin) orelse e.get(.specification) orelse break;` → `const next = e.get(.abstract_origin) orelse break;` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page; a reference to another unit has the size of an address in DWARF 2 |
| `dwarf:699` | `for (0..hops_max) |_| {` → `while (true) {` | endless |
| `dwarf:825` | `FORM.ref_addr => v.n = if (u.version == 2)` → `FORM.ref_addr => v.n = if (u.version == 9)` | a reference to another unit has the size of an address in DWARF 2 |
| `dwarf:814` | `FORM.strx3, FORM.addrx3 => v.n = try c.int(u24),` → `FORM.strx3, FORM.addrx3 => v.n = try c.int(u32),` | strx3 and addrx3, a function inside a function, and what an inlined call says |
| `dwarf:761` | `.discriminator = s.call_discriminator,` → `.discriminator = 0,` | strx3 and addrx3, a function inside a function, and what an inlined call says |
| `line:95` | `const i = if (t.version >= 5) file else file -% 1;` → `const i = file;` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `line:99` | `const d = if (t.version >= 5) f.dir else f.dir -% 1;` → `const d = f.dir;` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `line:177` | `if (opcode_base == 0) return error.Malformed;` → `{}` | line table headers that promise too much |
| `line:189` | `if (n > c.left()) return error.Truncated;` → `{}` | line table headers that promise too much |
| `line:188` | `if (n != 0 and format.len == 0) return error.Malformed;` → `{}` | line table headers that promise too much |
| `line:261` | `(255 - opcode_base) / line_range` → `255 / line_range` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `line:297` | `s.discriminator = 0;` → `{}` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `line:288` | `if (high > low and low >= code_start) {` → `if (high > low and low >= code_start / 2) {` | line table headers that promise too much |
| `expression:114` | `if (m.n == depth_max) return error.Malformed;` → `{}` | expressions that never end, divide by zero or use what is not there |
| `expression:158` | `if (steps > steps_max) return error.TooMuchWork;` → `{}` | endless |
| `expression:344` | `if (b.signed() == -1) break :d 0 -% a.bits;` → `{}` | expressions that never end, divide by zero or use what is not there |
| `expression:259` | `if (to < 0 or to > code.len) return error.Malformed;` → `{}` | expressions that never end, divide by zero or use what is not there |
| `cfi:147` | `.eh_frame => if (id == 0) null else std.math.sub(u64, start, id)` → `.eh_frame => if (id == 0) null else std.math.sub(u64, start + 4, id)` | unwind rows, as llvm-dwarfdump has them |
| `cfi:311` | `p.row = p.stack[p.depth];` → `p.row.rules = p.stack[p.depth].rules;` | unwind rows, as llvm-dwarfdump has them |
| `cfi:303` | `if (p.depth == remember_max) return error.Unsupported;` → `{}` | call frame instructions that compilers seldom write |
| `cfi:308` | `if (p.depth == 0) return error.Malformed;` → `{}` | damaged files |
| `cfi:339` | `if (to > pc) return true;` → `if (to >= pc) return true;` | unwind rows, as llvm-dwarfdump has them; call frame instructions that compilers seldom write |
| `cfi:238` | `p.initial = p.row;` → `{}` | call frame instructions that compilers seldom write |
| `cfi:328` | `if (s.kind == .val_offset and s.n == 1) 0 else 1` → `1` | unwind rows, as llvm-dwarfdump has them |
| `cfi:201` | `0x10 => t.addr +% c.at,` → `0x10 => t.addr,` | unwind rows, as llvm-dwarfdump has them |
| `cfi:171` | `if (cie.return_column >= column_count) return error.Unsupported;` → `{}` | damaged files |
| `compact:51` | `if (which - shared >= own.len / 4) return error.Malformed;` → `{}` | damaged files |
| `compact:28` | `if (i + 1 >= index.len / 12) return null;` → `{}` | a compact unwind table: both kinds of page, and the entry that ends it |
