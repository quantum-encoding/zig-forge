# zig_zstd mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [PATTERN]]` breaks a copy of the code in one place at a
time and runs the tests on it. It switches off every check of the decoders that refuses input
(`if (...) return error.X`), and makes the changes listed in `tools/mutations.txt` to the
decoders, the filters and the encoder. A change that does not compile does not count.

Run on 26 December 2026 with the forge's Zig 0.17.0-p2, Debug, x86_64 Linux: **132 of 133
were noticed.**

The one that no test notices:

- `lzma2:200`, the distance of the byte that is a hint for a literal after a match. The match
  before it had its distance checked, the dictionary only grows from there, and whatever
  clears the dictionary makes the next chunk reset the state. It stays as a second line, since
  without it a mistake there would read outside the buffer.

The first pass left 80 unnoticed. That is where `vectors/damaged-zstd` and
`vectors/damaged-xz` come from: damaged files that zstd or xz refuses as well, some for each
check. Seven checks that could never refuse anything, or only what a later one refuses anyway,
were removed.

The limits of copies in whole pieces (`block:175`, `block:176`) were also tried without the
assertions beside them, in Debug and ReleaseFast: the guarded tests and the fuzzer fail then too.

"off" is a check that never refuses, "changed" is other code. Line numbers are those of the run
of 25 December, but for `Xz:494`, `Xz:496`, `Decoder:233` and `Decoder:265`.

