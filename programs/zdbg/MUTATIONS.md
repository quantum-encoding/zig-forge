# Mutations

`tools/mutate.py ZIG WORKDIR` breaks one check at a time (`tools/mutations.txt`) and runs the
tests, or `tools/check-live.py` for what only runs with a process under it. On 25 and 26
December 2026 all 109 changes were noticed; "endless" means that the tests did not
finish, because the change removed what ends a loop. They ran on x86_64, but for the one about
`nan`: an x86 processor takes such a number for a NaN by itself, so that only the tests on
another one notice it.

| Place | Change | Tests that failed |
|---|---|---|
| `bytes:28` | `if (n > c.left()) return error.Truncated;` → `if (n > c.left() +| 1) return error.Truncated;` | LEB128 at the edge of 64 bits, padded, and beyond |
| `bytes:74` | `if ((bits << s) >> s != bits) return error.Malformed;` → `{}` | LEB128 at the edge of 64 bits, padded, and beyond |
| `bytes:97` | `if (shift < 64 and x & 0x40 != 0)` → `if (shift < 64 and x & 0x20 != 0)` | the examples of DWARF 5, D.1.3 and 2.6.1.1 |
| `bytes:106` | `if (offset >= table.len) return null;` → `if (offset > table.len + 4096) return null;` | damaged files |
| `image:191` | `if (size > max) return error.TooLarge;` → `if (size > max +| 1000) return error.TooLarge;` | compressed sections that lie about their size |
| `image:204` | `if (out.len != size) return error.Malformed;` → `{}` | compressed sections that lie about their size |
| `image:123` | `if (addr - s.addr < s.size) return s;` → `if (addr - s.addr <= s.size) return s;` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `image:124` | `s.addr == nearest and im.sameSection(s.addr, addr)` → `s.addr <= nearest and im.sameSection(s.addr, addr)` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `image:86` | `if (im.format == .macho and !s.read and !s.write and !s.exec) continue;` → `{}` | a program starts at __TEXT and not at __PAGEZERO |
| `elf:222` | `if (index == 0 or index == 0xfff1 or index == 0xfff2) continue;` → `if (index == 0xfff2) continue;` | a program starts at __TEXT and not at __PAGEZERO |
| `elf:226` | `2, 10 => .function,` → `10 => .function, 2 => continue,` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page; the variables of crashed programs, as gdb has them |
| `elf:171` | `if (sh_count > table.left() / sh_size) return error.Truncated;` → `{}` | damaged files |
| `elf:117` | `if (ph_count > table.left() / ph_size) return error.Truncated;` → `{}` | damaged files |
| `macho:225` | `s.size = @min(s.size, n - s.addr);` → `s.size = @max(s.size, n - s.addr);` | a symbol ends where the next function or symbol starts |
| `abbrev:138` | `if (code -% 1 < t.list.len)` → `if (code -% 1 <= t.list.len)` | damaged files |
| `abbrev:163` | `if (form == DW.FORM.implicit_const) try c.sleb() else 0` → `0` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page; the variables of crashed programs, as gdb has them; paths to values, and the names of types; where to stop for a line or a function, as gdb has it |
| `abbrev:162` | `if (attrs.items.len == attrs_max) return error.Malformed;` → `{}` | entries whose attributes take no bytes |
| `dwarf:329` | `if (n > d.work) return error.TooMuchWork;` → `{}` | tables that are read again and again are given up |
| `dwarf:463` | `if (v.isAddress()) d.address(u, v) orelse return error.Malformed else low +| v.n` → `v.n` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page; strx3 and addrx3, a function inside a function, and what an inlined call says; .debug_loc, DWARF 4 section 2.6.2, and how arrays are written; the variables of crashed programs, as gdb has them; paths to values, and the names of types; where to stop for a line or a function, as gdb has it; behind the prologue, where Clang says it ends |
| `dwarf:468` | `if (high <= low or low < d.code_start) return;` → `if (high <= low or low < d.code_start / 2) return;` | .debug_ranges, DWARF 4 section 2.17.3: offsets, a new base, and dropped functions |
| `dwarf:485` | `try d.addRange(gpa, out, base +| low, base +| high);` → `try d.addRange(gpa, out, low, high);` | .debug_ranges, DWARF 4 section 2.17.3: offsets, a new base, and dropped functions |
| `dwarf:508` | `low = base +| try c.uleb();` → `low = try c.uleb();` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page; where to stop for a line or a function, as gdb has it |
| `dwarf:511` | `5 => base = try c.sized(u.address_size), // base_address` → `5 => _ = try c.sized(u.address_size),` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `dwarf:654` | `if (e.children) try parents.append(gpa, at);` → `try parents.append(gpa, at);` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page; where to stop for a line or a function, as gdb has it |
| `dwarf:753` | `const next = e.get(.abstract_origin) orelse e.get(.specification) orelse break;` → `const next = e.get(.abstract_origin) orelse break;` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page; a reference to another unit has the size of an address in DWARF 2 |
| `dwarf:737` | `for (0..hops_max) |_| {` → `while (true) {` | endless |
| `dwarf:863` | `FORM.ref_addr => v.n = if (u.version == 2)` → `FORM.ref_addr => v.n = if (u.version == 9)` | a reference to another unit has the size of an address in DWARF 2 |
| `dwarf:852` | `FORM.strx3, FORM.addrx3 => v.n = try c.int(u24),` → `FORM.strx3, FORM.addrx3 => v.n = try c.int(u32),` | strx3 and addrx3, a function inside a function, and what an inlined call says |
| `dwarf:799` | `.discriminator = s.call_discriminator,` → `.discriminator = 0,` | strx3 and addrx3, a function inside a function, and what an inlined call says |
| `line:108` | `const i = if (t.version >= 5) file else file -% 1;` → `const i = file;` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `line:112` | `const d = if (t.version >= 5) f.dir else f.dir -% 1;` → `const d = f.dir;` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `line:190` | `if (opcode_base == 0) return error.Malformed;` → `{}` | line table headers that promise too much |
| `line:202` | `if (n > c.left()) return error.Truncated;` → `{}` | line table headers that promise too much |
| `line:201` | `if (n != 0 and format.len == 0) return error.Malformed;` → `{}` | line table headers that promise too much |
| `line:274` | `(255 - opcode_base) / line_range` → `255 / line_range` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page; where to stop for a line or a function, as gdb has it; behind the prologue, where Clang says it ends |
| `line:310` | `s.discriminator = 0;` → `{}` | functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them; the same with every allocation and file against an unreadable page |
| `line:301` | `if (high > low and low >= code_start) {` → `if (high > low and low >= code_start / 2) {` | line table headers that promise too much |
| `expression:114` | `if (m.n == depth_max) return error.Malformed;` → `{}` | expressions that never end, divide by zero or use what is not there |
| `expression:158` | `if (steps > steps_max) return error.TooMuchWork;` → `{}` | endless |
| `expression:344` | `if (b.signed() == -1) break :d 0 -% a.bits;` → `{}` | expressions that never end, divide by zero or use what is not there |
| `expression:259` | `if (to < 0 or to > code.len) return error.Malformed;` → `{}` | expressions that never end, divide by zero or use what is not there |
| `cfi:147` | `.eh_frame => if (id == 0) null else std.math.sub(u64, start, id)` → `.eh_frame => if (id == 0) null else std.math.sub(u64, start + 4, id)` | unwind rows, as llvm-dwarfdump has them; the variables of crashed programs, as gdb has them; paths to values, and the names of types |
| `cfi:311` | `p.row = p.stack[p.depth];` → `p.row.rules = p.stack[p.depth].rules;` | unwind rows, as llvm-dwarfdump has them |
| `cfi:303` | `if (p.depth == remember_max) return error.Unsupported;` → `{}` | call frame instructions that compilers seldom write |
| `cfi:308` | `if (p.depth == 0) return error.Malformed;` → `{}` | damaged files |
| `cfi:339` | `if (to > pc) return true;` → `if (to >= pc) return true;` | unwind rows, as llvm-dwarfdump has them; call frame instructions that compilers seldom write |
| `cfi:238` | `p.initial = p.row;` → `{}` | call frame instructions that compilers seldom write |
| `cfi:328` | `if (s.kind == .val_offset and s.n == 1) 0 else 1` → `1` | unwind rows, as llvm-dwarfdump has them |
| `cfi:201` | `0x10 => t.addr +% c.at,` → `0x10 => t.addr,` | unwind rows, as llvm-dwarfdump has them; the linkage table of AArch64, which has no unwind rows; the variables of crashed programs, as gdb has them; paths to values, and the names of types |
| `cfi:171` | `if (cie.return_column >= column_count) return error.Unsupported;` → `{}` | call frame instructions that compilers seldom write |
| `compact:51` | `if (which - shared >= own.len / 4) return error.Malformed;` → `{}` | a compact unwind table: both kinds of page, and the entry that ends it |
| `compact:28` | `if (i + 1 >= index.len / 12) return null;` → `{}` | a compact unwind table: both kinds of page, and the entry that ends it |
| `variables:209` | `if (low == 0 and high == 0) return null;` → `if (low == 0) return null;` | .debug_loc, DWARF 4 section 2.6.2, and how arrays are written |
| `variables:215` | `if (pc >= base +% low and pc < base +% high) return code;` → `if (pc >= base +% low and pc <= base +% high) return code;` | .debug_loc, DWARF 4 section 2.6.2, and how arrays are written |
| `variables:267` | `if (kind == 5) default = code else if (pc >= low and pc < high) return code;` → `if (kind == 5) default = code else if (pc >= low) return code;` | the variables of crashed programs, as gdb has them |
| `variables:567` | `if (size > object_max) return error.TooLarge;` → `{}` | .debug_loc, DWARF 4 section 2.6.2, and how arrays are written |
| `variables:677` | `out[n] = x +% 1 -% (e.number(.lower_bound) orelse 0);` → `out[n] = x;` | the variables of crashed programs, as gdb has them |
| `variables:770` | `const shift: u7 = @intCast(128 - bits);` → `const shift: u7 = @intCast(127 - bits);` | the variables of crashed programs, as gdb has them; paths to values, and the names of types |
| `variables:764` | `const mask = if (v.bits == 128) std.math.maxInt(u128) else (@as(u128, 1) << @intCast(v.bits)) - 1;` → `const mask: u128 = std.math.maxInt(u128);` | the variables of crashed programs, as gdb has them |
| `variables:1149` | `offset +%= bit / 8;` → `{}` | the variables of crashed programs, as gdb has them |
| `variables:1326` | `if (p.depth > 32) return error.NotAnExpression;` → `{}` | paths to values, and the names of types |
| `variables:1071` | `if (p.looks < k * size) return n;` → `{}` | damaged core files, and variables of damaged programs |
| `variables:1211` | `if (v.place == .bytes and i < 0) return error.Unavailable;` → `{}` | paths to values, and the names of types |
| `variables:733` | `if (out.len > x.b.len) return .gone;` → `{}` | damaged files |
| `variables:1009` | `if (inner.len == 0 and t.size == 1 and` → `if (t.size == 1 and` | .debug_loc, DWARF 4 section 2.6.2, and how arrays are written |
| `variables:1035` | `if (same < 10) {` → `if (same < 11) {` | .debug_loc, DWARF 4 section 2.6.2, and how arrays are written |
| `variables:952` | `if (rest != 0) try w.print(" | unknown` → `if (rest == 0) try w.print(" | unknown` | the variables of crashed programs, as gdb has them |
| `variables:463` | `if (!origins.contains(e.at))` → `if (true)` | the variables of crashed programs, as gdb has them |
| `core:61` | `if (addr - s.addr < s.data.len) s else null` → `s` | endless |
| `core:109` | `if (n.desc.len < 112 + size) continue;` → `{}` | notes of a core file that are shorter than they should be |
| `core:150` | `if (n > c.left() / 24) return error.Malformed;` → `{}` | notes of a core file that are shorter than they should be |
| `core:111` | `n.desc[112..][0..size]` → `n.desc[104..][0..size]` | the variables of crashed programs, as gdb has them; paths to values, and the names of types |
| `places:41` | `if (r.line < best) {` → `if (r.line <= best) {` | where to stop for a line or a function, as gdb has it |
| `places:47` | `if (f.scope != scope) continue;` → `if (f.scope == scope) continue;` | where to stop for a line or a function, as gdb has it |
| `places:48` | `f.addr = @min(f.addr, r.addr);` → `f.addr = @max(f.addr, r.addr);` | where to stop for a line or a function, as gdb has it |
| `places:134` | `if (r.addr >= pc and r.flags.prologue_end) return r.addr;` → `{}` | behind the prologue, where Clang says it ends |
| `places:138` | `if (try optimized(d, u)) return pc;` → `{}` | where to stop for a line or a function, as gdb has it |
| `places:140` | `if (r.addr > pc and r.addr < range.high and r.flags.is_stmt) return r.addr;` → `if (r.addr >= pc and r.addr < range.high and r.flags.is_stmt) return r.addr;` | where to stop for a line or a function, as gdb has it |
| `trace/decode:370` | `4096 - (at +% n) % 4096` → `4096` | strings at the end of what can be read, and long lists |
| `trace/decode:312` | `if (size == 0) return;` → `{}` | endless |
| `trace/decode:242` | `if (i == 0 and n > 0) n -= 1;` → `if (i == 0 and n > 0) n -= 0;` | files and strings |
| `trace/decode:105` | `if (kind == .open_mode and c.args[i - 1] & (0o100 | 0o20000000) == 0) return;` → `{}` | files and strings |
| `trace/decode:391` | `if (i == list_max) {` → `if (i > list_max) {` | strings at the end of what can be read, and long lists |
| `trace/decode:407` | `const n: usize = @intCast(@min(size, max, b.len));` → `const n: usize = @intCast(@min(size, max));` | strings at the end of what can be read, and long lists |
| `trace/decode:110` | `.dirfd => if (as_int == -100)` → `.dirfd => if (as_int == -101)` | files and strings |
| `variables:1175` | `if (looks.* == 0) return error.TooMuchWork;` → `if (looks.* == 0) looks.* = 1000;` | endless |
| `variables:1023` | `// A row may have no elements.` → `p.members = 1000;` | endless |
| `variables:705` | `.kind == .array) return error.Malformed;` → `.kind == .array) {}` | types that contain themselves |
| `machine:167` | `if (x & 0x80200000 == 0x00200000) return false;` → `{}` | the ends of exclusive sequences, as Clang and LLVM 21 encode them |
| `machine:142` | `if (e -% pc > i * 4) {` → `if (true) {` | the ends of exclusive sequences, as Clang and LLVM 21 encode them |
| `machine:132` | `const instructions_max = 16;` → `const instructions_max = 32;` | the ends of exclusive sequences, as Clang and LLVM 21 encode them |
| `unwind:71` | `if (at < 32) {` → `if (false) {` | the linkage table of AArch64, which has no unwind rows |
| `unwind:68` | `if (a < s.addr or a - s.addr >= s.data.len) return null;` → `if (a < s.addr) return null;` | the linkage table of AArch64, which has no unwind rows |
| `variables:1548` | `if (x >> 64 & 0x7fff != 0 and x >> 63 & 1 == 0) return w.writeAll("nan");` → `{}` | long double of x86, with encodings that no calculation makes |
| `unwind:221` | `w.module(a) != null and w.behindCall(a)` → `w.module(a) != null` | a function without unwind information that has pushed nothing |
| `unwind:177` | `if (b[2] == 0xe8) return true;` → `{}` | a function without unwind information that has pushed nothing |
| `text:18` | `0x7f...0x9f,` → `0x7f,` | a name cannot command the terminal |
| `files:42` | `if (st.size > max) return` → `if (st.size > max and max == 0) return` | only regular files are read, and not more than allowed |
| `files:45` | `n.* -= st.size;` → `{}` | only regular files are read, and not more than allowed; all files together have a limit |
| `Modules:106` | `.{ .left = &m.left }` → `.{}` | all files together have a limit |
| `Live:145` | `.stopped, .group_stop => if (l.trapped(p)) {` → `.stopped, .group_stop => if (l.trapped(p) and l.pid == 0) {` | check-live: let_go |
| `Live:357` | `if (own_memory) for (` → `if (own_memory and p == 0) for (` | check-live: new_processes; check-live: let_go |
| `Live:266` | `try l.early.put(l.gpa, e.pid, {});` → `{}` | check-live: new_processes; check-live: let_go |
| `Live:159` | `.child => |c| try l.born(c),` → `.child => try l.held.append(l.gpa, e),` | check-live: new_processes; check-live: let_go |
| `Live:575` | `t.signal = x.number;` → `t.signal = 0;` | check-live: let_go |
| `Live:198` | `if (ended(p)) return null;` → `{}` | check-live: new_processes; check-live: first_thread_gone |
| `Live:335` | `l.shared += 1;` → `{}` | check-live: new_processes |
| `Live:286` | `l.shared -|= 1,` → `l.shared = 0,` | check-live: new_processes |
| `Live:189` | `!l.threads.contains(l.via)` → `false` | check-live: first_thread_gone |
