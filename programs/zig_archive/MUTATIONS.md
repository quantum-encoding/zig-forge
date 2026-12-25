# zig_archive mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [PATTERN]]` breaks a copy of the code in one place at a
time and runs the tests on it. It switches off every check that refuses something
(`if (...) return error.X`), and makes the changes listed in `tools/mutations.txt`.

Run on 25 December 2026 with the forge's Zig 0.17.0-p2, Debug, x86_64 Linux. Line numbers are
those of the run. "crash" means that the tests stopped at a safety check.

**94 of 94 were noticed.**

The first pass left ten unnoticed. One check could never refuse anything that a later one did
not, and was removed; for the others there are tests now.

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
| `names:22` | `std.mem.indexOfScalar(u8, name, 0) != null -> Nul` | names.decltest.clean |
| `names:23` | `name.len > 0 and name[0] == '/' -> Absolute` | names.decltest.clean |
| `names:28` | `std.mem.eql(u8, c, "..") -> Climbs` | names.decltest.clean |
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
| `tar:547` | `e.kind != .file -> BadRecord` | records that are refused |
| `tar:552` | `(over.sparse_minor orelse 0) != 0 -> Unsupported` | records that are refused |
| `tar:553` | `over.sparse_map != null or over.segments.items.len > 0 -> Ambiguous` | records that are refused |
| `tar:555` | `major != 0 -> Unsupported` | records that are refused |
| `tar:558` | `over.segments.items.len > 0 -> Ambiguous` | records that are refused |
| `tar:564` | `e.name.len == 0 -> BadHeader` | headers that are refused |
| `tar:570` | `r.stored != 0 -> Ambiguous` | archives of Go; headers that are refused |
| `tar:572` | `(e.kind == .symlink or e.kind == .hard_link) and e.link.len == 0 -> BadHeader` | headers that are refused |
| `tar:582` | `std.mem.eql(u8, x.key, k) -> Ambiguous` | archives of Go; headers that contradict each other |
| `tar:583` | `std.mem.startsWith(u8, x.key, "GNU.sparse.") -> Ambiguous` | headers that contradict each other |
| `tar:586` | `r.global_bytes > r.options.limits.global_bytes -> LimitExceeded` | limits |
| `tar:594` | `r.globals.items.len >= r.options.limits.global_records -> LimitExceeded` | limits |
| `tar:612` | `more and list.items.len == before -> BadRecord` | headers that are refused |
| `tar:621` | `list.items.len >= r.options.limits.segments -> LimitExceeded` | limits |
| `tar:637` | `r.stored < block -> BadRecord` | limits |
| `tar:643` | `n == line.len -> BadRecord` | limits |
| `tar:651` | `v > r.options.limits.segments -> LimitExceeded` | limits |
| `tar:673` | `n <= space + 1 or n > s.len or s[n - 1] != '\n' -> BadRecord` | archives of Go; records that are refused |
| `tar:676` | `eq == 0 -> BadRecord` | records that are refused |
| `tar:688` | `list.items.len >= limits.segments -> LimitExceeded` | limits |
| `tar:699` | `s.offset < at -> BadRecord` | records that are refused |
| `tar:701` | `at > size -> BadRecord` | records that are refused |
| `tar:704` | `sum != stored -> BadRecord` | records that are refused |
| `tar:751` | `w.left != 0 -> WrongSize` | what does not fit or makes no sense is not written |
| `tar:756` | `std.mem.indexOfScalar(u8, s, 0) != null -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:758` | `e.name.len == 0 or is_link != (e.link.len > 0) -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:759` | `e.kind != .file and e.size != 0 or e.kind == .other or e.mode > 0o7777 or e.mtime.nsec > 999_999_999 -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:762` | `slash and e.kind != .dir -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:785` | `long_link and format == .ustar -> DoesNotFit` | what does not fit or makes no sense is not written |
| `tar:800` | `s.len >= 32 and format != .pax -> DoesNotFit` | what does not fit or makes no sense is not written |
| `tar:806` | `format != .gnu -> DoesNotFit` | what does not fit or makes no sense is not written |
| `tar:819` | `x.key.len == 0 or std.mem.indexOfAny(u8, x.key, "=\x00") != null or std.meta.stringToEnum(Over.Key, x.key) != null -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:823` | `e.records.len > 0 -> DoesNotFit` | what does not fit or makes no sense is not written |
| `tar:847` | `!octal(h[124..136], x.len) -> DoesNotFit` | what GNU tar wrote is written again, byte for byte; everything that pax can hold comes back |
| `tar:863` | `bytes.len > w.left -> WrongSize` | what does not fit or makes no sense is not written |
| `tar:878` | `w.left != 0 -> WrongSize` | what does not fit or makes no sense is not written |
| `tar:919` | `t.nsec > 999_999_999 -> BadEntry` | what does not fit or makes no sense is not written |
| `tar:942` | `!octal(b[124..136], len) -> DoesNotFit` | what GNU tar wrote is written again, byte for byte |
| `tar:111` | `want == s.u or want == s.s => want == s.u` | checksums of signed characters |
| `tar:111` | `want == s.u or want == s.s => want == s.s` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; archives of Go; sizes and maps that Go's reader_test.go gives; what GNU tar wrote is written again, byte for byte; headers that are refused; the end of a tar archive; memory that runs out |
| `tar:539` | `r.stored = over.size orelse noted; => r.stored = noted;` | archives of Go; sizes and maps that Go's reader_test.go gives; the size in a record counts, not the header's |
| `tar:483` | `for (r.globals.items) \|g\| try over.set(a, limits, g); => ` | global records hold until they are changed or taken back |
| `tar:260` | `return .{ .sec = -whole - 1, .nsec = 1_000_000_000 - ns }; => return .{ .sec = -whole, .nsec = 1_000_000_000 - ns };` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; what GNU tar wrote is written again, byte for byte; everything that pax can hold comes back |
| `tar:503` | `if (star) 476 else 500 => 500` | star's headers have a shorter prefix, and times behind it |
| `tar:566` | `e.name[e.name.len - 1] == '/') e.kind = .dir; => false) e.kind = .dir;` | headers that are refused |
| `tar:76` | `v \|= b; => v \|= b & 0x7f;` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; sizes and maps that Go's reader_test.go gives; what GNU tar wrote is written again, byte for byte; headers that are refused |
| `tar:664` | `return (block - size % block) % block; => return block - size % block;` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; sizes and maps that Go's reader_test.go gives; what GNU tar wrote is written again, byte for byte; the size in a record counts, not the header's; global records hold until they are changed or taken back; limits; the end of a tar archive; memory that runs out |
| `tar:377` | `while (m.len > 0 and r.pos >= m.*[0].offset + m.*[0].len) => if (m.len > 0 and r.pos >= m.*[0].offset + m.*[0].len)` | limits |
| `tar:359` | `r.failure = e; => r.failure = null;` | nothing is read after an error |
| `cpio:163` | `return @intCast((4 - r.at % 4) % 4); => return @intCast(4 - r.at % 4);` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; what GNU cpio and busybox wrote is written again, byte for byte; cpio that is refused; memory that runs out |
| `cpio:245` | `r.padding = (4 - e.size % 4) % 4; => r.padding = 0;` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; what GNU cpio and busybox wrote is written again, byte for byte; cpio that is refused; memory that runs out |
| `cpio:248` | `e.kind() == .file and e.size > 0) f[12] else null; => e.size > 0) f[12] else null;` | archives of GNU tar, bsdtar, CPython, GNU cpio and busybox; cpio that is refused |
| `names:53` | `if (named or depth == 0) return false; => if (depth == 0) return false;` | names.decltest.linkStays |
| `names:53` | `if (named or depth == 0) return false; => if (named) return false;` | names.decltest.linkStays |