| Place | What | Mutation | Noticed by |
|---|---|---|---|
| `bits:25` | off | `b.len == 0 or b[b.len - 1] == 0 -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `bits:77` | off | `r.at >= r.b.len * 8 -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `fse:58` | off | `log > max_log -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `fse:63` | off | `n >= norm.len -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `huffman:24` | off | `b.len == 0 -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `huffman:32` | off | `b.len < used -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `huffman:36` | off | `b.len < used -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `huffman:44` | off | `r.overrun() -> Corrupt` | weights that are no code |
| `huffman:47` | off | `n + 2 > 255 -> Corrupt` | weights that are no code |
| `huffman:67` | off | `total == 0 -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `huffman:69` | off | `log > bits_max -> Corrupt` | weights that are no code |
| `huffman:71` | off | `!std.math.isPowerOfTwo(rest) -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `huffman:75` | off | `ones < 2 -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `huffman:139` | off | `!r.done() -> Corrupt` | damaged frames that zstd refuses, for each check here; damaged frames that zstd lets through, but the RFC does not |
| `huffman:144` | off | `b.len < 10 or out.len < 6 -> Corrupt` | four streams that are none |
| `huffman:150` | off | `from[3] >= b.len -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `huffman:160` | off | `s.len == 0 or s[s.len - 1] == 0 -> Corrupt` | damaged frames that zstd lets through, but the RFC does not |
| `huffman:183` | off | `end < from[i] * 8 + gone -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:81` | off | `b.len == 0 -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:90` | off | `b.len < head -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:96` | off | `n > limit or n > tables.block_max -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:98` | off | `b.len - head < n -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:101` | off | `b.len == head -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:106` | off | `b.len < head -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:118` | off | `n > limit or n > tables.block_max or b.len - head < size -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:134` | off | `b.len == 0 -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:138` | off | `b.len < 3 -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:142` | off | `b.len < 2 -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:148` | off | `i != b.len -> Corrupt` | files of zstd's golden-decompression-errors are refused; damaged frames that zstd refuses, for each check here |
| `block:150` | off | `b.len == i -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:153` | off | `modes & 3 != 0 -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:160` | off | `rest.len > end - w.at -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:226` | off | `offset == 0 -> Corrupt` | files of zstd's golden-decompression-errors are refused; damaged frames that zstd refuses, for each check here |
| `block:247` | off | `lit_to > lit_end or to + match > end -> Corrupt` | more than the header says |
| `block:263` | off | `!r.done() -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:275` | off | `b.len == 0 or b[0] >= kind.symbols() -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:288` | off | `now.* == null -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `block:297` | off | `offset > w.reach(at) -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `dictionary:52` | off | `id == 0 -> Corrupt` | damaged dictionaries |
| `dictionary:65` | off | `b.len - at < 12 -> Corrupt` | damaged dictionaries |
| `dictionary:69` | off | `o.* == 0 or o.* > content.len -> Corrupt` | damaged dictionaries |
| `frame:42` | off | `n > 0 and b[0] & 0xf0 != m[0] -> NotZstd` | what a header and a block may not have |
| `frame:43` | off | `n > 1 and !std.mem.eql(u8, b[1..n], m[1..n]) -> NotZstd` | what a header and a block may not have |
| `frame:49` | off | `flags & 8 != 0 -> Corrupt` | what a header and a block may not have |
| `Decoder:104` | off | `!d.idle() -> Truncated` | every cut-off frame is refused |
| `Decoder:198` | off | `h.kind == .reserved or h.size > d.head.blockMax() -> Corrupt` | what a header and a block may not have |
| `Decoder:207` | off | `n != d.total -> Corrupt` | damaged frames that zstd refuses, for each check here; damaged frames that zstd lets through, but the RFC does not |
| `Decoder:216` | off | `d.options.checksum == .verify and want != @as(u32, @truncate(d.hash.final())) -> ChecksumMismatch` | a wrong checksum, and leaving it be |
| `Decoder:227` | off | `h.window > d.options.window_max -> WindowTooLarge` | a window over the limit |
| `Decoder:272` | off | `h.size > limit -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `Decoder:296` | off | `in.len - from - x.bytes < x.size -> Truncated` | in one piece: cuts, room, window and checksum |
| `Decoder:302` | off | `h.window > d.options.window_max and !h.single -> WindowTooLarge` | in one piece: cuts, room, window and checksum |
| `Decoder:303` | off | `n > out.len - at -> NoSpaceLeft` | in one piece: cuts, room, window and checksum |
| `Decoder:310` | off | `in.len - from < 3 -> Truncated` | in one piece: cuts, room, window and checksum |
| `Decoder:313` | off | `x.kind == .reserved or x.size > h.blockMax() -> Corrupt` | a compressed block larger than the window |
| `Decoder:314` | off | `in.len - from < x.body() -> Truncated` | in one piece: cuts, room, window and checksum |
| `Decoder:326` | off | `n != got.len -> Corrupt` | damaged frames that zstd refuses, for each check here |
| `Decoder:329` | off | `in.len - from < 4 -> Truncated` | in one piece: cuts, room, window and checksum |
| `Decoder:332` | off | `d.options.checksum == .verify and want != @as(u32, @truncate(std.hash.XxHash64.hash(0, got))) -> ChecksumMismatch` | in one piece: cuts, room, window and checksum |
| `lzma2:157` | off | `size < 5 or in[0] != 0 -> Corrupt` | the first byte of LZMA data is 0 |
| `lzma2:190` | off | `r.at > d.size -> Corrupt` | LZMA data that needs more than its chunk has |
| `lzma2:200` | off | `dist > len or dist > buf.len -> Corrupt` | **none**, see above |
| `lzma2:242` | off | `dist > len or dist > buf.len or n > d.left - (pos - start) -> Corrupt` | guarded: .xz |
| `lzma2:247` | off | `r.at != d.size or r.code != 0 -> Corrupt` | files of XZ Utils: good, bad and unsupported; damaged files that xz refuses, for each check here |
| `Xz:178` | off | `!d.idle() -> Truncated` | files of XZ Utils: good, bad and unsupported; every cut is noticed; a block larger than its header says |
| `Xz:247` | off | `n > d.packed_max - d.packed_size -> Corrupt` | guarded: .xz |
| `Xz:266` | off | `crc32(b[6..8]) != std.mem.readInt(u32, b[8..12], .little) -> Corrupt` | files of XZ Utils: good, bad and unsupported; damaged files that xz refuses, for each check here |
| `Xz:267` | off | `b[6] != 0 or b[7] > 15 -> Unsupported` | damaged files that xz refuses, for each check here |
| `Xz:269` | off | `Check.of(b[7]) == .unknown and d.options.checksum == .verify -> Unsupported` | files of XZ Utils: good, bad and unsupported |
| `Xz:289` | off | `crc32(b[0 .. size - 4]) != std.mem.readInt(u32, b[size - 4 ..][0..4], .little) -> Corrupt` | files of XZ Utils: good, bad and unsupported |
| `Xz:296` | off | `d.packed_known and d.packed_size != d.packed_max -> Corrupt` | damaged files that xz refuses, for each check here |
| `Xz:297` | off | `n != d.plain_size -> Corrupt` | damaged files that xz refuses, for each check here |
| `Xz:305` | off | `d.need_dictionary -> Corrupt` | files of XZ Utils: good, bad and unsupported |
| `Xz:309` | off | `d.need_properties -> Corrupt` | guarded: .xz |
| `Xz:310` | off | `c > 2 -> Corrupt` | files of XZ Utils: good, bad and unsupported |
| `Xz:317` | off | `plain > (d.plain_known orelse vli_max) - d.plain_size -> Corrupt` | a block larger than its header says |
| `Xz:325` | off | `c >= 0xc0 and !d.core.lzma.setProperties(b[4]) -> Corrupt` | guarded: .xz |
| `Xz:343` | off | `n > d.packed_max - d.packed_size -> Corrupt` | a block larger than its header says |
| `Xz:355` | off | `x != 0 -> Corrupt` | files of XZ Utils: good, bad and unsupported |
| `Xz:361` | off | `d.options.checksum == .verify and !d.check.matches(b) -> ChecksumMismatch` | files of XZ Utils: good, bad and unsupported |
| `Xz:371` | off | `x != 0 -> Corrupt` | files of XZ Utils: good, bad and unsupported; damaged files that xz refuses, for each check here |
| `Xz:386` | off | `v != d.blocks.count -> Corrupt` | files of XZ Utils: good, bad and unsupported; damaged files that xz refuses, for each check here |
| `Xz:403` | off | `d.index_crc.final() != std.mem.readInt(u32, b[0..4], .little) -> Corrupt` | files of XZ Utils: good, bad and unsupported; damaged files that xz refuses, for each check here |
| `Xz:404` | off | `!std.mem.eql(u8, &d.records.hash.finalResult(), &d.blocks.hash.finalResult()) -> Corrupt` | files of XZ Utils: good, bad and unsupported; damaged files that xz refuses, for each check here |
| `Xz:410` | off | `!std.mem.eql(u8, b[10..12], "YZ") or crc32(b[4..10]) != std.mem.readInt(u32, b[0..4], .little) or (@as(u64, std.mem.readInt(u32, b[4..8], .little)) + 1) * 4 != d.index_size or b[8] != 0 or b[9] != d.check_id -> Corrupt` | files of XZ Utils: good, bad and unsupported; damaged files that xz refuses, for each check here |
| `Xz:424` | off | `n != 0 -> Corrupt` | files of XZ Utils: good, bad and unsupported |
| `Xz:445` | off | `flags & 0x3c != 0 -> Unsupported` | damaged files that xz refuses, for each check here |
| `Xz:452` | off | `n == 0 or n > d.packed_max -> Corrupt` | a block larger than its header says |
| `Xz:462` | off | `size > b.len - r.at -> Corrupt` | guarded: .xz |
| `Xz:466` | off | `id != 0x21 or p.len != 1 or p[0] > 40 -> Unsupported` | guarded: .xz |
| `Xz:477` | off | `p.len != 1 -> Unsupported` | guarded: .xz |
| `Xz:480` | off | `p.len != 4 -> Unsupported` | guarded: .xz |
| `Xz:482` | off | `f.pos % Filter.alignment(kind) != 0 -> Unsupported` | damaged files that xz refuses, for each check here |
| `Xz:485` | off | `x != 0 -> Unsupported` | files of XZ Utils: good, bad and unsupported; damaged files that xz refuses, for each check here |
| `Xz:490` | off | `d.needed > d.options.memory_max -> MemoryLimit` | the memory limit holds, and tells what is needed |
| `Xz:521` | off | `b == 0 and x.n > 0 -> Corrupt` | a number has nine bytes at most, and no more than it needs; files of XZ Utils: good, bad and unsupported; damaged files that xz refuses, for each check here |
| `Xz:525` | off | `x.n == 9 -> Corrupt` | a number has nine bytes at most, and no more than it needs |
| `tables:72` | changed | `pub const repeat_default = [3]u32{ 1, 4, 8 } => pub const repeat_default = [3]u32{ 1, 8, 4 }` | frames of decodecorpus; small data on every level; more than a block, and more than the window; a sequence without literals at the end of the input |
| `frame:69` | changed | `@as(u64, if (content_len == 2) 256 else 0) => @as(u64, 0)` | frames of decodecorpus; a dictionary of zstd's; small data on every level; with dictionaries; guarded: the encoder |
| `frame:64` | changed | `window = base + base / 8 * (b[at] & 7) => window = base` | frames of decodecorpus |
| `frame:76` | changed | `.checksum = flags & 4 != 0 => .checksum = false` | files of zstd's golden-decompression; frames of decodecorpus; every cut-off frame is refused; a dictionary of zstd's; content alone as a dictionary, across more than one window; a window over the limit; a wrong checksum, and leaving it be; in one piece: cuts, room, window and checksum; small data on every level; more than a block, and more than the window; long matches; with dictionaries; a decoder needs no more memory than the window that was asked for; guarded: the encoder |
| `block:216` | changed | `switch (raw - 1 + @intFromBool(lits == 0)) => switch (raw - 1)` | frames of decodecorpus; a dictionary of zstd's; content alone as a dictionary, across more than one window; small data on every level; more than a block, and more than the window; long matches; with dictionaries; a sequence without literals at the end of the input; guarded: the encoder |
| `block:224` | changed | `if (k == 2) r2 else r0 - 1 => if (k == 2) r2 else r0` | files of zstd's golden-decompression-errors are refused; frames of decodecorpus; a dictionary of zstd's; small data on every level; more than a block, and more than the window; long matches; with dictionaries; guarded: the encoder |
| `block:264` | changed | `d.now.repeat = .{ r0, r1, r2 } => d.now.repeat = .{ r0, r2, r1 }` | frames of decodecorpus; more than a block, and more than the window; long matches; with dictionaries |
| `huffman:12` | changed | `bits_max = 12 => bits_max = 11` | with dictionaries |
| `Xz:354` | changed | `(0 -% d.packed_size) & 3 => (0 -% d.packed_size) & 1` | files of XZ Utils: good, bad and unsupported; every branch filter, with Delta and a start offset; the memory limit holds, and tells what is needed; every cut is noticed |
| `Xz:369` | changed | `(0 -% d.index_size) & 3 => (0 -% d.index_size) & 1` | files of XZ Utils: good, bad and unsupported; every branch filter, with Delta and a start offset; every cut is noticed |
| `Xz:324` | changed | `if (c >= 0xa0) d.core.lzma.reset() => if (c >= 0xc0) d.core.lzma.reset()` | files of XZ Utils: good, bad and unsupported |
| `filters:187` | changed | `(to +% 0x800) & 0xfffff000 => to & 0xfffff000` | every branch filter, with Delta and a start offset |
| `Xz:494` | changed | `if (n > d.memory.len) { => if (n != d.ring.buf.len) {` | memory for dictionaries is kept from one block to the next |
| `Xz:496` | changed | `@as(u64, d.memory.len) * 2 => @as(u64, d.memory.len)` | memory for dictionaries is kept from one block to the next |
| `filters:78` | changed | `(f.now(i) +% 8) => f.now(i)` | every branch filter, with Delta and a start offset |
| `filters:88` | changed | `(f.now(i) +% 4)) >> 1 => f.now(i)) >> 1` | every branch filter, with Delta and a start offset |
| `filters:227` | changed | `mask >> 1 <= 4 and mask >> 1 != 3 => true` | guarded: .xz |
| `filters:235` | changed | `if (x != 0 and x != 0xff) break => if (x != 1) break` | every branch filter, with Delta and a start offset |
| `filters:120` | changed | `(from +% 0x00020000) & 0x001c0000 != 0 => false` | files of XZ Utils: good, bad and unsupported; every branch filter, with Delta and a start offset |
| `filters:141` | changed | `x >> 37 & 15 != 5 or x >> 9 & 7 != 0 => x >> 37 & 15 != 5` | every branch filter, with Delta and a start offset |
| `lzma2:171` | changed | `const lit_mask = (@as(usize, 1) << d.lp) - 1 => const lit_mask = 0` | files of XZ Utils: good, bad and unsupported; every branch filter, with Delta and a start offset |
| `lzma2:170` | changed | `const pos_mask = (@as(usize, 1) << d.pb) - 1 => const pos_mask = 3` | files of XZ Utils: good, bad and unsupported; every branch filter, with Delta and a start offset |
| `lzma2:225` | changed | `if (state < 7) 9 else 11 => if (state < 7) 8 else 11` | files of XZ Utils: good, bad and unsupported; every branch filter, with Delta and a start offset |
| `lzma2:265` | changed | `@min(n - 2, 3) => @min(n - 2, 2)` | files of XZ Utils: good, bad and unsupported; every branch filter, with Delta and a start offset |
| `block_encode:53` | changed | `if (offset == x.r[0] - 1) return 3 => if (offset == x.r[0]) return 3` | more than a block, and more than the window; long matches; with dictionaries |
| `block_encode:61` | changed | `if (offset != x.r[1]) x.r[2] = x.r[1] => x.r[2] = x.r[1]` | more than a block, and more than the window; long matches; with dictionaries |
| `block_encode:55` | changed | `return offset + 3 => return offset + 2` | small data on every level; more than a block, and more than the window; long matches; with dictionaries; a decoder needs no more memory than the window that was asked for; guarded: the encoder |
| `Encoder:282` | changed | `if (size_flag == 1) n - 256 else n => n` | small data on every level; with dictionaries; guarded: the encoder |
| `Encoder:265` | changed | `const single = if (e.size) \|n\| n <= window else false => const single = if (e.size) \|n\| n <= window or true else false` | a decoder needs no more memory than the window that was asked for |
| `Encoder:297` | changed | `if (e.options.checksum) e.hash.update(b[from..to]) => if (e.options.checksum and !last) e.hash.update(b[from..to])` | small data on every level; more than a block, and more than the window; long matches; with dictionaries; a decoder needs no more memory than the window that was asked for |
| `fse_encode:79` | changed | `while (zeros >= 3) : (zeros -= 3) { => while (zeros > 3) : (zeros -= 3) {` | described probabilities are read back; more than a block, and more than the window; long matches; with dictionaries; a decoder needs no more memory than the window that was asked for; guarded: the encoder |
| `fse_encode:70` | changed | `const max = 2 * threshold - 1 - left => const max = 2 * threshold - left` | described probabilities are read back; literals are read back; small data on every level; more than a block, and more than the window; long matches; with dictionaries; a decoder needs no more memory than the window that was asked for; guarded: the encoder |
| `block:175` | changed | `@min(lit_end + 1, (literals.room + 1) -\| piece) => @max(1, @min(lit_end + 1, (literals.room + 1) -\| piece))` | damaged frames that zstd refuses, for each check here |
| `block:176` | changed | `@min(end + 1, (w.out.len + 1) -\| slack) => end + 1` | frames of decodecorpus |
| `Decoder:233` | changed | `@min(h.content orelse h.window, d.options.content_max orelse h.window) => (h.content orelse h.window)` | contents of a known size need no more memory than that |
| `Decoder:265` | changed | `{ d.head.content, d.options.content_max } => { d.head.content, null }` | contents of a known size need no more memory than that |
