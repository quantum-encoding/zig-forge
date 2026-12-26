//! Archives put together from pieces of others, read here and by libarchive:
//!   partners SECONDS SEED FILE...       until the time is over
//!   partners --case SEED NUMBER FILE... one case, which goes to ./case.bin, with both lists
//!
//! Entries are left out, repeated, moved and borrowed, fields and records changed, and the sums
//! made right again. What both take has to be the same list. The tally tells what one of them
//! refuses, and which field was the first to differ, with a case for each. Cases that both take
//! and list differently are all named, up to 3000.

const std = @import("std");
const listing = @import("listing");
const Allocator = std.mem.Allocator;
const Random = std.Random;
const Sha256 = std.crypto.hash.sha2.Sha256;

const La = opaque {};
const LaEntry = opaque {};
extern "c" fn archive_read_new() ?*La;
extern "c" fn archive_read_support_format_tar(*La) c_int;
extern "c" fn archive_read_support_format_cpio(*La) c_int;
extern "c" fn archive_read_support_format_zip_seekable(*La) c_int;
extern "c" fn archive_read_open_memory(*La, [*]const u8, usize) c_int;
extern "c" fn archive_read_next_header(*La, *?*LaEntry) c_int;
extern "c" fn archive_read_data(*La, [*]u8, usize) isize;
extern "c" fn archive_read_free(*La) c_int;
extern "c" fn archive_error_string(*La) ?[*:0]const u8;
extern "c" fn archive_entry_pathname(*LaEntry) ?[*:0]const u8;
extern "c" fn archive_entry_symlink(*LaEntry) ?[*:0]const u8;
extern "c" fn archive_entry_hardlink(*LaEntry) ?[*:0]const u8;
extern "c" fn archive_entry_uname(*LaEntry) ?[*:0]const u8;
extern "c" fn archive_entry_gname(*LaEntry) ?[*:0]const u8;
extern "c" fn archive_entry_filetype(*LaEntry) c_uint;
extern "c" fn archive_entry_perm(*LaEntry) c_uint;
extern "c" fn archive_entry_uid(*LaEntry) i64;
extern "c" fn archive_entry_gid(*LaEntry) i64;
extern "c" fn archive_entry_mtime(*LaEntry) i64;
extern "c" fn archive_entry_mtime_nsec(*LaEntry) c_long;
extern "c" fn setlocale(c_int, [*:0]const u8) ?[*:0]const u8;

const Format = enum { tar, cpio, zip };
/// Contents beyond this are not compared: holes cost nothing to claim.
const contents_max = 1 << 22;

fn formatOf(b: []const u8) ?Format {
    if (b.len < 22) return null;
    if (std.mem.startsWith(u8, b, "07070")) return .cpio;
    if (std.mem.startsWith(u8, b, "PK")) return .zip;
    return if (b.len >= 1024 and b.len % 512 == 0) .tar else null;
}

/// An archive in pieces. Of ZIP each piece is an entry and has its record in the directory too.
const Parts = struct {
    list: std.ArrayList(Part) = .empty,
    const Part = struct { bytes: []u8, central: []u8 = &.{} };
};

fn octal(f: []const u8) usize {
    var v: usize = 0;
    for (f) |c| if (c >= '0' and c <= '7') {
        v = v *% 8 +% (c - '0');
    };
    return v;
}

fn hex(f: []const u8) usize {
    return std.fmt.parseInt(u32, f, 16) catch 0;
}

fn up(n: usize, to: usize) usize {
    return std.mem.alignForward(usize, n, to);
}

fn isHeader(h: []const u8) bool {
    return h.len >= 512 and h[0] != 0 and h[154] == 0 and h[148] >= '0' and h[148] <= '7';
}

