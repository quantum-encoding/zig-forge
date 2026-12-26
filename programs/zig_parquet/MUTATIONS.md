# zig_parquet mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [PATTERN]]` breaks a copy of the code in one place at a time
and runs the tests on it. It switches off every check that refuses input (`if (...) return
error.X`), and makes the changes listed in `tools/mutations.txt`. A change that does not
compile does not count.

Run on 26 December 2026 with the forge's Zig 0.17.0-p2, Debug, x86_64 Linux: **354 of 356 were
noticed.** `ipc`, `arrow` and `Writer` ran again after their last change.

The two that no test notices:

- `Writer:337`, a string of more than 2 GiB, and `Writer:375`, more than 2,147,483,647 entries
  in one page. A test would need that much memory.

Checks that could never refuse anything, or only what a later one refuses anyway, were removed.
So were three changes from the list that no test can notice: two that only make other files as
good as before (the sizes of runs and of pieces for the compressor), and one that the next line
catches.

"off" is a check that never refuses, "changed" is other code.

| Place | What | Mutation | Noticed by |
|---|---|---|---|
| `thrift:33` | off | `r.at == r.b.len -> Truncated` | columns that do not have what they say and 4 more |
| `thrift:43` | off | `shift == 63 and c > 1 -> InvalidThrift` | rows of every file and 2 more |
| `thrift:56` | off | `n > r.b.len - r.at -> Truncated` | rows of every file and 3 more |
| `thrift:67` | off | `c != 0 -> InvalidThrift` | rows of every file and 2 more |
| `thrift:81` | off | `n > r.b.len - r.at -> Truncated` | rows of every file and 2 more |
| `thrift:86` | off | `depth == 0 -> InvalidThrift` | unknown fields nest only so deep |
| `thrift:104` | off | `n > r.b.len - r.at -> Truncated` | rows of every file and 2 more |
| `thrift:148` | off | `f[2] == .required and seen & 1 << i == 0 -> MissingField` | fields of the compact protocol and 4 more |
| `thrift:168` | off | `(try r.field(h.id)).kind != .stop -> InvalidThrift` | a filter made by parquet-mr and 10 more |
| `thrift:188` | off | `!fits(E, h.kind) -> InvalidThrift` | fields of the compact protocol and 1 more |
| `thrift:189` | off | `h.len > (r.b.len - r.at) / least(E) -> Truncated` | rows of every file and 2 more |
| `thrift:191` | off | `size > r.budget -> TooLarge` | fields of the compact protocol and 4 more |
| `snappy:12` | off | `i == in.len -> Corrupt` | rows of every file and 3 more |
| `snappy:27` | off | `head.len != out.len -> Corrupt` | elements of the format description |
| `snappy:37` | off | `in.len - i < bytes -> Corrupt` | rows of every file and 3 more |
| `snappy:42` | off | `n > in.len - i or n > out.len - at -> Corrupt` | rows of every file and 3 more |
| `snappy:53` | off | `i == in.len -> Corrupt` | rows of every file and 3 more |
| `snappy:59` | off | `in.len - i < 2 -> Corrupt` | rows of every file and 3 more |
| `snappy:64` | off | `in.len - i < 4 -> Corrupt` | rows of every file and 3 more |
| `snappy:69` | off | `offset == 0 or offset > at or n > out.len - at -> Corrupt` | elements of the format description and 4 more |
| `snappy:73` | off | `at != out.len -> Corrupt` | rows of every file and 2 more |
| `lz4:18` | off | `i.* == in.len -> Corrupt` | a sequence of each kind |
| `lz4:36` | off | `i == in.len -> Corrupt` | a sequence of each kind and 4 more |
| `lz4:40` | off | `literals > in.len - i or literals > out.len - at -> Corrupt` | data that is shorter or longer than its page and 5 more |
| `lz4:46` | off | `in.len - i < 2 -> Corrupt` | a sequence of each kind and 4 more |
| `lz4:50` | off | `offset == 0 or offset > at or n > out.len - at -> Corrupt` | data that is shorter or longer than its page and 5 more |
| `lz4:59` | off | `in.len < 7 or std.mem.readInt(u32, in[0..4], .little) != 0x184d2204 -> Corrupt` | frames |
| `lz4:62` | off | `flags.version != 1 or flags.reserved != 0 or flags.dictionary or in[5] & 0x8f != 0 or size < 4 -> Corrupt` | frames |
| `lz4:65` | off | `in.len <= i or in[i] != @as(u8, @truncate(Hash.hash(0, in[4..i]) >> 8)) -> Corrupt` | frames |
| `lz4:66` | off | `flags.content_size and std.mem.readInt(u64, in[6..14], .little) != out.len -> Corrupt` | frames |
| `lz4:70` | off | `in.len - i < 4 -> Corrupt` | frames |
| `lz4:76` | off | `n > block_max or in.len - i < n + tail -> Corrupt` | frames |
| `lz4:79` | off | `flags.block_checksum and std.mem.readInt(u32, in[i..][0..4], .little) != Hash.hash(0, block) -> Corrupt` | frames |
| `lz4:83` | off | `n > room.len - at -> Corrupt` | guarded: Arrow, as it is and damaged |
| `lz4:91` | off | `in.len - i < 4 or std.mem.readInt(u32, in[i..][0..4], .little) != Hash.hash(0, out[0..at]) -> Corrupt` | frames |
| `lz4:94` | off | `i != in.len or at != out.len -> Corrupt` | frames |
| `lz4:102` | off | `try decode(in, out) != out.len -> Corrupt` | data that is shorter or longer than its page and 6 more |
| `codec:48` | off | `n != out.len -> InvalidCompressedData` | data that is shorter or longer than its page |
| `codec:56` | off | `n != out.len -> InvalidCompressedData` | data that is shorter or longer than its page and 3 more |
| `hybrid:19` | off | `width > 32 -> InvalidEncoding` | what is no run and 1 more |
| `hybrid:32` | off | `h.width > @bitSizeOf(T) -> InvalidEncoding` | what is no run |
| `hybrid:45` | off | `h.at == h.in.len -> InvalidEncoding` | runs of both kinds, in pieces and 5 more |
| `hybrid:53` | off | `length == 0 or length > std.math.maxInt(i32) -> InvalidEncoding` | what is no run |
| `hybrid:69` | off | `rest.len < size -> InvalidEncoding` | what is no run and 4 more |
| `hybrid:71` | off | `h.width < 32 and v >> @intCast(h.width) != 0 -> InvalidEncoding` | what is no run and 1 more |
| `delta:11` | off | `at.* == in.len -> InvalidEncoding` | headers and blocks that are none and 4 more |
| `delta:14` | off | `k == 9 and c > 1 -> InvalidEncoding` | headers and blocks that are none and 3 more |
| `delta:52` | off | `block == 0 or block % 128 != 0 or block > std.math.maxInt(i32) -> InvalidEncoding` | headers and blocks that are none |
| `delta:53` | off | `minis == 0 or block % minis != 0 or block / minis % 32 != 0 -> InvalidEncoding` | headers and blocks that are none and 3 more |
| `delta:54` | off | `total > std.math.maxInt(i32) -> InvalidEncoding` | headers and blocks that are none |
| `delta:73` | off | `d.in.len - d.at < d.minis -> InvalidEncoding` | headers and blocks that are none and 4 more |
| `delta:79` | off | `width > @bitSizeOf(T) -> InvalidEncoding` | headers and blocks that are none |
| `delta:82` | off | `size > d.in.len - d.at -> InvalidEncoding` | headers and blocks that are none and 4 more |
| `delta:91` | off | `out.len > d.left -> InvalidEncoding` | the examples of Encodings.md, with a block size that is allowed and 1 more |
| `delta:143` | off | `n > l.data.len - l.at -> InvalidEncoding` | rows of every file and 3 more |
| `delta:194` | off | `w.prefix > last.len -> InvalidEncoding` | rows of every file and 3 more |
| `alp:38` | off | `in.len < head -> InvalidEncoding` | vectors that are none and 4 more |
| `alp:40` | off | `in[0] != 0 or in[1] != 0 or in[2] < 3 or in[2] > 15 or n > std.math.maxInt(i32) -> InvalidEncoding` | vectors that are none |
| `alp:44` | off | `vectors > (in.len - head) / 4 -> InvalidEncoding` | vectors that are none |
| `alp:66` | off | `a.left == 0 -> InvalidEncoding` | vectors that are none |
| `alp:69` | off | `from > a.in.len -> InvalidEncoding` | vectors that are none |
| `alp:72` | off | `b.len < fixed -> InvalidEncoding` | vectors that are none |
| `alp:76` | off | `exponent > powers.most or factor > exponent -> InvalidEncoding` | vectors that are none |
| `alp:80` | off | `width > @bitSizeOf(F) -> InvalidEncoding` | vectors that are none |
| `alp:82` | off | `b.len - fixed < size + exceptions * (2 + @sizeOf(F)) -> InvalidEncoding` | vectors that are none |
| `alp:97` | off | `at >= count -> InvalidEncoding` | vectors that are none |
| `Schema:69` | off | `elements.len == 0 or elements.len > std.math.maxInt(u32) -> InvalidSchema` | what is no schema |
| `Schema:78` | off | `depth == 0 -> InvalidSchema` | what is no schema and 4 more |
| `Schema:83` | off | `members < 0 -> InvalidSchema` | rows of every file and 2 more |
| `Schema:85` | off | `group and e.type != null and !root -> InvalidSchema` | what is no schema |
| `Schema:113` | off | `length <= 0 -> InvalidSchema` | what is no schema and 4 more |
| `Schema:121` | off | `depth == open.len -> InvalidSchema` | what is no schema |
| `Schema:136` | off | `depth != 0 -> InvalidSchema` | what is no schema and 3 more |
| `Source:24` | off | `offset > s.size or out.len > s.size - offset -> ReadFailed` | crash |
| `File:53` | off | `source.size < 12 -> NotParquet` | files that end early |
| `File:56` | off | `std.mem.eql(u8, tail[4..], format.magic_encrypted) and std.mem.eql(u8, &head, format.magic_encrypted) -> Encrypted` | rows of every file and 2 more |
| `File:57` | off | `!std.mem.eql(u8, tail[4..], format.magic) or !std.mem.eql(u8, &head, format.magic) -> NotParquet` | rows of every file and 2 more |
| `File:59` | off | `len > source.size - 12 -> InvalidFooter` | rows of every file and 3 more |
| `File:60` | off | `len > options.footer_max -> FooterTooLarge` | a footer larger than allowed |
| `File:72` | off | `meta.num_rows < 0 -> InvalidFooter` | rows of every file and 2 more |
| `File:74` | off | `g.columns.len != schema.leaves.len or g.num_rows < 0 -> InvalidFooter` | rows of every file and 3 more |
| `File:92` | off | `c.crypto_metadata != null -> Encrypted` | rows of every file and 2 more |
| `File:93` | off | `p.len > 0 -> ExternalFile` | rows of every file and 2 more |
| `File:95` | off | `m.type != f.schema.nodes[f.schema.leaves[leaf]].type.? -> InvalidMetadata` | rows of every file and 2 more |
| `File:140` | off | `o > f.end or n > f.end - o -> InvalidIndex` | indexes that are not in the file |
| `File:164` | off | `m.num_values < 0 or m.total_compressed_size < 0 -> InvalidMetadata` | rows of every file and 3 more |
| `File:167` | off | `n.rep == 0 and values != rows or values < rows -> InvalidMetadata` | rows of every file and 2 more |
| `File:169` | off | `!empty and (offset < 4 or offset >= f.end) -> InvalidMetadata` | rows of every file and 3 more |
| `File:172` | off | `size > f.end - from -> InvalidMetadata` | rows of every file and 2 more |
| `Column:217` | off | `c.rows != c.place.rows -> CountMismatch` | columns that do not have what they say and 4 more |
| `Column:260` | off | `c.rows == 0 and rep[0] != 0 -> InvalidLevels` | columns that do not have what they say and 3 more |
| `Column:279` | off | `most > max -> InvalidLevels` | columns that do not have what they say and 3 more |
| `Column:315` | off | `bits.size(c.at + out.len, 1) > c.data.len -> InvalidPage` | pages that do not have what they say |
| `Column:330` | off | `out.len > (c.data.len - c.at) / size -> InvalidPage` | pages that do not have what they say and 4 more |
| `Column:337` | off | `out.len > stride - c.at -> InvalidPage` | pages that do not have what they say |
| `Column:393` | off | `out.len > (c.data.len - c.at) / fixed -> InvalidPage` | pages that do not have what they say and 4 more |
| `Column:403` | off | `out.len > stride - c.at -> InvalidPage` | pages that do not have what they say |
| `Column:421` | off | `v.len != fixed -> InvalidEncoding` | pages that do not have what they say and 3 more |
| `Column:433` | off | `in.len - at < 4 -> InvalidPage` | pages that do not have what they say and 4 more |
| `Column:436` | off | `n > in.len - at -> InvalidPage` | pages that do not have what they say and 4 more |
| `Column:452` | off | `most >= all.len -> InvalidEncoding` | columns that do not have what they say and 4 more |
| `Column:459` | off | `c.offset > j.from and c.offset < j.to -> InvalidPage` | pages that are left out |
| `Column:471` | off | `part.len == rest or part.len == c.options.header_max -> InvalidPage` | endless |
| `Column:479` | off | `head.compressed_page_size < 0 or head.uncompressed_page_size < 0 -> InvalidPage` | pages that do not have what they say and 4 more |
| `Column:483` | off | `compressed > c.place.end - c.offset -> InvalidPage` | rows of every file and 3 more |
| `Column:484` | off | `compressed > c.options.page_max or plain > c.options.page_max -> PageTooLarge` | columns that do not have what they say |
| `Column:494` | off | `std.hash.Crc32.hash(body) != @as(u32, @bitCast(crc)) -> ChecksumMismatch` | rows of every file and 2 more |
| `Column:508` | off | `body.len != plain -> InvalidPage` | pages that do not have what they say and 3 more |
| `Column:511` | off | `!Codec.plausible(c.place.codec, body.len, plain) -> InvalidCompressedData` | sizes that compressed data cannot have take no memory |
| `Column:523` | off | `c.dictionary != null or c.left != c.place.values -> InvalidPage` | columns that do not have what they say and 3 more |
| `Column:524` | off | `h.num_values < 0 -> InvalidPage` | columns that do not have what they say and 4 more |
| `Column:525` | off | `h.encoding != .plain and h.encoding != .plain_dictionary -> UnsupportedEncoding` | columns that do not have what they say and 3 more |
| `Column:535` | off | `n > room -> InvalidPage` | columns that do not have what they say and 4 more |
| `Column:558` | off | `num_values < 0 -> InvalidPage` | pages that do not have what they say and 4 more |
| `Column:560` | off | `n > c.left -> CountMismatch` | columns that do not have what they say and 4 more |
| `Column:588` | off | `n > data.len -> InvalidPage` | levels in the deprecated bit-packed order |
| `Column:599` | off | `d.len < 4 -> InvalidPage` | pages that do not have what they say and 4 more |
| `Column:601` | off | `n > d.len - 4 -> InvalidPage` | pages that do not have what they say and 4 more |
| `Column:609` | off | `h.num_nulls < 0 or h.num_rows < 0 -> InvalidPage` | pages that do not have what they say |
| `Column:610` | off | `h.repetition_levels_byte_length < 0 or h.definition_levels_byte_length < 0 -> InvalidPage` | pages that do not have what they say and 4 more |
| `Column:613` | off | `rep > body.len or def > body.len - rep or rep + def > plain -> InvalidPage` | pages that do not have what they say and 4 more |
| `Column:643` | off | `c.dictionary == null -> InvalidPage` | columns that do not have what they say and 4 more |
| `Column:647` | off | `t != .boolean -> UnsupportedEncoding` | encodings that are not for the type and 3 more |
| `Column:670` | off | `data.len % size != 0 -> InvalidPage` | rows of every file and 2 more |
| `Rows:126` | off | `!try c.fill() -> ColumnsDisagree` | rows of every file and 6 more |
| `Rows:253` | off | `e == error.OutOfMemory -> OutOfMemory` | out of memory on the way to a row |
| `Rows:285` | off | `try x.fill() -> ColumnsDisagree` | rows of every file and 2 more |
| `Rows:334` | off | `def != n.def - 1 -> ColumnsDisagree` | levels that say something else than those around them and 1 more |
| `Rows:339` | off | `try x.rep() != rep or try x.def() != def -> ColumnsDisagree` | rows of every file and 5 more |
| `Rows:350` | off | `try c.rep() != rep or try c.def() != n.def -> ColumnsDisagree` | rows of every file and 6 more |
| `Rows:362` | off | `n.logical == .finite_vector and len != n.logical.finite_vector -> ColumnsDisagree` | a vector of another length than the schema says |
| `value:31` | off | `n > e.left -> RowTooLarge` | a limit for each row |
| `value:258` | off | `b.len > decimal_max -> ValueTooLong` | decimals that are too long |
| `Bloom:25` | off | `end > source.size or offset >= end -> InvalidBloomFilter` | headers that are none |
| `Bloom:34` | off | `h.algorithm != .block or h.hash != .xxhash or h.compression != .uncompressed -> UnsupportedBloomFilter` | headers that are none |
| `Bloom:35` | off | `h.num_bytes <= 0 or @rem(h.num_bytes, block_size) != 0 -> InvalidBloomFilter` | headers that are none |
| `Bloom:38` | off | `size > end - at -> InvalidBloomFilter` | headers that are none |
| `Pages:64` | off | `offset < at or offset > of.end or size > of.end - offset -> InvalidIndex` | an index by hand |
| `Pages:65` | off | `i == 0 and row != 0 or row >= row_end or row_end > of.rows -> InvalidIndex` | an index by hand and 1 more |
| `Pages:69` | off | `all.len == 0 and of.rows > 0 -> InvalidIndex` | an index by hand |
| `Pages:74` | off | `c.null_pages.len != n or c.min_values.len != n or c.max_values.len != n -> InvalidIndex` | an index by hand |
| `Pages:75` | off | `x.len != n -> InvalidIndex` | an index by hand |
| `Pages:103` | off | `part.len > max -> IndexTooLarge` | an index by hand |
| `thrift:71` | changed | `std.math.add(i16, last, delta)` is `std.math.add(i16, last, @min(delta, 1))` | rows of every file and 19 more |
| `thrift:174` | changed | `if (element) try r.byte() == 1 else kind == .true` is `(if (element) kind == .true else kind == .true)` | an index by hand and 2 more |
| `snappy:54` | changed | `n = (tag >> 2 & 7) + 4;` is `n = (tag >> 2 & 7) + 1;` | elements of the format description and 10 more |
| `snappy:36` | changed | `const bytes = n - 59;` is `const bytes = n - 60 + @intFromBool(n < 62);` | elements of the format description |
| `lz4:22` | changed | `if (c != 255) return n;` is `if (c != 254) return n;` | what is compressed, decompressed and 6 more |
| `lz4:101` | changed | `if (framed(in, out)) return;` is `` | data that is shorter or longer than its page and 6 more |
| `hybrid:59` | changed | `h.left = n * 8;` is `h.left = n;` | what is encoded, decoded and 7 more |
| `hybrid:63` | changed | `@min(rest.len, n * h.width)` is `n * h.width` | what is no run and 4 more |
| `delta:104` | changed | `v +%= o.* +% d.min;` is `v +%= o.*;` | what is encoded, decoded and 8 more |
| `delta:117` | changed | `var n = c.total -\| 1;` is `var n = c.total;` | what is encoded, decoded and 7 more |
| `delta:220` | changed | `p.now ^= 1;` is `` | strings of Encodings.md and 2 more |
| `delta:202` | changed | `if (used > 0) break;` is `` | strings of Encodings.md and 2 more |
| `alp:91` | changed | `v.* = x * up * down;` is `v.* = x * (up * down);` | rows of every file and 3 more |
| `alp:90` | changed | `w +% base` is `w +% base *% 0` | the worked example of AlpEncoding.md and 4 more |
| `Schema:106` | changed | `n.rep += 1;` is `` | the examples of lists and maps in LogicalTypes.md and 8 more |
| `Schema:284` | changed | `if (s.nodes[e].repetition == .repeated) return whole;` is `` | the examples of lists and maps in LogicalTypes.md |
| `Schema:285` | changed | `if (std.mem.eql(u8, rn.name, "array")) return whole;` is `` | the examples of lists and maps in LogicalTypes.md |
| `Schema:167` | changed | `.map, .map_key_value => .map,` is `.map => .map, .map_key_value => .none,` | the examples of lists and maps in LogicalTypes.md |
| `Schema:222` | changed | `.fixed_len_byte_array => d.precision <= digits(n.length),` is `.fixed_len_byte_array => true,` | annotations that do not fit their type are left out |
| `File:161` | changed | `d > 0 and d < offset` is `d < offset` | rows of every file and 5 more |
| `File:175` | changed | `shortened(f.meta.created_by orelse "")` is `false` | rows of every file and 4 more |
| `Column:618` | changed | `if (h.is_compressed == false or rest.len == 0) rest` is `if (h.is_compressed == false) rest` | pages of both versions, and a dictionary and 6 more |
| `Column:365` | changed | `const low = comptime zip(0);` is `const low = comptime zip(8);` | rows of every file and 2 more |
| `Column:261` | changed | `c.rows += count(rep, 0);` is `c.rows += n;` | pages of both versions, and a dictionary and 7 more |
| `Column:273` | changed | `bits.unpackHighFirst(out, b.in, b.next, levelWidth(max));` is `bits.unpack(u8, out, b.in, b.next, levelWidth(max));` | levels in the deprecated bit-packed order |
| `Rows:375` | changed | `if (try r.cursor(node).rep() != level) break;` is `if (try r.cursor(node).rep() != level or true) break;` | rows of every file and 5 more |
| `value:51` | changed | `- 2440588)` is `- 2440587)` | rows of every file and 3 more |
| `value:49` | changed | `std.mem.readInt(i32, v[i][8..12], .little)` is `std.mem.readInt(u32, v[i][8..12], .little)` | rows of every file and 3 more |
| `value:264` | changed | `limbs[k / 4] \|= @as(u32, if (negative) ~c else c)` is `limbs[k / 4] \|= @as(u32, c)` | decimals, dates and strings and 4 more |
| `bounds:32` | changed | `if (o == .int96) null else o,` is `o,` | bounds that are not to be used |
| `bounds:47` | changed | `!node.logical.int.signed) .uint32` is `false) .uint32` | bounds that are not to be used |
| `bounds:48` | changed | `!node.logical.int.signed) .uint64` is `false) .uint64` | bounds that are not to be used |
| `bounds:130` | changed | `const sign: u8 = if (negative) 0xff else 0;` is `const sign: u8 = 0;` | orders of parquet.thrift |
| `bounds:158` | changed | `if (min) \|v\| if (!o.valid(node, v) or o.isNan(v)) {` is `if (min) \|v\| if (!o.valid(node, v)) {` | what bounds of floating point numbers say and 1 more |
| `bounds:161` | changed | `if (max) \|v\| if (!o.valid(node, v) or o.isNan(v)) {` is `if (max) \|v\| if (!o.valid(node, v)) {` | what bounds of floating point numbers say and 2 more |
| `bounds:200` | changed | `o.compare(max, l) == .lt` is `o.compare(max, l) != .gt` | what bounds of floating point numbers say and 1 more |
| `bounds:201` | changed | `o.compare(min, h) == .gt` is `o.compare(min, h) != .lt` | what bounds of floating point numbers say and 1 more |
| `bounds:199` | changed | `return b.nans != 0;` is `break;` | what bounds of floating point numbers say and 1 more |
| `bounds:179` | changed | `.boolean, .int32, .int64, .float, .double => b =` is `.boolean, .int32, .int64, .float, .double, .uint32, .bytes => b =` | bounds that are not to be used and 1 more |
| `bounds:192` | changed | `return if (v <= most) v else null;` is `return if (v <= most) v else v;` | bounds that are not to be used |
| `Bloom:49` | changed | `(h >> 32) * b.blocks >> 32` is `h % b.blocks` | a filter made by parquet-mr and 1 more |
| `Bloom:74` | changed | `low *% salt >> @splat(27)` is `low *% salt >> @splat(28)` | a filter made by parquet-mr and 1 more |
| `Pages:81` | changed | `c.null_pages[i] and of.node.def > 0` is `c.null_pages[i]` | an index by hand |
| `Pages:81` | changed | `(c.null_counts == null or p.bounds.nulls != null)` is `true` | an index by hand |
| `Pages:118` | changed | `x.first_row <= r;` is `x.first_row < r;` | an index by hand and 2 more |
| `File:112` | changed | `all.len == f.schema.leaves.len` is `leaf < all.len` | column orders that are not one for each column |
| `Column:458` | changed | `if (c.offset == j.from) c.offset = j.to;` is `` | pages that are left out and 2 more |
| `Rows:138` | changed | `if (left == 0) return;` is `if (left <= 1) return;` | rows from the middle on |
| `Bloom:69` | changed | `for (words, @as([8]u32, mask(h))) \|*x, m\| x.* \|= m;` is `for (words, @as([8]u32, mask(h))) \|*x, m\| x.* = m;` | written anew: dictionaries and Bloom filters and 2 more |
| `thrift:226` | changed | `if (id > last and id - last < 16)` is `if (id > last and id - last < 17)` | fields far from each other |
| `thrift:248` | changed | `if (v.len < 15) try` is `if (v.len < 16) try` | what is written is read |
| `thrift:235` | changed | `bool => try out.append(gpa, if (v) 1 else 2),` is `bool => try out.append(gpa, if (v) 1 else 1),` | written anew: dictionaries and Bloom filters and 7 more |
| `lz4:88` | changed | `} else at = try after(block, room, at);` is `} else at += try decode(block, room[at..]);` | frames |
| `value:30` | changed | `const n = 1 + bytes / 64;` is `const n = bytes / 64;` | a limit for each row |
| `value:32` | changed | `e.left -= n;` is `` | a limit for each row |
| `value:30` | changed | `const n = 1 + bytes / 64;` is `const n = 1 + bytes / 65536;` | a row that sees the same values again and again and 2 more |
| `codec:36` | changed | `.zstd => in / 4 *\| (128 << 10),` is `.zstd => in / 4 *\| (127 << 10),` | the most that Zstandard can make of a few bytes |
| `bounds:127` | changed | `const negative = a.len > 0 and a[0]` is `const negative = a[0]` | a decimal without bytes is zero |
| `bounds:128` | changed | `(b.len > 0 and b[0] >= 0x80)` is `(b[0] >= 0x80)` | a decimal without bytes is zero |
| `value:110` | changed | `if (v.len == 16) try writeUuid(w, v[0..16]) else try writeBinary(w, v)` is `try writeUuid(w, v[0..16])` | a bound that is shorter than a UUID |
| `Rows:337` | changed | `const x = &r.cursors[l].?;` is `r.effort.left += 1; const x = &r.cursors[l].?;` | columns that have nothing in a row count |
| `Rows:64` | changed | `new - old > m.max -\| m.used` is `new - old > m.max` | the columns of a row group share their memory |
| `Rows:183` | changed | `if (after < x.end_leaf) after` is `if (true) after` | BUILD files +- run test files +- compile test files debug native 1 errors src/Rows.zig:184:32: error: comparison of 'u32' with null const next_one = first != null or i == 0 or x.end == s.nodes[x.parent].end and 1 more |
| `Rows:188` | changed | `else nodes[x.end].next` is `else x.end` | rows of some of the columns and 2 more |
| `Rows:205` | changed | `before.next = @intCast(l)` is `before.next = before.next` | rows of every file and 5 more |
| `Rows:98` | changed | `e == error.OutOfMemory and m.full` is `e == error.OutOfMemory` | BUILD files +- run test files +- compile test files debug native 1 errors src/Rows.zig:97:12: error: unused function parameter fn why(m: *const Memory, e: anytype) (@TypeOf(e) || error{MemoryMax}) { ^ error: 1 compilation errors failed command: /home/agent/.local/zig-0.17.0-p2/zig test -fno-llvm -fno-lld  |
| `Rows:94` | changed | `m.used -= b.len;` is `` | the columns of a row group share their memory |
| `Rows:222` | changed | `@max(ahead_least, ahead_all / @max(1, columns))` is `ahead_all` | BUILD files +- run test files +- compile test files debug native 1 errors src/Rows.zig:220:36: error: unused function parameter fn shared(options: Column.Options, columns: usize) Column.Options { ^~~~~~~ error: 1 compilation errors failed command: /home/agent/.local/zig-0.17.0-p2/zig test -fno-llvm -fno-l |
| `flat:11` | off | `at > b.len or b.len - at < @sizeOf(T) -> InvalidMetadata` | what is written is read and 2 more |
| `flat:35` | off | `len < 4 or len % 2 != 0 or len > b.len - fields -> InvalidMetadata` | rows of every stream and file of Arrow and 1 more |
| `flat:71` | off | `len > (t.b.len - at - 4) / size -> InvalidMetadata` | what is written is read and 1 more |
| `IpcWriter:105` | off | `b.columns.len != w.schema.fields.len -> InvalidBatch` | another dictionary, or none of the columns |
| `IpcWriter:107` | off | `c.len != b.len or !c.field.same(f) or (c.dictionary == null) != (f.dictionary == null) -> InvalidBatch` | arrays that do not fit their fields |
| `IpcWriter:123` | off | `w.options.format == .file -> DictionaryReplaced` | another dictionary, or none of the columns and 1 more |
| `IpcWriter:128` | off | `p.field != a.field and !p.field.sameValues(a.field) -> InvalidBatch` | arrays that do not fit their fields |
| `encode:43` | changed | `held = std.math.shr(u64, v, width - n);` is `held = 0;` | what is encoded, decoded and 7 more |
| `encode:112` | changed | `const used = (n + mini - 1) / mini;` is `const used = n / mini;` | the examples of Encodings.md and 4 more |
| `encode:108` | changed | `least = @min(least, @as(I, @bitCast(x.*)));` is `least = @bitCast(@min(@as(T, @bitCast(least)), x.*));` | the examples of Encodings.md |
| `encode:52` | changed | `return 64 - @as(u7, @clz(most));` is `return @max(1, 64 - @as(u7, @clz(most)));` | the examples of Encodings.md |
| `compress:44` | changed | `const n = @min(in.len - i, 1 << 16);` is `const n = @min(in.len - i, 1 << 18);` | distances and lengths where the formats have their limits |
| `compress:125` | changed | `if (i - old > std.math.maxInt(u16) or` is `if (i - old > std.math.maxInt(u16) + 1 or` | distances and lengths where the formats have their limits |
| `compress:181` | changed | `const start_margin = 12 - 4;` is `const start_margin = 0;` | LZ4 blocks end as their format wants it |
| `compress:182` | changed | `const end_margin = 5;` is `const end_margin = 4;` | LZ4 blocks end as their format wants it |
| `compress:156` | changed | `if (left >= 4 and left <= 11 and offset < 2048) {` is `if (left >= 4 and left <= 12 and offset < 2048) {` | what is compressed, decompressed and 1 more |
| `compress:156` | changed | `if (left >= 4 and left <= 11 and offset < 2048) {` is `if (left >= 4 and left <= 11 and offset < 2049) {` | distances and lengths where the formats have their limits |
| `compress:169` | changed | `const bytes: usize = if (n < 256) 1 else 2;` is `const bytes: usize = if (n < 257) 1 else 2;` | what is compressed, decompressed |
| `flat:141` | changed | `len = std.mem.alignForward(usize, len, size);` is `` | what is written is read |
| `flat:189` | changed | `try b.pad(@max(4, alignment), 4);` is `try b.pad(@min(4, alignment), 4);` | elements lie where their size wants it |
| `IpcWriter:214` | changed | `const smaller = small.items.len < plain.len;` is `const smaller = true;` | what does not get smaller is stored as it is |
| `IpcWriter:122` | changed | `from = old.parts;` is `from = 0;` | Arrow written anew has the same rows and 1 more |
| `IpcWriter:133` | changed | `.delta = i > 0` is `.delta = i > 1` | memory for dictionaries has a limit, also where their parts are empty and 1 more |
| `IpcWriter:198` | changed | `sum += @popCount(b[n / 8] & (@as(u8, 1) << @intCast(n % 8)) - 1);` is `sum += @popCount(b[n / 8]);` | what the check of an array accepts can be written and read |
| `IpcWriter:336` | changed | `.{ .i32 = @as(i32, x.bytes) * 8 }` is `.none` | Arrow written anew has the same rows |
| `IpcWriter:177` | changed | `try p.buffer(if (n == 0) zeros[0 .. count * width] else` is `try p.buffer(if (a.offsets.len == 0) zeros[0 .. count * width] else` | what the check of an array accepts can be written and read |
| `IpcWriter:127` | changed | `for (parts[@min(from, parts.len -\| 1)..]) \|*p\| {` is `for (parts[0..0]) \|*p\| {` | Arrow written anew has the same rows and 2 more |
| `Writer:104` | off | `c.len != schema.leaves.len -> InvalidSchema` | columns of a group that do not agree, and levels that do not fit |
| `Writer:109` | off | `!Compressor.supports(o.codec) -> UnsupportedCodec` | batches that do not fit are refused |
| `Writer:110` | off | `!allowed(node.type.?, o.encoding) -> UnsupportedEncoding` | batches that do not fit are refused |
| `Writer:212` | off | `file.schema.leaves.len != w.chunks.len -> InvalidSchema` | columns of a group that do not agree, and levels that do not fit |
| `Writer:321` | off | `(b.def == null) != (n.def == 0) or (b.rep == null) != (n.rep == 0) -> InvalidBatch` | batches that do not fit are refused |
| `Writer:323` | off | `d.len != b.len -> InvalidBatch` | batches that do not fit are refused |
| `Writer:326` | off | `x > n.def -> InvalidBatch` | batches that do not fit are refused |
| `Writer:331` | off | `r.len != b.len -> InvalidBatch` | columns of a group that do not agree, and levels that do not fit |
| `Writer:332` | off | `x > n.rep -> InvalidBatch` | columns of a group that do not agree, and levels that do not fit |
| `Writer:333` | off | `b.len > 0 and r[0] != 0 and c.all_entries + c.entries == 0 -> InvalidBatch` | batches that do not fit are refused |
| `Writer:335` | off | `b.values != n.type.? or b.values.len() != present -> InvalidBatch` | batches that do not fit are refused |
| `Writer:337` | off | `x.len > std.math.maxInt(i32) -> PageTooLarge` | nothing |
| `Writer:338` | off | `x.len != n.length -> InvalidBatch` | batches that do not fit are refused |
| `Writer:375` | off | `p.entries > std.math.maxInt(i32) - c.entries -> PageTooLarge` | nothing |
| `Writer:847` | off | `c.all_rows != w.chunks[0].all_rows -> RowsDisagree` | columns of a group that do not agree, and levels that do not fit |
| `arrow:182` | off | `n > budget.* -> InvalidMetadata` | fields that share their bytes, and a dictionary of an unknown kind |
| `arrow:189` | off | `depth == depth_max -> InvalidSchema` | schemas that are refused |
| `arrow:203` | off | `try d.get(i16, 3, 0) != 0 -> UnsupportedType` | fields that share their bytes, and a dictionary of an unknown kind |
| `arrow:232` | off | `id == 0 -> InvalidSchema` | guarded: Arrow, as it is and damaged |
| `arrow:241` | off | `wanted != null and children.len != wanted -> InvalidSchema` | schemas that are refused |
| `arrow:260` | off | `precision < 1 or precision > most -> InvalidSchema` | rows of every stream and file of Arrow and 2 more |
| `arrow:271` | off | `try t.get(i32, 1, 32) != bits -> InvalidSchema` | schemas that are refused |
| `arrow:291` | off | `children.len > 128 -> InvalidSchema` | a union that does not say what stands for its members |
| `arrow:293` | off | `g.len != children.len -> InvalidSchema` | rows of every stream and file of Arrow and 2 more |
| `arrow:299` | off | `seen >> to.* & 1 != 0 -> InvalidSchema` | schemas that are refused |
| `arrow:310` | off | `pair.type != .@"struct" or pair.children.len != 2 or pair.dictionary != null -> InvalidSchema` | schemas that are refused |
| `arrow:315` | off | `ends.type != .int or !ends.type.int.signed or ends.type.int.bits == 8 or ends.dictionary != null -> InvalidSchema` | schemas that are refused |
| `arrow:355` | off | `len > std.math.maxInt(usize) >> 8 -> InvalidArray` | arrays that do not fit their fields |
| `arrow:356` | off | `a.validity.len > 0 and a.validity.len < bitmap(len) -> InvalidArray` | arrays that do not fit their fields |
| `arrow:357` | off | `(c.dictionary == null) != (c.field.dictionary == null) -> InvalidArray` | arrays that do not fit their fields |
| `arrow:360` | off | `a.data.len < len * (d.index.bits / 8) -> InvalidArray` | arrays that do not fit their fields |
| `arrow:364` | off | `a.validity.len > 0 and !t.layout().validity -> InvalidArray` | arrays that do not fit their fields |
| `arrow:365` | off | `a.children.len != a.field.children.len -> InvalidArray` | arrays with something wrong in one place |
| `arrow:366` | off | `c.field != f and !c.field.same(f) -> InvalidArray` | arrays that do not fit their fields |
| `arrow:369` | off | `a.data.len < all -> InvalidArray` | guarded: Arrow, as it is and damaged and 1 more |
| `arrow:372` | off | `a.data.len < bitmap(len) -> InvalidArray` | what the check of an array accepts can be written and read |
| `arrow:377` | off | `a.offsets.len < len * w or a.sizes.len < len * w -> InvalidArray` | what the check of an array accepts can be written and read |
| `arrow:381` | off | `r.from > end or r.len > end - r.from -> InvalidArray` | what the check of an array accepts can be written and read |
| `arrow:386` | off | `a.children[0].len < all -> InvalidArray` | what the check of an array accepts can be written and read |
| `arrow:389` | off | `c.len < len -> InvalidArray` | what the check of an array accepts can be written and read and 1 more |
| `arrow:398` | off | `which >= a.buffers.len -> InvalidArray` | guarded: Arrow, as it is and damaged and 2 more |
| `arrow:400` | off | `from > b.len or n > b.len - from -> InvalidArray` | arrays with something wrong in one place |
| `arrow:403` | off | `u.dense and a.offsets.len < len * 4 -> InvalidArray` | what the check of an array accepts can be written and read |
| `arrow:407` | off | `id >= lens.len -> InvalidArray` | guarded: Arrow, as it is and damaged |
| `arrow:409` | off | `place >= lens[id] orelse return error.InvalidArray -> InvalidArray` | guarded: Arrow, as it is and damaged and 1 more |
| `arrow:414` | off | `all.len != a.children[1].len or all.validity.len > 0 -> InvalidArray` | arrays with something wrong in one place |
| `arrow:418` | off | `end <= last -> InvalidArray` | arrays with something wrong in one place |
| `arrow:421` | off | `last < len -> InvalidArray` | what the check of an array accepts can be written and read and 1 more |
| `arrow:432` | off | `a.offsets.len < (a.len + 1) * w -> InvalidArray` | guarded: Arrow, as it is and damaged and 1 more |
| `arrow:433` | off | `!switch (w) { 4 => rising(u32, a.offsets, a.len, end), else => rising(u64, a.offsets, a.len, end), } -> InvalidArray` | guarded: Arrow, as it is and damaged and 1 more |
| `arrow:627` | off | `n.value_ptr.* > n.key_ptr.*.len() -> InvalidIndex` | indices that are not in their dictionaries and 1 more |
| `arrow:653` | off | `n >= d.len() -> InvalidIndex` | arrays with something wrong in one place |
| `ipc:117` | off | `!got.value_ptr.*.field.sameValues(f) -> InvalidDictionary` | schemas that are refused |
| `ipc:134` | off | `s.once and e.dictionary.parts.items.len > 0 -> InvalidDictionary` | a file has each dictionary once |
| `ipc:143` | off | `body.len > left -> TooLarge` | a dictionary with more bytes than its limit |
| `ipc:150` | off | `s.held > s.options.dictionaries_max -> TooLarge` | memory for dictionaries has a limit, also where their parts are empty |
| `ipc:189` | off | `try c.get(i8, 1, 0) != 0 -> UnsupportedCodec` | batches with parts that no column has, or compressed in another way |
| `ipc:199` | off | `c.len != len -> InvalidArray` | guarded: Arrow, as it is and damaged |
| `ipc:201` | off | `d.node != d.nodes.len or d.next != d.buffers.len -> InvalidArray` | batches with parts that no column has, or compressed in another way |
| `ipc:207` | off | `d.node == d.nodes.len -> InvalidArray` | nodes and counts of views that do not fit and 1 more |
| `ipc:211` | off | `nulls > len -> InvalidArray` | nodes and counts of views that do not fit |
| `ipc:225` | off | `nulls != 0 -> UnsupportedVersion` | nodes and counts of views that do not fit |
| `ipc:239` | off | `d.view == counts.len -> InvalidArray` | nodes and counts of views that do not fit |
| `ipc:242` | off | `n < 0 or n > d.buffers.len - d.next -> InvalidArray` | nodes and counts of views that do not fit |
| `ipc:259` | off | `b.len < arrow.bitmap(a.len) -> InvalidArray` | nodes and counts of views that do not fit |
| `ipc:266` | off | `d.next == d.buffers.len -> InvalidArray` | nodes and counts of views that do not fit and 2 more |
| `ipc:270` | off | `from < 0 or len < 0 or from > d.body.len or len > d.body.len - @as(usize, @intCast(from)) -> InvalidArray` | buffers of a body and 2 more |
| `ipc:273` | off | `b.len < 8 -> InvalidCompressedData` | buffers of a body |
| `ipc:278` | off | `n > d.room -> TooLarge` | buffers of a body |
| `ipc:279` | off | `!Codec.plausible(if (d.codec == .lz4) .lz4_raw else .zstd, b.len, n) -> InvalidCompressedData` | buffers of a body |
| `ipc:289` | off | `b.len > d.room -> TooLarge` | buffers of a body |
| `ipc:331` | off | `m.kind != .schema -> UnexpectedMessage` | rows of every stream and file of Arrow and 1 more |
| `ipc:332` | off | `m.body != 0 -> InvalidMetadata` | a schema with a body |
| `ipc:353` | off | `m.body > s.shared.options.body_max -> TooLarge` | what is no file, and limits of messages |
| `ipc:412` | off | `source.size < head.len + tail.len -> NotArrow` | what is no file, and limits of messages |
| `ipc:415` | off | `!std.mem.eql(u8, head[0..6], magic) or !std.mem.eql(u8, tail[4..], magic) -> NotArrow` | what is no file, and limits of messages |
| `ipc:417` | off | `n > source.size - head.len - tail.len -> InvalidMetadata` | guarded: Arrow, as it is and damaged |
| `ipc:418` | off | `n > options.metadata_max -> TooLarge` | what is no file, and limits of messages and 1 more |
| `ipc:436` | off | `m.kind != .dictionary -> UnexpectedMessage` | files whose index means other messages, and limits of their parts |
| `ipc:458` | off | `offset < 0 or metadata < 8 or body < 0 -> InvalidMetadata` | rows of every stream and file of Arrow and 1 more |
| `ipc:460` | off | `b.offset > end or b.metadata > end - b.offset or b.body > end - b.offset - b.metadata -> InvalidMetadata` | rows of every stream and file of Arrow and 1 more |
| `ipc:468` | off | `m.kind != .batch -> UnexpectedMessage` | files whose index means other messages, and limits of their parts |
| `ipc:480` | off | `b.metadata > f.shared.options.metadata_max or b.body > f.shared.options.body_max -> TooLarge` | files whose index means other messages, and limits of their parts |
| `ipc:486` | off | `n != all.len - head -> InvalidMetadata` | guarded: Arrow, as it is and damaged and 1 more |
| `ipc:488` | off | `m.body > b.body -> InvalidMetadata` | guarded: Arrow, as it is and damaged |
| `Writer:233` | changed | `if (!b.known or o.compare(low, b.low.items) == .lt)` is `if (!b.known or o.compare(low, b.low.items) == .gt)` | written anew: dictionaries and Bloom filters and 7 more |
| `Writer:397` | changed | `if (c.bloom.len > 0 and i == before) c.mark(raw);` is `if (c.bloom.len > 1 << 40 and i == before) c.mark(raw);` | written anew: dictionaries and Bloom filters and 2 more |
| `Writer:428` | changed | `other[v.len - 1] ^= 0x80;` is `` | zeros have both signs in bounds and in Bloom filters |
| `Writer:402` | changed | `if (done < values.len) try c.spell(gpa);` is `if (done < values.len) c.dictionary = null;` | written anew: lengths as deltas, Zstandard, small dictionaries and 3 more |
| `Writer:492` | changed | `if (float) c.nans += @intFromBool(std.math.isNan(v));` is `` | written anew: dictionaries and Bloom filters and 6 more |
| `Writer:465` | changed | `if (o == .float16 and o.isNan(v)) {` is `if (false) {` | written anew: dictionaries and Bloom filters and 6 more |
| `Writer:632` | changed | `.is_compressed = compressed,` is `.is_compressed = true,` | written anew: deltas of integers, LZ4, version 2, short bounds and 1 more |
| `Writer:642` | changed | `c.uncompressed += c.pages.items.len - start - stored.len + body.items.len;` is `c.uncompressed += c.pages.items.len - start;` | sizes of chunks, and decimals without bytes |
| `Writer:645` | changed | `.first_row_index = @intCast(c.all_rows)` is `.first_row_index = @intCast(c.all_entries)` | written anew: plain, Snappy, small pages and 2 more |
| `Writer:763` | changed | `z[z.len - 1] = 0x80;` is `` | zeros have both signs in bounds and in Bloom filters |
| `Writer:779` | changed | `if (n < v.len) {` is `if (false) {` | bounds that are cut off |
| `Writer:816` | changed | `if (v[n] == 0xff) continue;` is `` | written anew: prefixes, gzip, bounds of a byte and 1 more |
| `Writer:826` | changed | `const next: u21 = if (point == 0xd7ff) 0xe000 else point + 1;` is `const next: u21 = point + 1;` | bounds that are cut off |
| `Writer:911` | changed | `for (locations) \|*l\| l.offset += @intCast(first);` is `` | written anew: dictionaries and Bloom filters and 7 more |
| `Writer:999` | changed | `up = up and l != .gt and h != .gt;` is `up = up and l != .gt;` | written anew: plain, Snappy, small pages and 2 more |
| `Writer:1000` | changed | `down = down and l != .lt and h != .lt;` is `down = down and h != .lt;` | written anew: plain, Snappy, small pages and 3 more |
| `Writer:1010` | changed | `.nan_counts = if (o.isFloat()) nans else null,` is `.nan_counts = null,` | zeros have both signs in bounds and in Bloom filters |
| `Writer:865` | changed | `x.meta_data.?.bloom_filter_length = @intCast(w.header.items.len + c.bloom.len);` is `x.meta_data.?.bloom_filter_length = @intCast(c.bloom.len);` | a page of nothing but NaN, and where a Bloom filter ends |
| `Writer:797` | changed | `while (n > 0 and v[n] & 0xc0 == 0x80) {` is `while (false) {` | bounds that are cut off |
| `arrow:494` | changed | `if (n <= 12) return v[4..][0..n];` is `if (n < 12) return v[4..][0..n];` | rows of every stream and file of Arrow and 3 more |
| `ipc:144` | changed | `const own = try a.dupe(u8, body);` is `const own = body;` | rows of every stream and file of Arrow and 6 more |
| `ipc:135` | changed | `.version = e.dictionary.version +% 1` is `.version = e.dictionary.version` | a dictionary that takes the place of another one is written again |
| `ipc:302` | changed | `if (std.mem.readInt(i32, b[at..][0..4], .little) > 12) {` is `if (std.mem.readInt(i32, b[at..][0..4], .little) > 13) {` | views of the other order of bytes |
| `arrow:522` | changed | `if (stops.integer(mid) > i) high = mid` is `if (stops.integer(mid) >= i) high = mid` | rows of every stream and file of Arrow and 2 more |
| `Writer:823` | changed | `if (!std.unicode.utf8ValidateSlice(v[from..n])) return null;` is `if (n - from > 4) return null;` | bounds that are cut off |
| `ipc:155` | changed | `e.held = e.memory.queryCapacity();` is `e.held = 0;` | memory for dictionaries has a limit, also where their parts are empty |
| `arrow:654` | changed | `len = @max(len, n + 1);` is `len = 0;` | indices that are not in their dictionaries and 1 more |
| `arrow:657` | changed | `got.value_ptr.* = @max(len, if (got.found_existing) got.value_ptr.* else 0);` is `got.value_ptr.* = len;` | indices in dictionaries that were replaced |
| `arrow:586` | changed | `if (d.ends.items[mid] > i) high = mid` is `if (d.ends.items[mid] >= i) high = mid` | parts of a dictionary |
| `arrow:636` | changed | `if (k.version != d.version) {` is `if (false) {` | indices in dictionaries that were replaced |
| `arrow:724` | changed | `try effort.spend(64 * a.field.metadata.len);` is `` | a name that is looked for in all metadata counts |
| `ipc:422` | changed | `f.shared.once = true;` is `` | a file has each dictionary once |
| `Writer:464` | changed | `if (o == .decimal and raw.len == 0) "\x00" else raw` is `raw` | sizes of chunks, and decimals without bytes |
