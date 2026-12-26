# zig_archive mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [PATTERN]]` breaks a copy of the code in one place at a
time and runs the tests on it. It switches off every check that refuses something
(`if (...) return error.X`), and makes the changes listed in `tools/mutations.txt`.

Run on 26 December 2026 with the forge's Zig 0.17.0-p2, Debug, x86_64 Linux. Line numbers are
those of the runs, of which there were several. "crash" means that the tests stopped at a
safety check.

**200 of 201 were noticed.** The other is the check in `zip.Source.get` that a read is within
the file. All its callers have made sure of that before, so no test can reach it; it stays in
case one of them is changed.

The first passes left some unnoticed. Two checks could never refuse anything that a later one
did not, and were removed; for the others there are tests now. Two of these were blind for
reasons worth knowing: Linux takes setuid away by itself when a file is written to, so only an
empty file shows whether it is dropped here, and numbers of files repeat in joined cpio
archives only if the test makes them.

| Place | Mutation | Noticed by |
|---|---|---|
| `cpio:125` | `r.left == 0 and r.sum != want -> BadChecksum` | cpio that is refused |
| `cpio:181` | `e.size != 0 -> Ambiguous` | cpio that is refused |
| `cpio:201` | `r.options.trailing != .join or r.at % 4 != 1 -> TrailingData` | cpio that is refused |
| `cpio:210` | `!summed and !std.mem.eql(u8, h[0..6], "070701") -> BadHeader` | cpio that is refused |
| `cpio:214` | `name_len < 2 -> BadHeader` | cpio that is refused |
| `cpio:215` | `name_len - 1 > r.options.max_name -> LimitExceeded` | cpio that is refused |
| `cpio:224` | `std.mem.indexOfScalar(u8, name, 0) != name_len - 1 -> BadHeader` | cpio that is refused |
| `cpio:242` | `e.size != 0 -> Ambiguous` | cpio that is refused |
| `cpio:289` | `w.left != 0 -> WrongSize` | what does not fit or makes no sense is not written |
| `cpio:290` | `std.mem.eql(u8, e.name, trailer) -> BadEntry` | what does not fit or makes no sense is not written |
| `cpio:293` | `e.size == 0 -> BadEntry` | what does not fit or makes no sense is not written |
| `cpio:295` | `e.size != 0 -> BadEntry` | what does not fit or makes no sense is not written |
| `cpio:303` | `bytes.len > w.left -> WrongSize` | what does not fit or makes no sense is not written |
| `cpio:318` | `w.left != 0 -> WrongSize` | what does not fit or makes no sense is not written |
| `cpio:325` | `e.name.len == 0 or e.name.len >= std.math.maxInt(u32) or std.mem.indexOfScalar(u8, e.name, 0) != null -> BadEntry` | what does not fit or makes no sense is not written |
| `extract:229` | `x.entries > x.options.max_entries -> LimitExceeded` | special files and limits |
| `extract:232` | `std.mem.count(u8, p, "/") > x.options.max_depth -> LimitExceeded` | names that lead deep |
| `extract:239` | `x.options.special == .refuse -> SpecialFile` | special files and limits |
| `extract:244` | `size > x.options.max_file -> LimitExceeded` | special files and limits |
| `extract:281` | `n > x.options.max_total -> LimitExceeded` | special files and limits |
| `extract:284` | `n / x.options.max_ratio > from -> LimitExceeded` | special files and limits; a tree from ZIP |
| `extract:300` | `target.len == 0 or target.len > names.path_max or std.mem.indexOfScalar(u8, target, 0) != null -> BadLink` | a tree from ZIP |
| `extract:301` | `x.options.links == .inside and !names.linkStays(path, target) -> LinkLeaves` | entries that lead elsewhere; links |
| `extract:310` | `std.mem.eql(u8, new, old) or old.len == 0 -> BadLink` | links |
| `extract:316` | `(try dir.statFile(x.io, name, .{ .follow_symlinks = false })).kind != .file -> BadLink` | a directory with links in it already; links |
| `extract:338` | `x.held > x.options.max_names -> LimitExceeded` | special files and limits |
| `extract:345` | `x.options.existing == .refuse -> AlreadyExists` | entries that lead elsewhere; names that are there twice |
| `extract:351` | `x.options.existing == .refuse -> AlreadyExists` | a directory with links in it already; names that are there twice; a tree from ZIP |
| `extract:353` | `(try at.dir.statFile(x.io, at.name, .{ .follow_symlinks = false })).kind == .directory -> AlreadyExists` | entries that lead elsewhere; names that are there twice |
| `names:22` | `std.mem.indexOfScalar(u8, name, 0) != null -> Nul` | names.decltest.clean |
| `names:23` | `name.len > 0 and name[0] == '/' -> Absolute` | names.decltest.clean; entries that lead elsewhere |
| `names:28` | `std.mem.eql(u8, c, "..") -> Climbs` | names.decltest.clean; entries that lead elsewhere |
| `names:30` | `c.len > 255 or c.len + slash > buf.len - n -> TooLong` | names.decltest.clean |
| `tar:222` | `o.half -> BadRecord` | records that are refused |
| `tar:223` | `o.segments.items.len >= limits.segments -> LimitExceeded` | limits |
| `tar:228` | `!o.half -> BadRecord` | records that are refused |
| `tar:237` | `std.mem.indexOfScalar(u8, v, 0) != null -> BadRecord` | archives of Go; records that are refused |
| `tar:254` | `!std.ascii.isDigit(c) -> BadRecord` | records that are refused |
| `tar:271` | `v.len == 0 -> BadRecord` | records that are refused |
| `tar:274` | `!std.ascii.isDigit(c) -> BadRecord` | archives of Go; records that are refused |
| `tar:395` | `n < block -> Truncated` | the end of a tar archive |
| `tar:413` | `!isZero(b[0..n]) -> TrailingData` | the end of a tar archive |
| `tar:438` | `meta > 0 or !r.options.allow_missing_end -> Truncated` | archives of Go; the end of a tar archive |
| `tar:443` | `meta > 0 -> BadHeader` | records that belong to nothing |
| `tar:445` | `!r.options.allow_missing_end -> Truncated` | the end of a tar archive |
| `tar:449` | `!isZero(&b) -> BadHeader` | the end of a tar archive |
| `tar:453` | `!checksumFits(&b) -> BadHeader` | archives of Go; checksums of signed characters |
| `tar:461` | `meta > @as(u64, limits.meta) + block -> LimitExceeded` | limits |
| `tar:468` | `which.* != null -> Ambiguous` | archives of Go; headers that contradict each other |
| `tar:470` | `stop == 0 or !isZero(text[stop..]) -> BadRecord` | archives of Go; headers that contradict each other |
| `tar:475` | `extended -> Ambiguous` | archives of Go; headers that contradict each other |
| `tar:485` | `over.half -> BadRecord` | records that are refused |
| `tar:486` | `long_name != null and over.path != null or long_link != null and over.link != null -> Ambiguous` | headers that contradict each other |
| `tar:543` | `over.isSparse() -> Ambiguous` | records that are refused |
| `tar:545` | `!gnu -> Ambiguous` | sparse files that programs read differently |
| `tar:549` | `e.kind != .file -> BadRecord` | records that are refused |
| `tar:551` | `!posix -> Ambiguous` | sparse files that programs read differently |
| `tar:556` | `(over.sparse_minor orelse 0) != 0 -> Unsupported` | records that are refused |
| `tar:557` | `over.sparse_map != null or over.segments.items.len > 0 -> Ambiguous` | records that are refused |
| `tar:559` | `major != 0 -> Unsupported` | records that are refused |
| `tar:562` | `over.segments.items.len > 0 -> Ambiguous` | records that are refused |
| `tar:568` | `e.name.len == 0 -> BadHeader` | headers that are refused |
| `tar:574` | `r.stored != 0 -> Ambiguous` | archives of Go; headers that are refused |
| `tar:576` | `(e.kind == .symlink or e.kind == .hard_link) and e.link.len == 0 -> BadHeader` | headers that are refused |
| `tar:586` | `std.mem.eql(u8, x.key, k) -> Ambiguous` | archives of Go; headers that contradict each other |
| `tar:587` | `std.mem.startsWith(u8, x.key, "GNU.sparse.") -> Ambiguous` | headers that contradict each other |
| `tar:590` | `r.global_bytes > r.options.limits.global_bytes -> LimitExceeded` | limits |
| `tar:598` | `r.globals.items.len >= r.options.limits.global_records -> LimitExceeded` | limits |
| `tar:612` | `!full -> Ambiguous` | headers that are refused; sparse files that programs read differently |
| `tar:626` | `list.items.len >= r.options.limits.segments -> LimitExceeded` | limits |
| `tar:643` | `r.stored < block -> BadRecord` | limits |
| `tar:649` | `n == line.len -> BadRecord` | limits |
| `tar:657` | `v > r.options.limits.segments -> LimitExceeded` | limits |
| `tar:679` | `n <= space + 1 or n > s.len or s[n - 1] != '\n' -> BadRecord` | archives of Go; records that are refused |
| `tar:682` | `eq == 0 -> BadRecord` | records that are refused |
| `tar:694` | `list.items.len >= limits.segments -> LimitExceeded` | limits |
| `tar:705` | `s.offset < at -> BadRecord` | records that are refused |
| `tar:707` | `at > size -> BadRecord` | records that are refused |
| `tar:710` | `sum != stored -> BadRecord` | records that are refused |
| `tar:757` | `w.left != 0 -> WrongSize` | what does not fit or makes no sense is not written |
| `tar:762` | `std.mem.indexOfScalar(u8, s, 0) != null -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:764` | `e.name.len == 0 or is_link != (e.link.len > 0) -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:765` | `e.kind != .file and e.size != 0 or e.kind == .other or e.mode > 0o7777 or e.mtime.nsec > 999_999_999 -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:768` | `slash and e.kind != .dir -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:791` | `long_link and format == .ustar -> DoesNotFit` | what does not fit or makes no sense is not written |
| `tar:806` | `s.len >= 32 and format != .pax -> DoesNotFit` | what does not fit or makes no sense is not written |
| `tar:812` | `format != .gnu -> DoesNotFit` | what does not fit or makes no sense is not written |
| `tar:825` | `x.key.len == 0 or std.mem.indexOfAny(u8, x.key, "=\x00") != null or std.meta.stringToEnum(Over.Key, x.key) != null -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:829` | `e.records.len > 0 -> DoesNotFit` | what does not fit or makes no sense is not written |
| `tar:853` | `!octal(h[124..136], x.len) -> DoesNotFit` | what GNU tar wrote is written again, byte for byte; everything that pax can hold comes back; a tree from tar |
| `tar:869` | `bytes.len > w.left -> WrongSize` | what does not fit or makes no sense is not written |
| `tar:884` | `w.left != 0 -> WrongSize` | what does not fit or makes no sense is not written |
| `tar:925` | `t.nsec > 999_999_999 -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:948` | `!octal(b[124..136], len) -> DoesNotFit` | what GNU tar wrote is written again, byte for byte |
| `zip:53` | `at > s.size or buf.len > s.size - at -> Truncated` | SURVIVED |
| `zip:288` | `found != null -> Ambiguous` | entries that share bytes |
| `zip:296` | `e.size > max -> LimitExceeded` | entries that share bytes |
| `zip:334` | `count != all16 and count != x.count or size != all32 and size != x.size or offset != all32 and offset != x.offset -> Ambiguous` | ZIP64 |
| `zip:340` | `le(u16, e, 4) != 0 or le(u16, e, 6) != 0 or le(u16, e, 8) != count -> Unsupported` | end records that are refused |
| `zip:342` | `size > dir_end or offset > dir_end - size -> BadHeader` | end records that are refused |
| `zip:343` | `size > z.options.max_directory -> LimitExceeded` | end records that are refused |
| `zip:352` | `le(u32, &s, 0) == sig_central -> Ambiguous` | archives of Go; end records that are refused |
| `zip:361` | `if (big != null) n != count else n % 65536 != count -> BadHeader` | end records that are refused; ZIP64 |
| `zip:362` | `n > z.options.max_entries -> LimitExceeded` | end records that are refused |
| `zip:383` | `le(u32, &h, 0) != sig_local -> BadHeader` | entries that are refused |
| `zip:387` | `n != e.raw_name.len or le(u16, &h, 8) != @intFromEnum(e.method) or (flags ^ e.flags) & (flag_encrypted \| flag_utf8 \| flag_masked) != 0 -> Ambiguous` | entries that are refused |
| `zip:390` | `start > e.limit or e.compressed > e.limit - start -> Overlap` | entries that share bytes |
| `zip:398` | `!std.mem.eql(u8, b, e.raw_name[at..][0..b.len]) -> Ambiguous` | entries that are refused |
| `zip:411` | `f.at + f.len - p < 8 -> BadHeader` | entries that are refused |
| `zip:419` | `x != want and !(later and x == 0) -> Ambiguous` | entries that are refused |
| `zip:423` | `f.len != c.len -> Ambiguous` | entries that are refused |
| `zip:428` | `!std.mem.eql(u8, b, c[at..][0..b.len]) -> Ambiguous` | entries that are refused |
| `zip:449` | `found != null -> Ambiguous` | entries that are refused |
| `zip:477` | `b.len < central_len or le(u32, b, 0) != sig_central -> BadHeader` | end records that are refused |
| `zip:501` | `e.flags & flag_masked != 0 -> Encrypted` | entries that are refused |
| `zip:502` | `occurrences(e.extra, field_zip64) > 1 or occurrences(e.extra, field_name) > 1 -> Ambiguous` | entries that are refused |
| `zip:508` | `g.len < 8 -> BadHeader` | entries that are refused |
| `zip:513` | `g.len < 4 -> BadHeader` | entries that are refused |
| `zip:517` | `disk != 0 -> Unsupported` | entries that are refused |
| `zip:521` | `e.name.len == 0 or std.mem.indexOfScalar(u8, e.raw_name, 0) != null or std.mem.indexOfScalar(u8, e.name, 0) != null -> BadHeader` | entries that are refused |
| `zip:530` | `src.size < end_len -> NotZip` | end records that are refused |
| `zip:540` | `i + end_len + le(u16, tail, i + 20) == n -> Ambiguous` | end records that are refused |
| `zip:545` | `len > rest.len -> NotZip` | archives of Go |
| `zip:546` | `len < rest.len and !allow_trailing -> TrailingData` | archives of Go; end records that are refused |
| `zip:557` | `le(u32, &l, 4) != 0 or le(u32, &l, 16) > 1 -> Unsupported` | ZIP64 |
| `zip:570` | `len < end64_len or len != locator_at - at -> BadHeader` | ZIP64 |
| `zip:571` | `le(u32, &b, 16) != 0 or le(u32, &b, 20) != 0 or le(u64, &b, 24) != le(u64, &b, 32) -> Unsupported` | ZIP64 |
| `zip:591` | `e.offset > limit or least > limit - e.offset or e.compressed > limit - e.offset - least -> Overlap` | entries that are refused; entries that share bytes |
| `zip:657` | `p.left == 0 -> EndOfStream` | endless |
| `zip:685` | `e.encrypted() -> Encrypted` | entries that are refused |
| `zip:688` | `e.size > e.compressed *\| 1032 -> WrongSize` | entries that are refused |
| `zip:737` | `n == 0 -> WrongSize` | entries that are refused |
| `zip:747` | `try c.decode(&more) != 0 -> WrongSize` | entries that are refused |
| `zip:748` | `c.crc.final() != c.want -> BadChecksum` | entries that are refused |
| `zip:865` | `w.open != null -> WrongSize` | what does not fit or makes no sense is not written |
| `zip:867` | `e.kind == .dir and contents.len > 0 or e.kind == .symlink and contents.len == 0 -> BadEntry` | what does not fit or makes no sense is not written |
| `zip:893` | `w.open != null -> WrongSize` | what does not fit or makes no sense is not written |
| `zip:894` | `e.kind != .file -> BadEntry` | what does not fit or makes no sense is not written |
| `zip:913` | `bytes.len > n - o.size -> WrongSize` | what does not fit or makes no sense is not written |
| `zip:921` | `n != o.size -> WrongSize` | what does not fit or makes no sense is not written |
| `zip:946` | `w.open != null -> WrongSize` | what does not fit or makes no sense is not written |
| `zip:947` | `comment.len > all16 -> BadEntry` | what does not fit or makes no sense is not written |
| `zip:984` | `std.mem.indexOfPos(u8, &seam, 1, sig) != null or std.mem.indexOf(u8, comment, sig) != null -> BadEntry` | what does not fit or makes no sense is not written |
| `zip:1000` | `n.len == 0 or n.len > all16 or e.comment.len > all16 or std.mem.indexOfScalar(u8, n, 0) != null -> BadEntry` | what does not fit or makes no sense is not written |
| `zip:1001` | `(n[n.len - 1] == '/') != (e.kind == .dir) -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:111` | `want == s.u or want == s.s => want == s.u` | checksums of signed characters |
| `tar:111` | `want == s.u or want == s.s => want == s.s` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; archives of Go; sizes and maps that Go's reader_test.go gives; what GNU tar wrote is written again, byte for byte; headers that are refused; the end of a tar archive; memory that runs out |
| `tar:539` | `r.stored = over.size orelse noted; => r.stored = noted;` | archives of Go; sizes and maps that Go's reader_test.go gives; the size in a record counts, not the header's |
| `tar:483` | `for (r.globals.items) \|g\| try over.set(a, limits, g); => ` | global records hold until they are changed or taken back |
| `tar:260` | `return .{ .sec = -whole - 1, .nsec = 1_000_000_000 - ns }; => return .{ .sec = -whole, .nsec = 1_000_000_000 - ns };` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; what GNU tar wrote is written again, byte for byte; everything that pax can hold comes back |
| `tar:503` | `if (star) 476 else 500 => 500` | star's headers have a shorter prefix, and times behind it |
| `tar:570` | `e.name[e.name.len - 1] == '/') e.kind = .dir; => false) e.kind = .dir;` | headers that are refused |
| `tar:76` | `v \|= b; => v \|= b & 0x7f;` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; sizes and maps that Go's reader_test.go gives; what GNU tar wrote is written again, byte for byte; headers that are refused |
| `tar:670` | `return (block - size % block) % block; => return block - size % block;` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; sizes and maps that Go's reader_test.go gives; what GNU tar wrote is written again, byte for byte; sparse files that programs read differently; the size in a record counts, not the header's; global records hold until they are changed or taken back; limits; the end of a tar archive; memory that runs out |
| `tar:377` | `while (m.len > 0 and r.pos >= m.*[0].offset + m.*[0].len) => if (m.len > 0 and r.pos >= m.*[0].offset + m.*[0].len)` | limits |
| `tar:359` | `r.failure = e; => r.failure = null;` | nothing is read after an error |
| `cpio:163` | `return @intCast((4 - r.at % 4) % 4); => return @intCast(4 - r.at % 4);` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; what GNU cpio and busybox wrote is written again, byte for byte; cpio that is refused; memory that runs out; a tree from cpio |
| `cpio:245` | `r.padding = (4 - e.size % 4) % 4; => r.padding = 0;` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; what GNU cpio and busybox wrote is written again, byte for byte; cpio that is refused; memory that runs out; a tree from cpio |
| `cpio:248` | `e.kind() == .file and e.size > 0) f[12] else null; => e.size > 0) f[12] else null;` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; cpio that is refused |
| `names:53` | `if (named or depth == 0) return false; => if (depth == 0) return false;` | names.decltest.linkStays |
| `names:53` | `if (named or depth == 0) return false; => if (named) return false;` | names.decltest.linkStays |
| `zip:342` | `offset > dir_end - size) => offset > dir_end)` | end records that are refused |
| `zip:346` | `z.before = dir_at - offset; => z.before = 0;` | archives of Go; end records that are refused |
| `zip:361` | `n % 65536 != count) => false)` | end records that are refused |
| `zip:419` | `!(later and x == 0)) => !later)` | entries that are refused |
| `zip:419` | `!(later and x == 0)) => x != 0)` | entries that are refused |
| `zip:463` | `for ([2]bool{ big, !big }) => for ([2]bool{ big, big })` | entries that are refused |
| `zip:463` | `for ([2]usize{ 4, 0 }) => for ([2]usize{ 4, 4 })` | entries that are refused |
| `zip:388` | `(flags ^ e.flags) & (flag_encrypted \| flag_utf8 \| flag_masked) => (flags ^ e.flags) & (flag_encrypted \| flag_masked)` | entries that are refused |
| `zip:540` | `if (last == null) last = i else => if (last == null) last = i else if (false)` | end records that are refused |
| `zip:567` | `at = usual; => at = 0;` | ZIP64 |
| `zip:593` | `limit = e.offset; => limit = dir_at;` | entries that share bytes |
| `zip:592` | `e.limit = limit; => e.limit = dir_at;` | entries that share bytes |
| `zip:603` | `le(u32, f, 1) == std.hash.Crc32.hash(e.raw_name) => true` | names |
| `zip:603` | `std.unicode.utf8ValidateSlice(f[5..]) => true` | names |
| `zip:605` | `if (e.host == 3 or e.host == 19) return e.raw_name; => ` | archives of Info-ZIP, 7z, bsdtar and CPython; archives of Go; names; what does not fit or makes no sense is not written |
| `zip:740` | `if (c.left == 0) try c.finish();
| `zip:711` | `if (c.left == 0) try c.finish();
| `zip:706` | `.window_max = z.options.max_window => .window_max = 1 << 30` | entries that are refused |
| `zip:1020` | `if (t >= 0) std.math => if (true) std.math` | what is written is read again |
| `zip:1005` | `flags \|= flag_utf8 => flags \|= 0` | what is written is read again |
| `zip:953` | `w.count >= all16 or => w.count > all16 or` | ZIP64 |
| `zip:953` | `offset >= all32) { => false) {` | ZIP64 |
| `zip:1069` | `if (v >= all32) { => if (false) {` | ZIP64 |
| `zip:877` | `if (small.written().len < contents.len) { => if (true) {` | what is written is read again |
| `extract:395` | `dir.openDir(io, name, .{ .follow_symlinks = false }) catch => dir.openDir(io, name, .{ .follow_symlinks = true }) catch` | entries that lead elsewhere; a directory with links in it already |
| `extract:249` | `.exclusive = true, => .exclusive = false,` | a directory with links in it already; names that are there twice; holes; a tree from ZIP |
| `extract:250` | `(mode orelse 0o666) & 0o777) => (mode orelse 0o666) & 0o7777)` | a tree from tar |
| `extract:408` | `(mode orelse 0o777) & 0o777 \| 0o700 => (mode orelse 0o777) & 0o777` | a tree from tar; names that lead deep |
| `extract:257` | `errdefer at.dir.deleteFile(x.io, at.name) catch {}; => ` | a file that breaks off is not left behind |
| `extract:274` | `if (hole) try f.setLength(x.io, pos); => ` | holes |
| `extract:310` | `if (std.mem.eql(u8, new, old) or old.len == 0) => if (old.len == 0)` | links |
| `extract:310` | `if (std.mem.eql(u8, new, old) or old.len == 0) => if (std.mem.eql(u8, new, old))` | links |
| `extract:347` | `x.links.items[i].gone = true; => x.links.items[i].gone = false;` | entries that lead elsewhere; names that are there twice |
| `extract:351` | `if (x.options.existing == .refuse) return error.AlreadyExists;
| `extract:385` | `if (make) break :blk try x.step => if (make or true) break :blk try x.step` | entries that lead elsewhere |
| `extract:127` | `.archive = r.archive, => .archive = 0,` | a tree from cpio |
| `extract:159` | `x.taken += e.compressed; => ` | a tree from ZIP |
| `extract:179` | `if (g.first == null and g.waiting.items.len > 0) { => if (false) {` | a tree from cpio |
| `extract:212` | `if (want != has) try d.setPermissions => if (false) try d.setPermissions` | a tree from tar; a tree from cpio |
| `extract:316` | `(try dir.statFile(x.io, name, .{ .follow_symlinks = false })) => (try dir.statFile(x.io, name, .{ .follow_symlinks = true }))` | a directory with links in it already |