fn take(a: Allocator, b: []const u8, format: Format) !Parts {
    var p: Parts = .{};
    switch (format) {
        .tar => {
            var i: usize = 0;
            while (i + 512 <= b.len) {
                var n: usize = 512;
                if (isHeader(b[i..])) n = @min(512 + up(@min(octal(b[i + 124 ..][0..12]), b.len), 512), b.len - i);
                if (n > 512 or !std.mem.allEqual(u8, b[i..][0..512], 0)) try p.list.append(a, .{ .bytes = try a.dupe(u8, b[i..][0..n]) });
                i += n;
            }
        },
        .cpio => {
            var i: usize = 0;
            while (i + 110 <= b.len and std.mem.startsWith(u8, b[i..], "07070")) {
                const head = up(110 + @min(hex(b[i + 94 ..][0..8]), b.len), 4);
                const n = @min(head + up(@min(hex(b[i + 54 ..][0..8]), b.len), 4), b.len - i);
                if (std.mem.indexOf(u8, b[i..][0..@min(n, 130)], "TRAILER!!!") == null) try p.list.append(a, .{ .bytes = try a.dupe(u8, b[i..][0..n]) });
                i += n;
            }
        },
        .zip => {
            const end = std.mem.lastIndexOf(u8, b, "PK\x05\x06") orelse return p;
            if (end + 22 > b.len) return p;
            var i: usize = std.mem.readInt(u32, b[end + 16 ..][0..4], .little);
            while (i + 46 <= end and std.mem.startsWith(u8, b[i..], "PK\x01\x02")) {
                const short = struct {
                    fn f(x: []const u8, at: usize) usize {
                        return std.mem.readInt(u16, x[at..][0..2], .little);
                    }
                }.f;
                const n = 46 + short(b, i + 28) + short(b, i + 30) + short(b, i + 32);
                const at: usize = std.mem.readInt(u32, b[i + 42 ..][0..4], .little);
                if (i + n > end or at + 30 > end) break;
                // Up to the next signature, which takes a descriptor with it.
                var stop = @min(end, at + 30 + short(b, at + 26) + short(b, at + 28) + std.mem.readInt(u32, b[i + 20 ..][0..4], .little));
                if (short(b, i + 8) & 8 != 0) stop = @min(end, stop + if (std.mem.startsWith(u8, b[stop..], "PK\x07\x08")) @as(usize, 16) else 12);
                if (stop > at) try p.list.append(a, .{ .bytes = try a.dupe(u8, b[at..stop]), .central = try a.dupe(u8, b[i..][0..n]) });
                i += n;
            }
        },
    }
    return p;
}

fn put(a: Allocator, r: Random, p: *const Parts, format: Format) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (format) {
        .tar => {
            for (p.list.items) |x| try out.appendSlice(a, x.bytes);
            try out.appendNTimes(a, 0, 1024);
        },
        .cpio => {
            for (p.list.items) |x| try out.appendSlice(a, x.bytes);
            try out.appendSlice(a, "070701");
            for (0..13) |i| try out.appendSlice(a, if (i == 11) "0000000B" else if (i == 4) "00000001" else "00000000");
            try out.appendSlice(a, "TRAILER!!!\x00\x00\x00\x00");
        },
        .zip => {
            var directory: std.ArrayList(u8) = .empty;
            for (p.list.items) |x| {
                const at: u32 = @intCast(out.items.len);
                try out.appendSlice(a, x.bytes);
                const c = try a.dupe(u8, x.central);
                if (r.uintLessThan(u8, 60) > 0) std.mem.writeInt(u32, c[42..46], at, .little);
                try directory.appendSlice(a, c);
            }
            const at: u32 = @intCast(out.items.len);
            const count: u16 = @intCast(p.list.items.len);
            try out.appendSlice(a, directory.items);
            var end: [22]u8 = @splat(0);
            end[0..4].* = "PK\x05\x06".*;
            std.mem.writeInt(u16, end[8..10], count, .little);
            std.mem.writeInt(u16, end[10..12], count, .little);
            std.mem.writeInt(u32, end[12..16], @intCast(directory.items.len), .little);
            std.mem.writeInt(u32, end[16..20], at, .little);
            if (r.uintLessThan(u8, 60) == 0) end[r.intRangeLessThan(usize, 4, 22)] +%= 1;
            try out.appendSlice(a, &end);
        },
    }
    return out.items;
}

