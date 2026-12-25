# Mutations

Each row breaks the code in one place; the tests have to fail. `tools/mutate.py ZIG WORKDIR` switches
off every condition in `src/` that refuses something, and makes the changes in `tools/mutations.txt`.
`tools/mutate_example.py ZIG WORKDIR` does the same to `examples/xdp_rules.zig`.

All 255 in `src/` and all 21 in the example are noticed (Zig 0.17.0 with the forge's patch, x86-64
Linux). Not covered, as it needs a kernel:
`linux.zig`, `attach.zig` and `loader.zig`, which `tools/live.zig` tests by use.

At first, some of these went unnoticed and got tests, most of them in `object.zig` and
`core_relo.zig`. Four checks could be removed, because another one always
came first: a second limit on the number of maps, a second look for repeated relocations, an
overflow that offsets of 32 bits cannot reach, and a question about steps into arrays.

The last column is the first test that failed.

## src

| File | Code | Mutation | Noticed by |
|---|---|---|---|
| `object.zig` | `if (s.data.len % 8 != 0 or s.data.len / 8 > max_insns) return o.fail(.bad_function, s.name);` | off | each kind of damage has its own answer |
| `object.zig` | `if (o.btf != null) return o.fail(.bad_btf, "");` | off | an object has its types once |
| `object.zig` | `if (d.len < 24 or std.mem.readInt(u16, d[0..2], .little) != 0xeb9f or d[2] != 1) return o.fail(bad, "");` | off | each kind of damage has its own answer |
| `object.zig` | `if (head < 24 or head > d.len) return o.fail(bad, "");` | off | each kind of damage has its own answer |
| `object.zig` | `if (off > all.len or len > all.len - off or len < 4) return o.fail(bad, "");` | off | each kind of damage has its own answer |
| `object.zig` | `if (size < n * 4 or size % 4 != 0) return o.fail(bad, "");` | off | damaged objects and types end in an error at worst |
| `object.zig` | `if (rest.len < 8) return o.fail(bad, "");` | off | each kind of damage has its own answer |
| `object.zig` | `if (count > rest.len / size) return o.fail(bad, name);` | off | damaged objects and types end in an error at worst |
| `object.zig` | `if (r.words[0] % 8 != 0) return o.fail(bad, name);` | off | each kind of damage has its own answer |
| `object.zig` | `if (o.maps.items.len == max_maps) return o.fail(.too_many_maps, m.name);` | off | an object can have 64 maps |
| `object.zig` | `if (t.kind != .@"struct") return o.fail(.bad_map, name);` | off | maps that contradict themselves |
| `object.zig` | `if (m.type == 0) return o.fail(.bad_map, name);` | off | each kind of damage has its own answer |
| `object.zig` | `if (known == .values) return o.fail(.inner_map, m.name);` | off | maps that contradict themselves |
| `object.zig` | `if (p.kind != .ptr) return o.fail(.bad_map, m.name);` | off | maps that contradict themselves |
| `object.zig` | `if (to.* != 0 and to.* != size) return o.fail(.bad_map, m.name);` | off | maps that contradict themselves |
| `object.zig` | `if (a.kind != .array) return o.fail(.bad_map, m.name);` | off | each kind of damage has its own answer |
| `object.zig` | `if (to.* != 0 and to.* != n) return o.fail(.bad_map, m.name);` | off | maps that contradict themselves |
| `object.zig` | `if (s.info >= o.code.len) return o.fail(.not_an_object, "");` | off | each kind of damage has its own answer |
| `object.zig` | `if (s.type == elf.Section.rela) return o.fail(.rela, c.name);` | off | each kind of damage has its own answer |
| `object.zig` | `if (x.offset % 8 != 0 or x.offset / 8 >= c.insns.len) return o.fail(.bad_relocation, c.name);` | off | each kind of damage has its own answer |
| `object.zig` | `if (c.refs.len != 0) return o.fail(.bad_relocation, c.name);` | off | every relocation is used once |
| `object.zig` | `if (s.section >= o.code.len) return o.fail(.bad_function, s.name);` | off | each kind of damage has its own answer |
| `object.zig` | `if (s.value % 8 != 0 or s.size % 8 != 0 or s.size == 0 or s.value / 8 > n or s.size / 8 > n - s.value / 8) return o.fail(.bad_function, s.name);` | off | each kind of damage has its own answer |
| `object.zig` | `if (a.section == b.section and b.start < a.start + a.len) return o.fail(.bad_function, b.name);` | off | each kind of damage has its own answer |
| `object.zig` | `if (lo == 0) return null;` | off | damaged objects and types end in an error at worst |
| `object.zig` | `if (o.programs.items.len == max_programs) return o.fail(.too_many_programs, all[main].name);` | off | objects have a largest size |
| `object.zig` | `if (code.items.len + f.len > max_insns or o.linked + f.len > max_linked) return o.fail(.too_many_insns, all[main].name);` | off | objects have a largest size |
| `object.zig` | `if (c.refs.len != 0 and c.refs[0].at < here) return o.fail(.bad_relocation, f.name);` | off | each kind of damage has its own answer |
| `object.zig` | `if (from.len < 2 or i.src != .r0) return o.fail(.bad_relocation, f.name);` | off | an object cannot name a descriptor of its loader |
| `object.zig` | `if (records > max_records - o.records) return o.fail(.too_many_records, all[main].name);` | off | what programs share is counted for each |
| `object.zig` | `if (s.section == 0) return o.fail(.external, s.name);` | off | each kind of damage has its own answer |
| `object.zig` | `if (s.section >= o.code.len) return o.fail(.bad_relocation, f.name);` | off | damaged objects and types end in an error at worst |
| `object.zig` | `if (i.code != 0x85 or i.src != .r1) return o.fail(.bad_relocation, f.name);` | off | each kind of damage has its own answer |
| `object.zig` | `if (r.type != R_64_64 or !wide) return o.fail(.bad_relocation, f.name);` | off | each kind of damage has its own answer |
| `object.zig` | `if (offset % 8 != 0) return o.fail(.call_outside, f.name);` | off | every relocation is used once |
| `object.zig` | `if (offset >= o.maps.items[n].value_size) return o.fail(.bad_relocation, s.name);` | off | each kind of damage has its own answer |
| `object.zig` | `i.src = .r5; -> i.src = .r1;` | changed | programs are put together as libbpf does it |
| `object.zig` | `second.imm = @bitCast(@as(u32, @intCast(offset))); -> second.imm = 0;` | changed | programs are put together as libbpf does it |
| `object.zig` | `if (s.type == elf.Section.nobits) null else s.data -> s.data` | changed | programs are put together as libbpf does it |
| `object.zig` | `if (x.words[0] / 8 == f.start) try func_info -> try func_info` | changed | records go with their function |
| `object.zig` | `for (list.items) \|g\| place[g] = null; ->` | changed | programs are put together as libbpf does it |
| `object.zig` | `if (constant) read_only_for_programs else 0 -> if (!constant) read_only_for_programs else 0` | changed | constants are for reading |
| `object.zig` | `x.section < sec or (x.section == sec and x.words[0] / 8 < at) -> (x.section == sec and x.words[0] / 8 < at)` | changed | records go with their function |
| `core_relo.zig` | `if (s.n == max_steps) return error.TooDeep;` | off | ways to a field that the types do not have |
| `core_relo.zig` | `if (s.bits >= 1 << 40) return error.NoSize;` | off | types that are made to be trouble |
| `core_relo.zig` | `if (a.len > 1 or s.n == 0) return false;` | off | ways to a field that the types do not have |
| `core_relo.zig` | `if (relo.at >= code.len or !r.local.has(relo.type)) return error.BadRelocation;` | off | relocations that make no sense |
| `core_relo.zig` | `if (relo.at + 1 >= code.len) return error.BadRelocation;` | off | relocations that make no sense |
| `core_relo.zig` | `if (relo.kind == .type_matches) return error.Unsupported;` | off | relocations that make no sense |
| `core_relo.zig` | `if (relo.kind.onType() and !std.mem.eql(u8, relo.access, "0")) return error.BadRelocation;` | off | relocations that make no sense |
| `core_relo.zig` | `if ((e.kind != .@"enum" and e.kind != .enum64) or which >= e.len) return error.BadRelocation;` | off | relocations that make no sense |
| `core_relo.zig` | `if (b.value != f.value or place != at) return error.Ambiguous;` | off | types that are not quite those of the kernel |
| `core_relo.zig` | `if (n >= t.len) return error.Bad;` | off | ways to a field that the types do not have |
| `core_relo.zig` | `if (n >= a.len and !s.isOpen(a)) return error.Bad;` | off | ways to a field that the types do not have |
| `core_relo.zig` | `if (!try r.findMember(s, id, name, m.type, 0)) return false;` | off | CO-RE relocations give what libbpf gives |
| `core_relo.zig` | `if (t.kind != .array) return false;` | off | types that are not quite those of the kernel |
| `core_relo.zig` | `if (step.index >= a.len and !s.isOpen(a)) return false;` | off | types that are not quite those of the kernel |
| `core_relo.zig` | `if ((t.kind != .@"struct" and t.kind != .@"union") or depth == max_depth) return false;` | off | types that are not quite those of the kernel |
| `core_relo.zig` | `if (!r.fieldsAlike(like, m.type)) return false;` | off | CO-RE relocations give what libbpf gives |
| `core_relo.zig` | `if (!sameKind(a.kind, b.kind)) return false;` | off | CO-RE relocations give what libbpf gives |
| `core_relo.zig` | `if (depth == max_depth) return false;` | off | types that are not quite those of the kernel |
| `core_relo.zig` | `if (!sameKind(a.kind, b.kind)) return false;` | off | instructions that do not fit their relocation |
| `core_relo.zig` | `if (a.len != b.len) return false;` | off | CO-RE relocations give what libbpf gives |
| `core_relo.zig` | `for (0..a.len) \|i\| if (!try r.compatible(r.local.param(a, i).type, r.target.param(b, i).type, depth + 1)) return false;` | off | types that are not quite those of the kernel |
| `core_relo.zig` | `if (bytes == 0 or bytes > 8 or !std.math.isPowerOfTwo(bytes)) return error.BadRelocation;` | off | instructions that do not fit their relocation |
| `core_relo.zig` | `if (bytes >= 8) return error.BadRelocation;` | off | instructions that do not fit their relocation |
| `core_relo.zig` | `if (i.code & 8 != 0) return error.WrongInstruction;` | off | instructions that do not fit their relocation |
| `core_relo.zig` | `if (v < std.math.minInt(i32) or v > std.math.maxInt(u32)) return error.WrongInstruction;` | off | instructions that do not fit their relocation |
| `core_relo.zig` | `if (!f.resizable) return false;` | off | CO-RE relocations give what libbpf gives |
| `core_relo.zig` | `if (size.bytes() != old) return error.WrongInstruction;` | off | instructions that do not fit their relocation |
| `core_relo.zig` | `if (i.code != ld64_code or at + 1 >= code.len or i.src != .r0 or i.off != 0 or code[at + 1].code != 0) return error.WrongInstruction;` | off | instructions that do not fit their relocation |
| `core_relo.zig` | `from = s.bits / 8 / bytes * bytes; while -> from = s.bits / 8; while` | changed | CO-RE relocations give what libbpf gives |
| `core_relo.zig` | `code[relo.at + 1] = poison_call; ->` | changed | CO-RE relocations give what libbpf gives |
| `core_relo.zig` | `return t.len != 0 and last.index == t.len - 1; -> return last.index + 1 == t.len;` | changed | relocating counts what it reads |
| `core_relo.zig` | `try r.spend(relo.access.len); -> try r.spend(0);` | changed | relocating counts what it reads |
| `core_relo.zig` | `try r.spend(t.name.len); -> try r.spend(0);` | changed | relocating counts what it reads |
| `core_relo.zig` | `try r.spend(v.name.len); -> try r.spend(0);` | changed | relocating counts what it reads |
| `core_relo.zig` | `try r.spend(m.name.len); -> try r.spend(0);` | changed | relocating counts what it reads |
| `core_relo.zig` | `if (at == 0 or at + 3 == name.len) name else name[0..at] -> if (at <= name.len) name else name[0..at]` | changed | CO-RE relocations give what libbpf gives |
| `core_relo.zig` | `if (a.len > 1 or s.n == 0) return false; -> if (s.n == 0) return a.len == 0;` | changed | ways to a field that the types do not have |
| `core_relo.zig` | `if (b.value != f.value or place != at) return error.Ambiguous; -> if (b.value != f.value) return error.Ambiguous;` | changed | types that are not quite those of the kernel |
| `core_relo.zig` | `i.code = i.code & 0xe7 \| @as(u8, @intFromEnum(to)) << 3; -> _ = to;` | changed | CO-RE relocations give what libbpf gives |
| `core_relo.zig` | `s.* = saved; -> _ = saved;` | changed | CO-RE relocations give what libbpf gives |
| `core_relo.zig` | `if (@as(u32, @bitCast(i.imm)) != b) return -> if (b != b) return` | changed | relocations that make no sense |
| `core_relo.zig` | `if (i.off < 0 or i.off != b) return -> if (b != b) return` | changed | instructions that do not fit their relocation |
| `core_relo.zig` | `if (has != b) return error -> if (has != has and b != b) return error` | changed | instructions that do not fit their relocation |
| `btf.zig` | `if (bytes.len < header_size or bytes.len > std.math.maxInt(u32)) return error.BadBtf;` | off | an object can be cut off anywhere |
| `btf.zig` | `if (std.mem.readInt(u16, bytes[0..2], .little) != 0xeb9f or bytes[2] != 1) return error.BadBtf;` | off | types that refer to what is not there |
| `btf.zig` | `if (head < header_size or head > bytes.len) return error.BadBtf;` | off | types that refer to what is not there |
| `btf.zig` | `if (b.strings.len == 0 or b.strings[0] != 0 or b.strings[b.strings.len - 1] != 0) return error.BadBtf;` | off | types that refer to what is not there |
| `btf.zig` | `if (offsets.items.len >= max_types) return error.BadBtf;` | off | types that are made to be trouble |
| `btf.zig` | `for (b.offsets[1..]) \|o\| if (!b.isName(std.mem.readInt(u32, b.types[o..][0..4], .little))) return error.BadBtf;` | off | types that are made to be trouble |
| `btf.zig` | `if (off > data.len or len > data.len - off) return error.BadBtf;` | off | an object can be cut off anywhere |
| `btf.zig` | `if (b.types.len - at < 12) return error.BadBtf;` | off | types that refer to what is not there |
| `btf.zig` | `if (b.types.len - at - 12 < extra) return error.BadBtf;` | off | types that refer to what is not there |
| `btf.zig` | `if (t.kind.refers() and t.size_or_type >= b.offsets.len) return error.BadBtf;` | off | types that refer to what is not there |
| `btf.zig` | `.array => if (t.word(0) >= b.offsets.len or t.word(1) >= b.offsets.len) return error.BadBtf,` | off | types that refer to what is not there |
| `btf.zig` | `.int => if (t.size_or_type > 16) return error.BadBtf,` | off | types that refer to what is not there |
| `btf.zig` | `if (!b.isName(t.word(i * 3)) or t.word(i * 3 + 1) >= b.offsets.len) return error.BadBtf;` | off | types that refer to what is not there |
| `btf.zig` | `.@"enum" => for (0..t.len) \|i\| if (!b.isName(t.word(i * 2))) return error.BadBtf,` | off | types that refer to what is not there |
| `btf.zig` | `.enum64 => for (0..t.len) \|i\| if (!b.isName(t.word(i * 3))) return error.BadBtf,` | off | types that refer to what is not there |
| `btf.zig` | `if (!b.isName(t.word(i * 2)) or t.word(i * 2 + 1) >= b.offsets.len) return error.BadBtf;` | off | types that refer to what is not there |
| `btf.zig` | `if (v >= b.offsets.len or b.get(v).kind != .@"var") return error.BadBtf;` | off | types that refer to what is not there |
| `btf.zig` | `if (off >= b.strings.len) return false;` | off | types that are made to be trouble |
| `btf.zig` | `if (off >= b.strings.len) return null;` | off | each kind of damage has its own answer |
| `btf.zig` | `b.strings[off..]; const end = std.mem.indexOfScalar(u8, rest[0..@min(rest.len, max_name + 1)], 0) -> b.strings[off..]; const end = std.mem.indexOfScalar(u8, rest, 0)` | changed | names and ways have a longest length |
| `btf.zig` | `if (t.flag) off & 0xffffff else off -> off` | changed | CO-RE relocations give what libbpf gives |
| `btf.zig` | `if (t.flag) @bitCast(@as(i64, @as(i32, @bitCast(v)))) else v -> v` | changed | types that are not quite those of the kernel |
| `elf.zig` | `if (off > b.len or len > b.len - off) return error.BadElf;` | off | an object can be cut off anywhere |
| `elf.zig` | `if (off >= table.len) return error.BadElf;` | off | damaged objects and types end in an error at worst |
| `elf.zig` | `if (!is(h) or h[4] != 2 or h[5] != 1 or int(u16, h, 16) != 1 or int(u16, h, 18) != 247 or int(u16, h, 58) != 64) return error.BadElf;` | off | file headers that are not those of a BPF object |
| `elf.zig` | `if (names >= n) return error.BadElf;` | off | file headers that are not those of a BPF object |
| `elf.zig` | `if (e.symbols.len != 0 or s.link >= n or s.data.len % 24 != 0) return error.BadElf;` | off | file headers that are not those of a BPF object |
| `elf.zig` | `if (i >= e.sectionCount()) return error.BadElf;` | off | file headers that are not those of a BPF object |
| `elf.zig` | `if (i >= e.symbolCount()) return error.BadElf;` | off | file headers that are not those of a BPF object |
| `elf.zig` | `rest = std.math.sub(usize, rest, s.data.len) catch return error.BadElf; -> rest -\|= s.data.len;` | changed | sections that share their bytes do not multiply them |
| `section.zig` | `if (target.len == 0) return null;` | off | sections mean what they mean to libbpf |
| `asm.zig` | `if (wide) std.math.maxInt(i32) else std.math.maxInt(u32) -> if (wide) std.math.maxInt(u32) else std.math.maxInt(u32)` | changed | assembler errors say where and why |
| `asm.zig` | `if (!a.atEnd()) return a.fail(.expected_end);` | off | assembler errors say where and why |
| `asm.zig` | `if (!std.mem.startsWith(u8, a.s[a.i..], text)) return false;` | off | text is as llvm-objdump writes it, and gives the same bytes back |
| `asm.zig` | `if (!a.eat(text)) return a.fail(.expected_punctuation);` | off | assembler errors say where and why |
| `asm.zig` | `if (!std.mem.eql(u8, a.peekWord(), text)) return false;` | off | text is as llvm-objdump writes it, and gives the same bytes back |
| `asm.zig` | `if (w.len < 2 or w.len > 3 or (w[0] != 'r' and w[0] != 'w')) return null;` | off | text is as llvm-objdump writes it, and gives the same bytes back |
| `asm.zig` | `if (n > 10 or (w.len == 3 and n != 10) or !std.ascii.isDigit(w[1])) return null;` | off | assembler errors say where and why |
| `asm.zig` | `if (!r.wide) return a.failAt(at, .not_64_bit);` | off | assembler errors say where and why |
| `asm.zig` | `if (w.len == 0 or !std.ascii.isDigit(w[0])) return a.fail(.expected_number);` | off | assembler errors say where and why |
| `asm.zig` | `for (digits) \|c\| if (!(if (is_hex) std.ascii.isHex(c) else std.ascii.isDigit(c))) return a.fail(.expected_number);` | off | assembler errors say where and why |
| `asm.zig` | `if (v < lo or v > hi) return a.failAt(at, .number_too_large);` | off | assembler errors say where and why |
| `asm.zig` | `if (r.wide != wide) return a.failAt(at, .mixed_width);` | off | assembler errors say where and why |
| `asm.zig` | `if (a.out.items.len >= max_insns) return a.fail(.too_many_insns);` | off | a program has a largest size |
| `asm.zig` | `if (g.found_existing) return a.failAt(start, .label_twice);` | off | assembler errors say where and why |
| `asm.zig` | `if (parseReg(w) == null and !(w.len > 1 and (w[0] == 'r' or w[0] == 'w') and std.ascii.isDigit(w[1]))) return a.fail(.expected_statement);` | off | assembler errors say where and why |
| `asm.zig` | `if (w.len != 16) return a.fail(.expected_number);` | off | assembler errors say where and why |
| `asm.zig` | `if (a.out.items.len >= max_insns) return a.fail(.too_many_insns);` | off | a program has a largest size |
| `asm.zig` | `if (a.i >= a.s.len or (a.s[a.i] != '+' and a.s[a.i] != '-')) return a.fail(.expected_target);` | off | assembler errors say where and why |
| `asm.zig` | `if (!a.word("goto")) return a.fail(.expected_keyword);` | off | assembler errors say where and why |
| `asm.zig` | `if (t.signed) return a.failAt(at, .expected_type);` | off | assembler errors say where and why |
| `asm.zig` | `if (size == .dw and !r.wide) return a.failAt(at, .wrong_width);` | off | assembler errors say where and why |
| `asm.zig` | `if (!a.eat("=")) return a.fail(.expected_operator);` | off | assembler errors say where and why |
| `asm.zig` | `if (size != .w and size != .dw) return a.failAt(at, .expected_type);` | off | assembler errors say where and why |
| `asm.zig` | `if (r.wide != (size == .dw)) return a.failAt(at, .wrong_width);` | off | assembler errors say where and why |
| `asm.zig` | `if (!a.eat("=")) return a.fail(.expected_operator);` | off | assembler errors say where and why |
| `asm.zig` | `if (!std.meta.eql(try a.reg(), dst)) return a.failAt(from, .same_register);` | off | assembler errors say where and why |
| `asm.zig` | `if (!dst.wide) return a.failAt(at, .not_64_bit);` | off | assembler errors say where and why |
| `asm.zig` | `if (v < std.math.minInt(i64) or v > std.math.maxInt(u64)) return a.failAt(start, .number_too_large);` | off | assembler errors say where and why |
| `asm.zig` | `if (src.wide != dst.wide) return a.failAt(from, .mixed_width);` | off | assembler errors say where and why |
| `asm.zig` | `if (t.signed or t.size == .dw) return a.failAt(type_at, .expected_type);` | off | assembler errors say where and why |
| `asm.zig` | `if (dst.r != .r0) return a.failAt(at, .must_be_r0);` | off | assembler errors say where and why |
| `asm.zig` | `if ((t.signed or t.size == .dw) and !dst.wide) return a.failAt(at, .not_64_bit);` | off | assembler errors say where and why |
| `asm.zig` | `if (!std.meta.eql(try a.reg(), dst)) return a.failAt(from, .same_register);` | off | assembler errors say where and why |
| `asm.zig` | `if (!dst.wide) return a.failAt(at, .not_64_bit);` | off | assembler errors say where and why |
| `asm.zig` | `if (!std.meta.eql(dst, accumulator)) return a.failAt(at, zero);` | off | assembler errors say where and why |
| `asm.zig` | `if (!std.meta.eql(try a.reg(), accumulator)) return a.failAt(from, zero);` | off | assembler errors say where and why |
| `asm.zig` | `if (size == .dw and !dst.wide) return a.failAt(at, .wrong_width);` | off | assembler errors say where and why |
| `asm.zig` | `if (!dst.wide) return a.failAt(at, .not_64_bit);` | off | assembler errors say where and why |
| `asm.zig` | `if (dst.r != src) return a.failAt(from, .same_register);` | off | assembler errors say where and why |
| `asm.zig` | `if (dst.wide != (size == .dw)) return a.failAt(at, .wrong_width);` | off | assembler errors say where and why |
| `check.zig` | `c.reported += 1; c.found.appendBounded(f) catch {}; -> c.found.appendBounded(f) catch {}; c.reported = c.found.items.len;` | changed | the checker finds |
| `check.zig` | `c.report(.{ .at = i.at, .problem = .jump_outside });` | off | the checker finds |
| `check.zig` | `c.report(.{ .at = i.at, .problem = .jump_into_ld64 });` | off | the checker finds |
| `check.zig` | `c.report(.{ .at = i.at, .problem = .jump_to_other_function });` | off | the checker finds |
| `check.zig` | `if (e.falls and i.at + i.d.len == c.functionEnd(f)) c.report(.{ .at = i.at, .problem = .falls_off_end });` | off | the checker finds |
| `check.zig` | `if (e.at >= e.c.code.len) return null;` | off | the checker finds |
| `check.zig` | `if (is_dead and !dead) c.report(.{ .at = i.at, .problem = .unreachable_code });` | off | the checker finds |
| `check.zig` | `if (deep > 8) return c.report(.{ .at = k.at, .problem = .too_many_frames });` | off | the checker finds |
| `check.zig` | `for (list.items) \|k\| if (own[k.from] + total[k.to] > 512) return c.report(.{ .at = k.at, .problem = .stack_too_large });` | off | the checker finds |
| `check.zig` | `.uninit => c.report(.{ .at = at, .problem = .uninitialised, .reg = r }),` | off | the checker finds |
| `check.zig` | `.lost => c.report(.{ .at = at, .problem = .clobbered_by_call, .reg = r }),` | off | the checker finds |
| `check.zig` | `.maybe => c.report(.{ .at = at, .problem = .uninitialised, .reg = r, .certain = false }),` | off | the checker finds |
| `check.zig` | `if (r == insn.fp) return c.report(.{ .at = at, .problem = .frame_pointer_written, .reg = r });` | off | the checker finds |
| `check.zig` | `.maybe => c.report(.{ .at = at, .problem = .no_return_value, .certain = false }),` | off | the checker finds |
| `check.zig` | `.lsh, .rsh, .arsh => if (v < 0 or v >= @as(i32, if (a.wide) 64 else 32)) c.report(.{ .at = at, .problem = .shift_too_large }),` | off | the checker finds |
| `check.zig` | `.div, .sdiv, .mod, .smod => if (v == 0) c.report(.{ .at = at, .problem = .division_by_zero }),` | off | the checker finds |
| `check.zig` | `if (a.wide or a.op != .sub) c.report(.{ .at = at, .problem = .pointer_arithmetic, .reg = if (x.isPointer()) a.dst else a.src.reg });` | off | the checker finds |
| `check.zig` | `if (a.op == .add) c.report(.{ .at = at, .problem = .pointer_arithmetic, .reg = a.dst });` | off | the checker finds |
| `check.zig` | `if (x == .number) c.report(.{ .at = at, .problem = .pointer_arithmetic, .reg = a.src.reg });` | off | the checker finds |
| `check.zig` | `if (a.wide and x == .value_or_null) c.report(.{ .at = at, .problem = .maybe_null, .reg = a.dst });` | off | the checker knows lookups and packets |
| `check.zig` | `.number => c.report(.{ .at = at, .problem = .not_a_pointer, .reg = r }),` | off | the checker finds |
| `check.zig` | `.value_or_null => c.report(.{ .at = at, .problem = .maybe_null, .reg = r }),` | off | the checker knows lookups and packets |
| `check.zig` | `.packet_end => c.report(.{ .at = at, .problem = .packet_bounds, .reg = r }),` | off | the checker knows lookups and packets |
| `check.zig` | `.packet_stale => c.report(.{ .at = at, .problem = .packet_moved, .reg = r }),` | off | the checker knows lookups and packets |
| `check.zig` | `c.report(.{ .at = at, .problem = .stack_bounds, .reg = r });` | off | the checker finds |
| `check.zig` | `} else if (@mod(from, bytes) != 0) c.report(.{ .at = at, .problem = .stack_alignment, .reg = r });` | off | the checker finds |
| `check.zig` | `c.report(.{ .at = at, .problem = .packet_bounds, .reg = r });` | off | the checker knows lookups and packets |
| `check.zig` | `} else if (from + bytes > s.proven) c.report(.{ .at = at, .problem = .packet_bounds, .reg = r, .certain = false });` | off | the checker knows lookups and packets |
| `check.zig` | `c.report(.{ .at = at, .problem = .context_bounds, .reg = r });` | off | the checker knows lookups and packets |
| `check.zig` | `} else if (writes) c.report(.{ .at = at, .problem = .context_write, .reg = r });` | off | the checker knows lookups and packets |
| `check.zig` | `if (x != .number or y != .number) return null;` | off | the checker finds |
| `check.zig` | `.lt => o +\| 1, -> .lt => o,` | changed | the checker knows lookups and packets |
| `check.zig` | `const is_null = taken == (j.cond == .eq); -> const is_null = taken != (j.cond == .eq);` | changed | the checker knows lookups and packets |
| `check.zig` | `s.proven = @min(s.proven, t.proven); ->` | changed | the checker knows lookups and packets |
| `check.zig` | `if (unset_a or unset_b) return .maybe; ->` | changed | the checker finds |
| `check.zig` | `if (known != false) { -> {` | changed | the checker finds |
| `check.zig` | `if (h == null or h.?.moves_packet) forgetPacket(s, .packet_stale); ->` | changed | the checker knows lookups and packets |
| `check.zig` | `if (c.reported != before) return false;` | off | the checker finds |
| `check.zig` | `if (c.reported != before) return false;` | off | the checker finds |
| `interp.zig` | `return if (wide) v else @as(u32, @truncate(v)); -> return if (wide) v else v;` | changed | the programs of bpf_conformance give its answers |
| `interp.zig` | `if (o < deepest or len -> if ((o < deepest and o > deepest) or len` | changed | the interpreter stops at every edge |
| `interp.zig` | `0xdead_beef_0000_0000 + n -> r.* +% (n - n)` | changed | after a helper its arguments are gone |
| `interp.zig` | `if (vm.n_regions == max_regions) return null;` | off | regions can be used up, and forgotten |
| `interp.zig` | `if (end > std.math.maxInt(u32) - 4096) return null;` | off | regions can be used up, and forgotten |
| `interp.zig` | `if (o < deepest or len > vm.stack.len - o) return error.OutOfBounds;` | off | the interpreter stops at every edge |
| `interp.zig` | `if (len > r.bytes.len - o) return error.OutOfBounds;` | off | the interpreter stops at every edge |
| `interp.zig` | `if (for_writing and !r.writable) return error.ReadOnly;` | off | the interpreter stops at every edge |
| `interp.zig` | `if (r == insn.fp) return error.FramePointerWritten;` | off | the interpreter stops at every edge |
| `interp.zig` | `if (vm.pc >= vm.code.len) return error.OutOfProgram;` | off | the interpreter stops at every edge |
| `interp.zig` | `if (vm.steps == vm.options.steps) return error.TooManySteps;` | off | they do not end |
| `interp.zig` | `if (to < 0 or to >= vm.code.len) return error.OutOfProgram;` | off | the interpreter stops at every edge |
| `interp.zig` | `if (vm.depth == max_frames - 1) return error.TooManyFrames;` | off | the interpreter stops at every edge |
| `interp.zig` | `if (addr % a.size.bytes() != 0) return error.Misaligned;` | off | the interpreter stops at every edge |
| `interp.zig` | `@as(i64, @as(i8, -> @as(i64, @as(u8,` | changed | the programs of bpf_conformance give its answers |
| `interp.zig` | `if (b == 0) x else if (b == -1) 0 else -> if (b == 0) 0 else if (b == -1) 0 else` | changed | the programs of bpf_conformance give its answers |
| `interp.zig` | `.arsh => @bitCast(a >> shift) -> .arsh => x >> shift` | changed | the programs of bpf_conformance give its answers |
| `interp.zig` | `.sgt => a > b -> .sgt => p > q` | changed | the programs of bpf_conformance give its answers |
| `interp.zig` | `.sle => a <= b -> .sle => a < b` | changed | the programs of bpf_conformance give its answers |
| `interp.zig` | `if (l.signed) extend(v, l.size.bytes() * 8) else v -> v` | changed | the programs of bpf_conformance give its answers |
| `interp.zig` | `.cmpxchg => vm.regs[0] = old -> .cmpxchg => {}` | changed | the programs of bpf_conformance give its answers |
| `interp.zig` | `vm.regs[6..10].* = f.saved; ->` | changed | the programs of bpf_conformance give its answers |
| `interp.zig` | `const gap = 0x10000; -> const gap = 0;` | changed | an address past one region is not in the next |
| `insn.zig` | `if (@intFromEnum(i.dst) > 10 or @intFromEnum(i.src) > 10) return error.BadRegister;` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `if (!ok) return error.ReservedField;` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `try need(i.imm == 0);` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `try need(i.src == .r0);` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `if (by_reg) return error.UnknownOpcode;` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `try need(i.src == .r0 and i.off == 0 and i.imm == 0);` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `try need(by_reg and i.imm == 0 and (i.off == 8 or i.off == 16 or (i.off == 32 and wide)));` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `if (wide and by_reg) return error.UnknownOpcode;` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `try need(i.src == .r0 and i.off == 0 and (i.imm == 16 or i.imm == 32 or i.imm == 64));` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `if (by_reg) return error.UnknownOpcode;` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `try need(i.dst == .r0 and i.src == .r0 and (if (wide) i.imm == 0 else i.off == 0));` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `if (by_reg or !wide) return error.UnknownOpcode;` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `try need(i.dst == .r0 and @intFromEnum(i.src) <= 2);` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `try need(i.off == 0 or i.src == .r2);` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `if (by_reg or !wide) return error.UnknownOpcode;` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `try need(i.dst == .r0 and i.src == .r0 and i.off == 0 and i.imm == 0);` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `if ((m != mode.abs and m != mode.ind) or size == .dw) return error.UnknownOpcode;` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `try need(i.dst == .r0 and i.off == 0 and (m == mode.ind or i.src == .r0));` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `if (m != mode.mem and !(m == mode.memsx and size != .dw)) return error.UnknownOpcode;` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `try need(i.imm == 0);` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `if (m != mode.mem) return error.UnknownOpcode;` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `try need(i.src == .r0);` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `try need(i.imm == 0);` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `if (m != mode.atomic) return error.UnknownOpcode;` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `if (size != .w and size != .dw) return error.UnknownOpcode;` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `if (at + 1 >= code.len) return error.BadLd64;` | off | bytes and the halves of a 64-bit immediate |
| `insn.zig` | `if (j.code != 0 or j.dst != .r0 or j.src != .r0 or j.off != 0) return error.BadLd64;` | off | bytes and the halves of a 64-bit immediate |
| `insn.zig` | `if (@intFromEnum(i.dst) > 10) return error.BadRegister;` | off | every valid instruction survives being printed and read |
| `insn.zig` | `try need(i.off == 0);` | off | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `if (bytes.len % 8 != 0 or bytes.len / 8 > out.len) return null;` | off | bytes and the halves of a 64-bit immediate |
| `insn.zig` | `size == .dw) return error.UnknownOpcode; -> false) return error.UnknownOpcode;` | changed | decode takes exactly the rows of the RFC's table, for every opcode |
| `insn.zig` | `break :alu with(a.src, .{ .code = code \| aluClass(a.wide) -> break :alu with(a.src, .{ .code = code \| aluClass(true)` | changed | text is as llvm-objdump writes it, and gives the same bytes back |
| `builder.zig` | `if (to == unplaced) return error.LabelNotPlaced;` | off | the builder keeps the first mistake |
| `builder.zig` | `if (b.insns.items.len + e.len > asm_.max_insns) return b.fail(error.TooManyInstructions);` | off | a program has a largest size |
| `builder.zig` | `if (slot.* != unplaced) return b.fail(error.LabelPlacedTwice);` | off | the builder keeps the first mistake |
| `builder.zig` | `if (value <= std.math.maxInt(u32)) return -> if (value <= std.math.maxInt(i32)) return` | changed | the builder makes what the assembler makes |

