//! The entries of an archive as lines of text, to compare with other programs:
//! what tools/judge.py prints. For tests and tools.

const std = @import("std");
pub const tar = @import("tar.zig");
const cpio = @import("cpio.zig");
pub const zip = @import("zip.zig");
const Writer = std.Io.Writer;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Printable text with no blank in it.
pub fn escaped(w: *Writer, s: []const u8) Writer.Error!void {
    if (s.len == 0) return w.writeByte('-');
    for (s) |c| if (c > 0x20 and c < 0x7f and c != '\\') try w.writeByte(c) else try w.print("\\x{x:0>2}", .{c});
}

fn digest(r: anytype, buf: []u8) ![32]u8 {
    var h: Sha256 = .init(.{});
    while (true) {
        const n = try r.read(buf);
        if (n == 0) return h.finalResult();
        h.update(buf[0..n]);
    }
}

fn trimmed(name: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, name, "/");
    return if (t.len == 0) "/" else t;
}

/// `buf` is what the contents are read into, so its size is how they are cut up.
pub fn tarEntry(w: *Writer, r: *tar.Reader, e: tar.Entry, buf: []u8) !void {
    try w.print("{s} {o} {d} {d} ", .{ @tagName(e.kind), e.mode, e.uid, e.gid });
    try escaped(w, e.uname);
    try w.writeByte(' ');
    try escaped(w, e.gname);
    try w.print(" {d} {d}.{d:0>9} ", .{ if (e.kind == .file) e.size else 0, e.mtime.sec, e.mtime.nsec });
    if (e.kind == .file) try w.print("{x}", .{&try digest(r, buf)}) else try w.writeByte('-');
    try w.writeByte(' ');
    try escaped(w, trimmed(e.name));
    try w.writeByte(' ');
    try escaped(w, if (e.kind == .symlink or e.kind == .hard_link) e.link else "");
    try w.writeByte('\n');
}

/// The first name of every file that has several.
const Names = std.AutoHashMapUnmanaged([4]u32, []const u8);

/// `arena` keeps the names of files with several names, of which all but the first are
/// shown as links to that.
pub fn cpioEntry(arena: std.mem.Allocator, w: *Writer, r: *cpio.Reader, e: cpio.Entry, buf: []u8, seen: *Names) !void {
    const kind = e.kind();
    if (kind == .file and e.nlink > 1) {
        const first = try seen.getOrPut(arena, .{ r.archive, e.dev_major, e.dev_minor, e.ino });
        if (first.found_existing) {
            try w.print("hard_link {o} {d} {d} - - 0 {d}.000000000 - ", .{ e.mode & 0o7777, e.uid, e.gid, e.mtime });
            try escaped(w, trimmed(e.name));
            try w.writeByte(' ');
            try escaped(w, first.value_ptr.*);
            return w.writeByte('\n');
        }
        first.value_ptr.* = try arena.dupe(u8, e.name);
    }
    try w.print("{s} {o} {d} {d} - - {d} {d}.000000000 ", .{ @tagName(kind), e.mode & 0o7777, e.uid, e.gid, if (kind == .file) e.size else 0, e.mtime });
    if (kind == .file) try w.print("{x}", .{&try digest(r, buf)}) else try w.writeByte('-');
    try w.writeByte(' ');
    try escaped(w, trimmed(e.name));
    try w.writeByte(' ');
    var link: [4096]u8 = undefined;
    var n: usize = 0;
    if (kind == .symlink) {
        if (e.size > link.len) return error.LimitExceeded;
        while (n < e.size) n += try r.read(link[n..]);
    }
    try escaped(w, link[0..n]);
    try w.writeByte('\n');
}

/// Everything in the archive that `in` gives, told by its first bytes.
pub fn all(gpa: std.mem.Allocator, w: *Writer, in: *std.Io.Reader, buf: []u8, options: tar.Options) !void {
    const start = in.peek(6) catch |e| return if (e == error.EndOfStream) error.Truncated else e;
    if (std.mem.startsWith(u8, start, "07070")) {
        var r: cpio.Reader = .init(gpa, in, .{ .trailing = .join });
        defer r.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var seen: Names = .empty;
        while (try r.next()) |e| try cpioEntry(arena.allocator(), w, &r, e, buf, &seen);
    } else {
        var r: tar.Reader = .init(gpa, in, options);
        defer r.deinit();
        while (try r.next()) |e| try tarEntry(w, &r, e, buf);
    }
}

/// Times are those of an extra field, or MS-DOS's as if they were UTC.
pub fn zipEntry(gpa: std.mem.Allocator, w: *Writer, z: *const zip.Reader, e: *const zip.Entry, buf: []u8) !void {
    const kind = e.kind();
    const sec = e.mtime() orelse zip.DosTime.from(e.dos).seconds();
    // MS-DOS marks what cannot be written.
    const mode = e.mode() orelse @as(u16, if (kind == .dir) 0o777 else if ((e.host == 0 or e.host == 11 or e.host == 14) and e.external & 1 != 0) 0o444 else 0o666);
    try w.print("{s} {o} 0 0 - - {d} {d}.000000000 ", .{ @tagName(kind), mode & 0o7777, if (kind == .file) e.size else 0, sec });
    if (kind == .file) {
        const c = try zip.Contents.open(gpa, z, e);
        defer c.close();
        try w.print("{x}", .{&try digest(c, buf)});
    } else try w.writeByte('-');
    try w.writeByte(' ');
    try escaped(w, trimmed(e.name));
    try w.writeByte(' ');
    if (kind == .symlink) {
        const link = try z.readAlloc(gpa, e, 4096);
        defer gpa.free(link);
        try escaped(w, link);
    } else try w.writeByte('-');
    try w.writeByte('\n');
}

pub fn zipAll(gpa: std.mem.Allocator, w: *Writer, src: zip.Source, buf: []u8, options: zip.Options) !void {
    var z: zip.Reader = try .init(gpa, src, options);
    defer z.deinit();
    for (z.entries) |*e| try zipEntry(gpa, w, &z, e, buf);
}