const names = [_][]const u8{ "a", "a/", "a/b", "./a", "/a", "../a", "a//b", "a/../b", "/", ".", "a\\b", "\xc3\xa9", "\xff", "a b", "a\nb" };
const numbers = [_][]const u8{ "0", "1", "5", "511", "512", "513", "1024", "00000000005", "", "-1", "+5", " 5", "5 ", "1e3", "0x10", "8589934592", "18446744073709551615", "18446744073709551616" };
const times = [_][]const u8{ "0", "1.5", "-1", "-1.25", "1350244992.023960108", "1.", ".5", "", "9223372036854775807", "1.1234567891234", "-0.5" };
const keys = [_][]const u8{ "path", "linkpath", "size", "uid", "gid", "uname", "gname", "mtime", "atime", "comment", "SCHILY.xattr.user.a", "GNU.sparse.name", "GNU.sparse.realsize", "GNU.sparse.size", "GNU.sparse.numblocks", "GNU.sparse.offset", "GNU.sparse.numbytes", "GNU.sparse.map", "GNU.sparse.major", "GNU.sparse.minor", "hdrcharset", "SCHILY.realsize" };

fn pick(r: Random, list: []const []const u8) []const u8 {
    return list[r.uintLessThan(usize, list.len)];
}

/// Bytes of a pax header: a few records, mostly with values of their kind.
fn records(a: Allocator, r: Random) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
        const k = pick(r, &keys);
        const v = if (r.uintLessThan(u8, 12) == 0)
            pick(r, &names)
        else if (std.mem.endsWith(u8, k, "time"))
            pick(r, &times)
        else if (std.mem.endsWith(u8, k, "map"))
            pick(r, &.{ "0,5", "0,512,1024,512", "5,0", "1,2,3", "", "0,1,1,1", "512,512,0,512" })
        else if (std.mem.startsWith(u8, k, "GNU.sparse.m"))
            pick(r, &.{ "0", "1", "2" })
        else if (std.mem.endsWith(u8, k, "id") or std.mem.indexOf(u8, k, "size") != null or std.mem.startsWith(u8, k, "GNU.sparse.n") and !std.mem.endsWith(u8, k, "name") or std.mem.endsWith(u8, k, "offset"))
            pick(r, &numbers)
        else
            pick(r, &names);
        // The length counts itself.
        var n = k.len + v.len + 3;
        n += std.fmt.count("{d}", .{n + std.fmt.count("{d}", .{n})});
        if (r.uintLessThan(u8, 50) == 0) n +%= 1;
        try out.appendSlice(a, try std.fmt.allocPrint(a, "{d} {s}={s}\n", .{ n, k, v }));
    }
    return out.items;
}

fn meta(a: Allocator, flag: u8, text: []const u8) ![]u8 {
    const b = try a.alloc(u8, 512 + up(text.len, 512));
    @memset(b, 0);
    @memcpy(b[0..13], "././@LongLink");
    _ = try std.fmt.bufPrint(b[100..136], "0000644\x000000000\x000000000\x00{o:0>11}\x00", .{text.len});
    @memcpy(b[136..147], "00000000000");
    b[156] = flag;
    @memcpy(b[257..265], if (flag == 'L' or flag == 'K') "ustar  \x00" else "ustar\x0000");
    @memcpy(b[512..][0..text.len], text);
    return b;
}

const tar_fields = [_][2]usize{ .{ 0, 100 }, .{ 100, 8 }, .{ 108, 8 }, .{ 116, 8 }, .{ 124, 12 }, .{ 136, 12 }, .{ 156, 1 }, .{ 157, 100 }, .{ 257, 8 }, .{ 265, 32 }, .{ 297, 32 }, .{ 329, 8 }, .{ 337, 8 }, .{ 345, 155 }, .{ 386, 24 }, .{ 482, 1 }, .{ 483, 12 } };