## examples/xdp_rules.zig

| Change | Noticed by |
|---|---|
| `tmp, 0x12)` -> `tmp, 0x02)` | the comparison |
| `tab.default(.in) == .accept` -> `tab.default(.in) == .drop` | the comparison |
| `b.jump32(reg, .le, p.last, inside)` -> `b.jump32(reg, .lt, p.last, inside)` | the comparison |
| `b.jump32(reg, .lt, p.first, below)` -> `b.jump32(reg, .le, p.first, below)` | the comparison |
| `if (s.negated) .never else .always` -> `if (s.negated) .always else .never` | the comparison |
| `if (s.negated) .always else .never` -> `if (s.negated) .never else .always` | the comparison |
| `if (side == .src) 8 else 24` -> `if (side == .src) 24 else 8` | the comparison |
| `if (side == .src) v4_src else v4_dst` -> `if (side == .src) v4_dst else v4_src` | the comparison |
| `if (m != -1) b` -> `if (false) b` | the comparison |
| `b.alu32(.lsh, tmp, 2);` -> `` | the comparison |
| `std.mem.nativeToBig(u16, 0x3fff)` -> `std.mem.nativeToBig(u16, 0x1fff)` | the comparison |
| `r.direction == .in and ` -> `` | the comparison |
| `r.iface.eql(o.interface)` -> `(r.iface.eql(o.interface) or !r.iface.isAny())` | the comparison |
| `if (tab.skipsIface(o.interface)) return b.ret(pass);` -> `` | the comparison |
| `(r.family == null or r.family == f)` -> `(r.family == null or r.family == f or r.family != f)` | the comparison |
| `b.mov32(icmp, 256)` -> `b.mov32(icmp, 0)` | the comparison |
| `&.{ 8, 13, 5, 9, 10 }` -> `&.{ 8, 13, 5, 9 }` | the comparison |
| `&.{ 8, 13, 5, 9, 10 }` -> `&.{ 8, 13, 5, 9, 10, 0 }` | the comparison |
| `[_]i32{ 0, 43, 44, 51, 60, 59 }` -> `[_]i32{ 43, 44, 51, 60, 59 }` | the comparison |
| `if (s.negated) {` -> `if (!s.negated) {` | the comparison |
| `if (always) return;` -> `if (always and o.all and !o.all) return;` | the comparison |
