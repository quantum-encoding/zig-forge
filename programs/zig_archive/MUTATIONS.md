# zig_archive mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [PATTERN]]` breaks a copy of the code in one place at a
time and runs the tests on it. It switches off every check that refuses something
(`if (...) return error.X`), and makes the changes listed in `tools/mutations.txt`.

Run on 26 December 2026 with the forge's Zig 0.17.0-p2, Debug, x86_64 Linux. Line numbers are
those of the runs, of which there were several. "crash" means that the tests stopped at a
safety check.

**218 of 219 were noticed.** The other is the check in `zip.Source.get` that a read is within
the file. All its callers have made sure of that before, so no test can reach it; it stays in
case one of them is changed.

The first passes left some unnoticed. Two checks could never refuse anything that a later one
did not, and were removed; for the others there are tests now. Two of these were blind for
reasons worth knowing: Linux takes setuid away by itself when a file is written to, so only an
empty file shows whether it is dropped here, and numbers of files repeat in joined cpio
archives only if the test makes them.

| Place | Mutation | Noticed by |
|---|---|---|
| `cpio:127` | `r.left == 0 and r.sum != want -> BadChecksum` | cpio that is refused |
| `cpio:165` | `return @intCast((4 - r.at % 4) % 4); => return @intCast(4 - r.at % 4);` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; what GNU cpio and busybox wrote is written again, byte for byte; cpio that is refused; memory that runs out; a tree from cpio |
| `cpio:183` | `e.size != 0 -> Ambiguous` | cpio that is refused |
| `cpio:204` | `r.options.trailing != .join or r.at % 4 != 1 -> TrailingData` | cpio that is refused |
| `cpio:213` | `!summed and !std.mem.eql(u8, h[0..6], "070701") -> BadHeader` | cpio that is refused |
| `cpio:215` | `summed != (r.summed orelse summed) -> Ambiguous` | cpio that is refused |
| `cpio:220` | `name_len < 2 -> BadHeader` | cpio that is refused |
| `cpio:221` | `name_len - 1 > r.options.max_name -> LimitExceeded` | cpio that is refused |
| `cpio:230` | `std.mem.indexOfScalar(u8, name, 0) != name_len - 1 -> BadHeader` | cpio that is refused |
| `cpio:248` | `e.size != 0 -> Ambiguous` | cpio that is refused |
| `cpio:251` | `r.padding = (4 - e.size % 4) % 4; => r.padding = 0;` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; what GNU cpio and busybox wrote is written again, byte for byte; cpio that is refused; memory that runs out; a tree from cpio |
| `cpio:254` | `e.kind() == .file and e.size > 0) f[12] else null; => e.size > 0) f[12] else null;` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; cpio that is refused |
| `cpio:295` | `w.left != 0 -> WrongSize` | what does not fit or makes no sense is not written |
| `cpio:296` | `std.mem.eql(u8, e.name, trailer) -> BadEntry` | what does not fit or makes no sense is not written |
| `cpio:299` | `e.size == 0 -> BadEntry` | what does not fit or makes no sense is not written |
| `cpio:301` | `e.size != 0 -> BadEntry` | what does not fit or makes no sense is not written |
| `cpio:309` | `bytes.len > w.left -> WrongSize` | what does not fit or makes no sense is not written |
| `cpio:324` | `w.left != 0 -> WrongSize` | what does not fit or makes no sense is not written |
| `cpio:331` | `e.name.len == 0 or e.name.len >= std.math.maxInt(u32) or std.mem.indexOfScalar(u8, e.name, 0) != null -> BadEntry` | what does not fit or makes no sense is not written |
| `extract:129` | `.archive = r.archive, => .archive = 0,` | a tree from cpio |
| `extract:161` | `x.taken += e.compressed; => ` | a tree from ZIP |
| `extract:181` | `if (g.first == null and g.waiting.items.len > 0) { => if (false) {` | a tree from cpio |
| `extract:214` | `if (want != has) try d.setPermissions => if (false) try d.setPermissions` | a tree from tar; a tree from cpio |
| `extract:231` | `x.entries > x.options.max_entries -> LimitExceeded` | special files and limits |
| `extract:234` | `std.mem.count(u8, p, "/") > x.options.max_depth -> LimitExceeded` | special files and limits; names that lead deep |
| `extract:241` | `x.options.special == .refuse -> SpecialFile` | special files and limits |
| `extract:246` | `size > x.options.max_file -> LimitExceeded` | special files and limits |
| `extract:251` | `.exclusive = true, => .exclusive = false,` | a directory with links in it already; names that are there twice; holes; a tree from ZIP |
| `extract:252` | `(mode orelse 0o666) & 0o777) => (mode orelse 0o666) & 0o7777)` | a tree from tar |
| `extract:259` | `errdefer at.dir.deleteFile(x.io, at.name) catch {}; => ` | a file that breaks off is not left behind |
| `extract:268` | `if (hole) x.scattered += 4096; => ` | every part between holes counts as a block |
| `extract:277` | `if (hole) try f.setLength(x.io, pos); => ` | holes |
| `extract:284` | `n > x.options.max_total -> LimitExceeded` | special files and limits; every part between holes counts as a block |
| `extract:287` | `n / x.options.max_ratio > from -> LimitExceeded` | special files and limits; a tree from ZIP |
| `extract:303` | `target.len == 0 or target.len > names.path_max or std.mem.indexOfScalar(u8, target, 0) != null -> BadLink` | a tree from ZIP |
| `extract:304` | `x.options.links == .inside and !names.linkStays(path, target) -> LinkLeaves` | entries that lead elsewhere; links |
| `extract:313` | `std.mem.eql(u8, new, old) or old.len == 0 -> BadLink` | links |
| `extract:313` | `if (std.mem.eql(u8, new, old) or old.len == 0) => if (old.len == 0)` | links |
| `extract:313` | `if (std.mem.eql(u8, new, old) or old.len == 0) => if (std.mem.eql(u8, new, old))` | links |
| `extract:319` | `(try dir.statFile(x.io, name, .{ .follow_symlinks = false })).kind != .file -> BadLink` | a directory with links in it already; links |
| `extract:319` | `(try dir.statFile(x.io, name, .{ .follow_symlinks = false })) => (try dir.statFile(x.io, name, .{ .follow_symlinks = true }))` | a directory with links in it already |
| `extract:341` | `x.held > x.options.max_names -> LimitExceeded` | special files and limits |
| `extract:348` | `x.options.existing == .refuse -> AlreadyExists` | entries that lead elsewhere; names that are there twice |
| `extract:350` | `x.links.items[i].gone = true; => x.links.items[i].gone = false;` | entries that lead elsewhere; names that are there twice |
| `extract:354` | `x.options.existing == .refuse -> AlreadyExists` | a directory with links in it already; names that are there twice; a tree from ZIP |
| `extract:354` | `if (x.options.existing == .refuse) return error.AlreadyExists;
| `extract:356` | `(try at.dir.statFile(x.io, at.name, .{ .follow_symlinks = false })).kind == .directory -> AlreadyExists` | entries that lead elsewhere; names that are there twice |
| `extract:388` | `if (make) break :blk try x.step => if (make or true) break :blk try x.step` | entries that lead elsewhere |
| `extract:398` | `dir.openDir(io, name, .{ .follow_symlinks = false }) catch => dir.openDir(io, name, .{ .follow_symlinks = true }) catch` | entries that lead elsewhere; a directory with links in it already |
| `extract:411` | `(mode orelse 0o777) & 0o777 \| 0o700 => (mode orelse 0o777) & 0o777` | a tree from tar; names that lead deep |
| `names:22` | `std.mem.indexOfScalar(u8, name, 0) != null -> Nul` | names.decltest.clean |
| `names:23` | `name.len > 0 and name[0] == '/' -> Absolute` | names.decltest.clean; entries that lead elsewhere |
| `names:28` | `std.mem.eql(u8, c, "..") -> Climbs` | names.decltest.clean; entries that lead elsewhere |
| `names:30` | `c.len > 255 or c.len + slash > buf.len - n -> TooLong` | names.decltest.clean |
| `names:53` | `if (named or depth == 0) return false; => if (depth == 0) return false;` | names.decltest.linkStays |
| `names:53` | `if (named or depth == 0) return false; => if (named) return false;` | names.decltest.linkStays |
| `tar:76` | `v \|= b; => v \|= b & 0x7f;` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; sizes and maps that Go's reader_test.go gives; what GNU tar wrote is written again, byte for byte; headers that are refused |
| `tar:111` | `want == s.u or want == s.s => want == s.u` | checksums of signed characters |
| `tar:111` | `want == s.u or want == s.s => want == s.s` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; archives of Go; sizes and maps that Go's reader_test.go gives; what GNU tar wrote is written again, byte for byte; headers that are refused; the end of a tar archive; memory that runs out |
| `tar:212` | `v.len == 0 -> Ambiguous` | records that are refused |
| `tar:229` | `o.sparse_size != null and n != o.sparse_size -> Ambiguous` | records that are refused |
| `tar:237` | `o.segments.items.len > 0 -> Ambiguous` | records that are refused |
| `tar:242` | `o.half -> BadRecord` | records that are refused |
| `tar:243` | `o.segments.items.len >= limits.segments -> LimitExceeded` | limits |
| `tar:248` | `!o.half -> BadRecord` | records that are refused |
| `tar:257` | `std.mem.indexOfScalar(u8, v, 0) != null -> BadRecord` | archives of Go; records that are refused |
| `tar:274` | `!std.ascii.isDigit(c) -> BadRecord` | records that are refused |
| `tar:280` | `return .{ .sec = -whole - 1, .nsec = 1_000_000_000 - ns }; => return .{ .sec = -whole, .nsec = 1_000_000_000 - ns };` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; what GNU tar wrote is written again, byte for byte; everything that pax can hold comes back |
| `tar:291` | `v.len == 0 -> BadRecord` | records that are refused |
| `tar:294` | `!std.ascii.isDigit(c) -> BadRecord` | archives of Go; records that are refused |
| `tar:379` | `r.failure = e; => r.failure = null;` | nothing is read after an error |
| `tar:397` | `while (m.len > 0 and r.pos >= m.*[0].offset + m.*[0].len) => if (m.len > 0 and r.pos >= m.*[0].offset + m.*[0].len)` | limits |
| `tar:415` | `n < block -> Truncated` | the end of a tar archive |
| `tar:433` | `!isZero(b[0..n]) -> TrailingData` | the end of a tar archive |
| `tar:458` | `meta > 0 or !r.options.allow_missing_end -> Truncated` | archives of Go; the end of a tar archive |
| `tar:463` | `meta > 0 -> BadHeader` | records that belong to nothing |
| `tar:465` | `!r.options.allow_missing_end -> Truncated` | the end of a tar archive |
| `tar:469` | `!isZero(&b) -> BadHeader` | the end of a tar archive |
| `tar:473` | `!checksumFits(&b) -> BadHeader` | archives of Go; the end of a tar archive; checksums of signed characters |
| `tar:481` | `meta > @as(u64, limits.meta) + block -> LimitExceeded` | limits |
| `tar:488` | `!isZero(rest) -> Ambiguous` | something in the padding of records and long names |
| `tar:492` | `which.* != null -> Ambiguous` | archives of Go; headers that contradict each other |
| `tar:494` | `stop == 0 or !isZero(text[stop..]) -> BadRecord` | archives of Go; headers that contradict each other |
| `tar:499` | `extended or long_name != null or long_link != null -> Ambiguous` | headers that contradict each other |
| `tar:503` | `extended -> Ambiguous` | archives of Go; headers that contradict each other |
| `tar:511` | `for (r.globals.items) \|g\| try over.set(a, limits, g); => ` | global records hold until they are changed or taken back |
| `tar:513` | `over.half -> BadRecord` | records that are refused |
| `tar:514` | `long_name != null and over.path != null or long_link != null and over.link != null -> Ambiguous` | headers that contradict each other |
| `tar:531` | `gnu and (number(b[345..357], 0) == null or number(b[357..369], 0) == null) or !gnu and !posix and b[345] != 0 -> Ambiguous` | archives of Go; headers that are refused |
| `tar:531` | `(number(b[345..357], 0) == null or number(b[357..369], 0) == null) => false` | archives of Go; headers that are refused |
| `tar:532` | `!gnu and !posix and b[345] != 0 => false` | headers that are refused |
| `tar:534` | `if (star) 476 else 500 => 500` | star's headers have a shorter prefix, and times behind it |
| `tar:570` | `r.stored = over.size orelse noted; => r.stored = noted;` | archives of Go; sizes and maps that Go's reader_test.go gives; the size in a record counts, not the header's |
| `tar:574` | `over.isSparse() -> Ambiguous` | records that are refused |
| `tar:576` | `!gnu -> Ambiguous` | headers that are refused; sparse files that programs read differently |
| `tar:580` | `e.kind != .file -> BadRecord` | records that are refused |
| `tar:582` | `!posix -> Ambiguous` | records that are refused; sparse files that programs read differently |
| `tar:586` | `!std.mem.eql(u8, x, s) and std.mem.indexOf(u8, x, "GNUSparseFile.") == null -> Ambiguous` | records that are refused |
| `tar:591` | `over.sparse_minor == null -> Ambiguous` | records that are refused |
| `tar:592` | `over.sparse_minor != 0 -> Unsupported` | records that are refused |
| `tar:593` | `over.sparse_map != null or over.segments.items.len > 0 -> Ambiguous` | records that are refused |
| `tar:595` | `major != 0 -> Unsupported` | records that are refused |
| `tar:598` | `over.segments.items.len > 0 -> Ambiguous` | records that are refused |
| `tar:601` | `n != e.sparse.?.len -> Ambiguous` | records that are refused |
| `tar:606` | `m.len == 0 and e.size > 0 -> Ambiguous` | records that are refused; headers that are refused |
| `tar:608` | `n != e.size -> Ambiguous` | records that are refused |
| `tar:610` | `e.name.len == 0 -> BadHeader` | headers that are refused |
| `tar:612` | `if (e.kind == .file and e.name[e.name.len - 1] == '/') { => if (false) {` | records that are refused; headers that are refused |
| `tar:613` | `e.sparse != null -> Ambiguous` | records that are refused; headers that are refused |
| `tar:619` | `r.stored != 0 -> Ambiguous` | archives of Go; headers that are refused |
| `tar:621` | `(e.kind == .symlink or e.kind == .hard_link) and e.link.len == 0 -> BadHeader` | headers that are refused |
| `tar:631` | `std.mem.eql(u8, x.key, k) -> Ambiguous` | headers that contradict each other |
| `tar:632` | `std.mem.startsWith(u8, x.key, "GNU.sparse.") -> Ambiguous` | headers that contradict each other |
| `tar:635` | `r.global_bytes > r.options.limits.global_bytes -> LimitExceeded` | limits |
| `tar:643` | `r.globals.items.len >= r.options.limits.global_records -> LimitExceeded` | limits |
| `tar:657` | `!full -> Ambiguous` | sparse files that programs read differently |
| `tar:671` | `list.items.len >= r.options.limits.segments -> LimitExceeded` | limits |
| `tar:688` | `r.stored < block -> BadRecord` | limits |
| `tar:694` | `n == line.len -> BadRecord` | limits |
| `tar:702` | `v > r.options.limits.segments -> LimitExceeded` | limits |
| `tar:715` | `return (block - size % block) % block; => return block - size % block;` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; sizes and maps that Go's reader_test.go gives; what GNU tar wrote is written again, byte for byte; records that are refused; sparse files that programs read differently; the size in a record counts, not the header's; global records hold until they are changed or taken back; limits; the end of a tar archive; memory that runs out; every part between holes counts as a block |
| `tar:724` | `n <= space + 1 or n > s.len or s[n - 1] != '\n' -> BadRecord` | archives of Go; records that are refused |
| `tar:727` | `eq == 0 -> BadRecord` | records that are refused |
| `tar:739` | `list.items.len >= limits.segments -> LimitExceeded` | limits |
| `tar:750` | `s.offset < at -> BadRecord` | records that are refused |
| `tar:752` | `at > size -> BadRecord` | records that are refused |
| `tar:755` | `sum != stored -> BadRecord` | records that are refused |
| `tar:802` | `w.left != 0 -> WrongSize` | what does not fit or makes no sense is not written |
| `tar:807` | `std.mem.indexOfScalar(u8, s, 0) != null -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:809` | `e.name.len == 0 or is_link != (e.link.len > 0) -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:810` | `e.kind != .file and e.size != 0 or e.kind == .other or e.mode > 0o7777 or e.mtime.nsec > 999_999_999 -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:813` | `slash and e.kind != .dir -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:836` | `long_link and format == .ustar -> DoesNotFit` | what does not fit or makes no sense is not written |
| `tar:851` | `s.len >= 32 and format != .pax -> DoesNotFit` | what does not fit or makes no sense is not written |
| `tar:857` | `format != .gnu -> DoesNotFit` | what does not fit or makes no sense is not written |
| `tar:870` | `x.key.len == 0 or std.mem.indexOfAny(u8, x.key, "=\x00") != null or std.meta.stringToEnum(Over.Key, x.key) != null -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:874` | `e.records.len > 0 -> DoesNotFit` | what does not fit or makes no sense is not written |
| `tar:898` | `!octal(h[124..136], x.len) -> DoesNotFit` | what GNU tar wrote is written again, byte for byte; everything that pax can hold comes back; a tree from tar |
| `tar:914` | `bytes.len > w.left -> WrongSize` | what does not fit or makes no sense is not written |
| `tar:929` | `w.left != 0 -> WrongSize` | what does not fit or makes no sense is not written |
| `tar:970` | `t.nsec > 999_999_999 -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:993` | `!octal(b[124..136], len) -> DoesNotFit` | what GNU tar wrote is written again, byte for byte |
| `zip:53` | `at > s.size or buf.len > s.size - at -> Truncated` | not noticed, see above |
| `zip:288` | `found != null -> Ambiguous` | entries that share bytes |
| `zip:296` | `e.size > max -> LimitExceeded` | entries that share bytes |
| `zip:334` | `count != all16 and count != x.count or size != all32 and size != x.size or offset != all32 and offset != x.offset -> Ambiguous` | ZIP64 |
| `zip:340` | `le(u16, e, 4) != 0 or le(u16, e, 6) != 0 or le(u16, e, 8) != count -> Unsupported` | end records that are refused |
| `zip:342` | `size > dir_end or offset > dir_end - size -> BadHeader` | end records that are refused |
| `zip:342` | `offset > dir_end - size) => offset > dir_end)` | end records that are refused |
| `zip:343` | `size > z.options.max_directory -> LimitExceeded` | end records that are refused |
| `zip:346` | `z.before = dir_at - offset; => z.before = 0;` | archives of Go; end records that are refused |
| `zip:352` | `le(u32, &s, 0) == sig_central -> Ambiguous` | archives of Go; end records that are refused |
| `zip:361` | `if (big != null) n != count else n % 65536 != count -> BadHeader` | end records that are refused; ZIP64 |
| `zip:361` | `n % 65536 != count) => false)` | end records that are refused |
| `zip:362` | `n > z.options.max_entries -> LimitExceeded` | end records that are refused |
| `zip:383` | `le(u32, &h, 0) != sig_local -> BadHeader` | entries that are refused |
| `zip:387` | `n != e.raw_name.len or le(u16, &h, 8) != @intFromEnum(e.method) or (flags ^ e.flags) & (flag_encrypted \| flag_utf8 \| flag_masked) != 0 -> Ambiguous` | entries that are refused |
| `zip:388` | `(flags ^ e.flags) & (flag_encrypted \| flag_utf8 \| flag_masked) => (flags ^ e.flags) & (flag_encrypted \| flag_masked)` | entries that are refused |
| `zip:390` | `start > e.limit or e.compressed > e.limit - start -> Overlap` | entries that share bytes |
| `zip:398` | `!std.mem.eql(u8, b, e.raw_name[at..][0..b.len]) -> Ambiguous` | entries that are refused |
| `zip:411` | `f.at + f.len - p < 8 -> BadHeader` | entries that are refused |
| `zip:419` | `x != want and !(later and x == 0) -> Ambiguous` | entries that are refused |
| `zip:419` | `!(later and x == 0)) => !later)` | entries that are refused |
| `zip:419` | `!(later and x == 0)) => x != 0)` | entries that are refused |
| `zip:423` | `f.len != c.len -> Ambiguous` | entries that are refused |
| `zip:428` | `!std.mem.eql(u8, b, c[at..][0..b.len]) -> Ambiguous` | entries that are refused |
| `zip:449` | `found != null -> Ambiguous` | entries that are refused |
| `zip:463` | `for ([2]bool{ big, !big }) => for ([2]bool{ big, big })` | entries that are refused |
| `zip:463` | `for ([2]usize{ 4, 0 }) => for ([2]usize{ 4, 4 })` | entries that are refused |
| `zip:477` | `b.len < central_len or le(u32, b, 0) != sig_central -> BadHeader` | end records that are refused |
| `zip:501` | `e.flags & flag_masked != 0 -> Encrypted` | entries that are refused |
| `zip:502` | `occurrences(e.extra, field_zip64) > 1 or occurrences(e.extra, field_name) > 1 -> Ambiguous` | entries that are refused |
| `zip:508` | `g.len < 8 -> BadHeader` | entries that are refused |
| `zip:513` | `g.len < 4 -> BadHeader` | entries that are refused |
| `zip:517` | `disk != 0 -> Unsupported` | entries that are refused |
| `zip:521` | `e.name.len == 0 or std.mem.indexOfScalar(u8, e.raw_name, 0) != null or std.mem.indexOfScalar(u8, e.name, 0) != null -> BadHeader` | entries that are refused |
| `zip:522` | `!sameName(&e, other) -> Ambiguous` | names |
| `zip:531` | `src.size < end_len -> NotZip` | end records that are refused |
| `zip:541` | `i + end_len + le(u16, tail, i + 20) == n -> Ambiguous` | end records that are refused |
| `zip:541` | `if (last == null) last = i else => if (last == null) last = i else if (false)` | end records that are refused |
| `zip:546` | `len > rest.len -> NotZip` | archives of Go |
| `zip:547` | `len < rest.len and !allow_trailing -> TrailingData` | archives of Go; end records that are refused |
| `zip:558` | `le(u32, &l, 4) != 0 or le(u32, &l, 16) > 1 -> Unsupported` | ZIP64 |
| `zip:568` | `at = usual; => at = 0;` | ZIP64 |
| `zip:571` | `len < end64_len or len != locator_at - at -> BadHeader` | ZIP64 |
| `zip:572` | `le(u32, &b, 16) != 0 or le(u32, &b, 20) != 0 or le(u64, &b, 24) != le(u64, &b, 32) -> Unsupported` | ZIP64 |
| `zip:592` | `e.offset > limit or least > limit - e.offset or e.compressed > limit - e.offset - least -> Overlap` | entries that are refused; entries that share bytes |
| `zip:593` | `e.limit = limit; => e.limit = dir_at;` | entries that share bytes |
| `zip:594` | `limit = e.offset; => limit = dir_at;` | entries that share bytes |
| `zip:602` | `le(u32, f, 1) != std.hash.Crc32.hash(e.raw_name) => false` | names |
| `zip:603` | `std.unicode.utf8ValidateSlice(f[5..]) => true` | names |
| `zip:626` | `if (e.host == 3 or e.host == 19) return e.raw_name; => ` | archives of Info-ZIP, 7z, bsdtar and CPython; archives of Go; names; what does not fit or makes no sense is not written |
| `zip:678` | `p.left == 0 -> EndOfStream` | endless |
| `zip:706` | `e.encrypted() -> Encrypted` | entries that are refused |
| `zip:709` | `e.size > e.compressed *\| 1032 -> WrongSize` | entries that are refused |
| `zip:728` | `.window_max = z.options.max_window => .window_max = 1 << 30` | entries that are refused |
| `zip:730` | `.content_max = e.size +\| 1, => .content_max = null,` | a large window for small contents |
| `zip:736` | `if (c.left == 0) try c.finish();
| `zip:762` | `n == 0 -> WrongSize` | entries that are refused |
| `zip:765` | `if (c.left == 0) try c.finish();
| `zip:772` | `try c.decode(&more) != 0 -> WrongSize` | entries that are refused |
| `zip:773` | `c.crc.final() != c.want -> BadChecksum` | entries that are refused |
| `zip:890` | `w.open != null -> WrongSize` | what does not fit or makes no sense is not written |
| `zip:892` | `e.kind == .dir and contents.len > 0 or e.kind == .symlink and contents.len == 0 -> BadEntry` | what does not fit or makes no sense is not written |
| `zip:902` | `if (small.written().len < contents.len) { => if (true) {` | what is written is read again |
| `zip:918` | `w.open != null -> WrongSize` | what does not fit or makes no sense is not written |
| `zip:919` | `e.kind != .file -> BadEntry` | what does not fit or makes no sense is not written |
| `zip:938` | `bytes.len > n - o.size -> WrongSize` | what does not fit or makes no sense is not written |
| `zip:946` | `n != o.size -> WrongSize` | what does not fit or makes no sense is not written |
| `zip:971` | `w.open != null -> WrongSize` | what does not fit or makes no sense is not written |
| `zip:972` | `comment.len > all16 -> BadEntry` | what does not fit or makes no sense is not written |
| `zip:978` | `w.count >= all16 or => w.count > all16 or` | ZIP64 |
| `zip:978` | `offset >= all32) { => false) {` | ZIP64 |
| `zip:1009` | `std.mem.indexOfPos(u8, &seam, 1, sig) != null or std.mem.indexOf(u8, comment, sig) != null -> BadEntry` | what does not fit or makes no sense is not written |
| `zip:1025` | `n.len == 0 or n.len > all16 or e.comment.len > all16 or std.mem.indexOfScalar(u8, n, 0) != null -> BadEntry` | what does not fit or makes no sense is not written |
| `zip:1026` | `(n[n.len - 1] == '/') != (e.kind == .dir) -> BadEntry` | what does not fit or makes no sense is not written |
| `zip:1030` | `flags \|= flag_utf8 => flags \|= 0` | what is written is read again |
| `zip:1045` | `if (t >= 0) std.math => if (true) std.math` | what is written is read again |
| `zip:1094` | `if (v >= all32) { => if (false) {` | ZIP64 |