fn editTar(a: Allocator, r: Random, p: *Parts) !void {
    const i = r.uintLessThan(usize, p.list.items.len);
    switch (r.uintLessThan(u8, 10)) {
        0, 1, 2 => return p.list.insert(a, i, .{ .bytes = try meta(a, if (r.uintLessThan(u8, 6) == 0) 'g' else 'x', try records(a, r)) }),
        3 => {
            const s = pick(r, &names);
            const nul = r.uintAtMost(usize, 2);
            const text = try std.mem.concat(a, u8, &.{ s, "\x00\x00"[0..nul], if (r.uintLessThan(u8, 8) == 0) "x" else "" });
            return p.list.insert(a, i, .{ .bytes = try meta(a, if (r.boolean()) 'L' else 'K', text) });
        },
        else => {},
    }
    const h = p.list.items[i].bytes;
    if (!isHeader(h)) return;
    const f = tar_fields[r.uintLessThan(usize, tar_fields.len)];
    const field = h[f[0]..][0..f[1]];
    switch (r.uintLessThan(u8, 6)) {
        0 => field[r.uintLessThan(usize, field.len)] = r.int(u8),
        1 => {
            // Base 256.
            @memset(field, 0);
            field[0] = if (r.uintLessThan(u8, 4) == 0) 0xff else 0x80;
            field[field.len - 1] = r.int(u8);
        },
        2 => {
            const s = pick(r, &.{ "0", "1", "2", "3", "4", "5", "6", "7", "S", "x", "V", "D", "\x00", "A", "ustar", " ", "00000000005", "    5 ", "5\x005", "8", "0000001 \x00" });
            @memcpy(field[0..@min(s.len, field.len)], s[0..@min(s.len, field.len)]);
        },
        3 => @memset(field, 0),
        4 => {
            const s = pick(r, &names);
            if (field.len >= 32) {
                @memset(field, 0);
                @memcpy(field[0..s.len], s);
            } else h[156] = pick(r, &.{ "0", "1", "2", "5", "7", "\x00", "S" })[0];
        },
        else => @memset(field, if (r.boolean()) 'a' else '7'),
    }
}

fn sumTar(h: []u8) void {
    @memset(h[148..156], ' ');
    var sum: u32 = 0;
    for (h[0..512]) |c| sum += c;
    for (0..6) |k| h[153 - k] = '0' + @as(u8, @intCast(sum >> @intCast(3 * k) & 7));
    h[154] = 0;
}

fn editCpio(r: Random, h: []u8) void {
    if (h.len < 111) return;
    const f = h[6 + 8 * r.uintLessThan(usize, 13) ..][0..8];
    switch (r.uintLessThan(u8, 5)) {
        0 => f[r.uintLessThan(usize, 8)] = "0123456789abcdefABCDEFx -+"[r.uintLessThan(usize, 26)],
        1 => f.* = "00000000".*,
        2 => f.* = pick(r, &.{ "00000001", "00000002", "0000A1FF", "000081A4", "000041ED", "0000C1ED", "000021A4", "FFFFFFFF", "00000004" })[0..8].*,
        3 => h[5] = "012"[r.uintLessThan(usize, 3)],
        else => h[110 + r.uintLessThan(usize, @min(h.len - 110, 20))] = r.int(u8),
    }
}

/// In both headers alike, most of the time, as they have to agree.
fn editZip(r: Random, x: *Parts.Part) void {
    const l = x.bytes;
    const c = x.central;
    // Places in the local header and in the directory, and how many bytes.
    const fields = [_][3]usize{ .{ 4, 6, 2 }, .{ 6, 8, 2 }, .{ 8, 10, 2 }, .{ 10, 12, 4 }, .{ 14, 16, 4 }, .{ 18, 20, 4 }, .{ 22, 24, 4 }, .{ 26, 28, 2 }, .{ 28, 30, 2 }, .{ 30, 46, 1 }, .{ 31, 47, 1 }, .{ 30, 4, 2 }, .{ 30, 38, 4 } };
    const f = fields[r.uintLessThan(usize, fields.len)];
    if (l.len < f[0] + f[2] or c.len < f[1] + f[2]) return;
    var v: [4]u8 = undefined;
    @memcpy(v[0..f[2]], c[f[1]..][0..f[2]]);
    switch (r.uintLessThan(u8, 6)) {
        0 => v[r.uintLessThan(usize, f[2])] = r.int(u8),
        1 => v[0] ^= @as(u8, 1) << r.int(u3),
        2 => @memset(&v, 0xff),
        3 => @memset(&v, 0),
        4 => v[0] = "/.\\\x00\x08\x5d"[r.uintLessThan(usize, 6)],
        else => if (c.len > 46) {
            // Something in the extra fields.
            const at = r.intRangeLessThan(usize, 46, c.len);
            c[at] = r.int(u8);
            return;
        },
    }
    // Attributes and the system are only in the directory.
    const both = f[1] != 4 and f[1] != 38;
    const which = r.uintLessThan(u8, 5);
    if (which != 0) @memcpy(c[f[1]..][0..f[2]], v[0..f[2]]);
    if (both and which != 1) @memcpy(l[f[0]..][0..f[2]], v[0..f[2]]);
}

const Corpus = struct { format: Format, bytes: []const u8 };

fn make(a: Allocator, r: Random, corpus: []const Corpus) !Corpus {
    const base = corpus[r.uintLessThan(usize, corpus.len)];
    var p = try take(a, base.bytes, base.format);
    if (p.list.items.len > 40) p.list.items.len = 40;
    for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
        const n = p.list.items.len;
        if (n == 0) break;
        const i = r.uintLessThan(usize, n);
        const j = r.uintLessThan(usize, n);
        const x = p.list.items[i];
        const copy: Parts.Part = .{ .bytes = try a.dupe(u8, x.bytes), .central = try a.dupe(u8, x.central) };
        switch (r.uintLessThan(u8, 12)) {
            0 => _ = p.list.orderedRemove(i),
            1 => try p.list.insert(a, j, copy),
            2 => std.mem.swap(Parts.Part, &p.list.items[i], &p.list.items[j]),
            3 => {
                const other = corpus[r.uintLessThan(usize, corpus.len)];
                if (other.format != base.format) continue;
                const q = try take(a, other.bytes, other.format);
                if (q.list.items.len > 0) try p.list.insert(a, i, q.list.items[r.uintLessThan(usize, q.list.items.len)]);
            },
            4 => if (x.bytes.len > 0) {
                x.bytes[r.uintLessThan(usize, x.bytes.len)] ^= @as(u8, 1) << r.int(u3);
            },
            else => switch (base.format) {
                .tar => try editTar(a, r, &p),
                .cpio => editCpio(r, x.bytes),
                .zip => editZip(r, &p.list.items[i]),
            },
        }
    }
    if (base.format == .tar and r.uintLessThan(u8, 30) > 0) for (p.list.items) |x| if (isHeader(x.bytes)) sumTar(x.bytes);
    return .{ .format = base.format, .bytes = try put(a, r, &p, base.format) };
}

const Verdict = struct { list: []const u8, why: ?[]const u8 = null, warned: bool = false };

fn small(a: Allocator, c: Corpus) !bool {
    if (c.format != .tar) return true;
    var in: std.Io.Reader = .fixed(c.bytes);
    var r: listing.tar.Reader = .init(a, &in, .{});
    defer r.deinit();
    var n: u64 = 0;
    while (r.next() catch return n < contents_max) |e| {
        n +|= e.size;
        if (n >= contents_max) return false;
    }
    return true;
}

fn ours(a: Allocator, c: Corpus) !Verdict {
    var out: std.Io.Writer.Allocating = .init(a);
    var buf: [4096]u8 = undefined;
    const e: anyerror = if (c.format == .zip) blk: {
        listing.zipAll(a, &out.writer, .fixed(&c.bytes), &buf, .{}) catch |e| break :blk e;
        // The local header of what is no file counts too.
        var z: listing.zip.Reader = try .init(a, .fixed(&c.bytes), .{});
        for (z.entries) |*e| (listing.zip.Contents.open(a, &z, e) catch |x| break :blk x).close();
        return .{ .list = out.written() };
    } else blk: {
        var in: std.Io.Reader = .fixed(c.bytes);
        listing.all(a, &out.writer, &in, &buf, .{}) catch |e| break :blk e;
        return .{ .list = out.written() };
    };
    if (e == error.OutOfMemory) return error.OutOfMemory;
    return .{ .list = out.written(), .why = @errorName(e) };
}

fn theirs(a: Allocator, c: Corpus) !Verdict {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    const la = archive_read_new() orelse return error.OutOfMemory;
    defer _ = archive_read_free(la);
    _ = switch (c.format) {
        .tar => archive_read_support_format_tar(la),
        .cpio => archive_read_support_format_cpio(la),
        .zip => archive_read_support_format_zip_seekable(la),
    };
    var warned = false;
    const failed = struct {
        fn f(x: *La, o: *std.Io.Writer.Allocating, al: Allocator, warn: bool) !Verdict {
            return .{ .list = o.written(), .warned = warn, .why = try al.dupe(u8, if (archive_error_string(x)) |s| std.mem.span(s) else "?") };
        }
    }.f;
    if (archive_read_open_memory(la, c.bytes.ptr, c.bytes.len) != 0) return failed(la, &out, a, false);
    while (true) {
        var entry: ?*LaEntry = null;
        const s = archive_read_next_header(la, &entry);
        if (s == 1) return .{ .list = out.written(), .warned = warned };
        if (s < -20) return failed(la, &out, a, warned);
        warned = warned or s != 0;
        const e = entry.?;
        const hard = archive_entry_hardlink(e);
        const kind: []const u8 = if (hard != null) "hard_link" else switch (archive_entry_filetype(e)) {
            0o100000 => "file",
            0o120000 => "symlink",
            0o040000 => "dir",
            0o020000 => "char_device",
            0o060000 => "block_device",
            0o010000 => "fifo",
            0o140000 => "socket",
            else => "other",
        };
        const is_file = std.mem.eql(u8, kind, "file");
        var size: usize = 0;
        var h: Sha256 = .init(.{});
        var buf: [4096]u8 = undefined;
        while (is_file) {
            const n = archive_read_data(la, &buf, buf.len);
            if (n < 0) return failed(la, &out, a, warned);
            if (n == 0) break;
            h.update(buf[0..@intCast(n)]);
            size += @intCast(n);
            if (size > 4 * contents_max) return .{ .list = out.written(), .why = "large" };
        }
        try w.print("{s} {o} {d} {d} ", .{ kind, archive_entry_perm(e) & 0o7777, archive_entry_uid(e), archive_entry_gid(e) });
        try word(w, archive_entry_uname(e));
        try w.writeByte(' ');
        try word(w, archive_entry_gname(e));
        try w.print(" {d} {d}.{d:0>9} ", .{ size, archive_entry_mtime(e), @as(u64, @intCast(@max(0, archive_entry_mtime_nsec(e)))) });
        if (is_file) try w.print("{x}", .{&h.finalResult()}) else try w.writeByte('-');
        try w.writeByte(' ');
        const name = if (archive_entry_pathname(e)) |s2| std.mem.span(s2) else "";
        const trimmed = std.mem.trimEnd(u8, name, "/");
        try listing.escaped(w, if (trimmed.len == 0) "/" else trimmed);
        try w.writeByte(' ');
        try word(w, hard orelse if (std.mem.eql(u8, kind, "symlink")) archive_entry_symlink(e) else null);
        try w.writeByte('\n');
    }
}

fn word(w: *std.Io.Writer, s: ?[*:0]const u8) !void {
    try listing.escaped(w, if (s) |x| std.mem.span(x) else "");
}

const field_names = [_][]const u8{ "kind", "mode", "uid", "gid", "uname", "gname", "size", "time", "contents", "name", "link" };

/// What the first difference between two lists is in. The list has no owners of ZIP, and modes only
/// from Unix; and libarchive counts parts of a second before 1970 forwards.
fn difference(format: Format, a: []const u8, b: []const u8) ?[]const u8 {
    var i = std.mem.splitScalar(u8, a, '\n');
    var j = std.mem.splitScalar(u8, b, '\n');
    while (true) {
        const x = i.next();
        const y = j.next();
        if (x == null and y == null) return null;
        if (x == null or y == null) return "number of entries";
        if (std.mem.eql(u8, x.?, y.?)) continue;
        if (x.?.len == 0 or y.?.len == 0) return "number of entries";
        var k = std.mem.splitScalar(u8, x.?, ' ');
        var l = std.mem.splitScalar(u8, y.?, ' ');
        for (field_names, 0..) |f, at| {
            const u = k.next() orelse "";
            const v = l.next() orelse "";
            if (std.mem.eql(u8, u, v)) continue;
            if (format == .zip and at >= 1 and at <= 5) continue;
            if (at == 7 and u[0] == '-' and !std.mem.endsWith(u8, u, ".000000000")) continue;
            return f;
        }
    }
}

fn compare(a: Allocator, c: Corpus, show: bool) ![]const u8 {
    if (!try small(a, c)) return "large";
    const x = try ours(a, c);
    const y = try theirs(a, c);
    if (show) std.debug.print("here:\n{s}{s}\nlibarchive{s}:\n{s}{s}\n", .{ x.list, x.why orelse "", if (y.warned) ", with a warning" else "", y.list, y.why orelse "" });
    if (x.why) |e| {
        if (y.why != null) return std.fmt.allocPrint(a, "{t}: refused by both", .{c.format});
        return std.fmt.allocPrint(a, "{t}: here {s}, taken by libarchive{s}", .{ c.format, e, if (y.warned) " with a warning" else "" });
    }
    if (y.why) |e| return std.fmt.allocPrint(a, "{t}: taken here, libarchive: {s}", .{ c.format, e[0 .. std.mem.indexOfScalar(u8, e, ':') orelse e.len] });
    if (difference(c.format, x.list, y.list)) |f| return std.fmt.allocPrint(a, "{t}: taken by both{s}, another {s}", .{ c.format, if (y.warned) ", with a warning" else "", f });
    return std.fmt.allocPrint(a, "{t}: the same", .{c.format});
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4) return error.Usage;
    // LC_ALL on Linux. Names are converted by the locale.
    _ = setlocale(6, "C.UTF-8");
    const one = std.mem.eql(u8, args[1], "--case");
    var corpus: std.ArrayList(Corpus) = .empty;
    for (args[if (one) 4 else 3..]) |path| {
        const b = try std.Io.Dir.cwd().readFileAlloc(io, path, init.arena.allocator(), .limited(1 << 26));
        if (b.len > 1 << 17) continue;
        try corpus.append(init.arena.allocator(), .{ .format = formatOf(b) orelse continue, .bytes = b });
    }
    const seed = try std.fmt.parseInt(u64, args[2], 10);
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    if (one) {
        var prng: Random.DefaultPrng = .init(seed *% 0x9e3779b97f4a7c15 +% try std.fmt.parseInt(u64, args[3], 10));
        const c = try make(arena.allocator(), prng.random(), corpus.items);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "case.bin", .data = c.bytes });
        std.debug.print("{s}\n", .{try compare(arena.allocator(), c, true)});
        return;
    }
    const seconds = try std.fmt.parseInt(i64, args[1], 10);
    const Count = struct { n: u64, first: u64 };
    var tally: std.StringArrayHashMapUnmanaged(Count) = .empty;
    defer tally.deinit(gpa);
    const start = std.Io.Clock.awake.now(io);
    var differ: u64 = 0;
    var n: u64 = 0;
    while (n % 64 != 0 or start.untilNow(io, .awake).toSeconds() < seconds) : (n += 1) {
        _ = arena.reset(.{ .retain_with_limit = 1 << 24 });
        var prng: Random.DefaultPrng = .init(seed *% 0x9e3779b97f4a7c15 +% n);
        const c = try make(arena.allocator(), prng.random(), corpus.items);
        const what = try compare(arena.allocator(), c, false);
        if (std.mem.indexOf(u8, what, "another") != null) {
            differ += 1;
            if (differ <= 3000) std.debug.print("differs: {d} {s}\n", .{ n, what });
        }
        const e = try tally.getOrPut(gpa, what);
        if (!e.found_existing) {
            e.key_ptr.* = try init.arena.allocator().dupe(u8, what);
            e.value_ptr.* = .{ .n = 0, .first = n };
        }
        e.value_ptr.n += 1;
    }
    std.debug.print("{d} cases\n", .{n});
    for (tally.keys(), tally.values()) |k, v| std.debug.print("{d:>9} {s} (case {d})\n", .{ v.n, k, v.first });
}
