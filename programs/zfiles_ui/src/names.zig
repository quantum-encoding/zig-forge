//! File names as they are shown and as they are given. A name is any bytes but "/" and NUL, so one
//! may hold what moves the cursor, reverses the text after it or shows nothing at all: it is
//! shown spelled out, and a new name may not have it.

const std = @import("std");

/// Longest name a file system here takes.
pub const max = 255;
/// Longest `safe` gives for one: ten characters for one of two bytes at worst.
pub const max_shown = max * 5;

/// Whether this character would not show as itself.
pub fn hidden(cp: u21) bool {
    return switch (cp) {
        0...0x1f, 0x7f...0x9f => true,
        // Soft hyphen, zero width, direction marks and overrides, separators, invisible operators,
        // tags, variation selectors.
        0xad, 0x61c, 0x180e, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfe00...0xfe0f, 0xfeff, 0xfff9...0xfffb => true,
        0xe0000...0xe0fff => true,
        else => false,
    };
}

/// Longest that `spell` writes.
pub const max_spelled = 10;

/// A character that is `hidden` as it is shown: `\x1B`, or `\u{202E}`.
pub fn spell(buf: *[max_spelled]u8, cp: u21) []const u8 {
    return (if (cp < 0x80) std.fmt.bufPrint(buf, "\\x{X:0>2}", .{cp}) else std.fmt.bufPrint(buf, "\\u{{{X}}}", .{cp})) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE at most six digits and four characters
}

const Piece = struct { len: usize, cp: ?u21 };

fn next(s: []const u8) Piece {
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return .{ .len = 1, .cp = null };
    if (n > s.len) return .{ .len = 1, .cp = null };
    return .{ .len = n, .cp = std.unicode.utf8Decode(s[0..n]) catch return .{ .len = 1, .cp = null } };
}

pub fn plain(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const p = next(s[i..]);
        if (p.cp == null or hidden(p.cp.?)) return false;
        i += p.len;
    }
    return true;
}

/// `name` for the eye: always UTF-8, never a control character. What cannot be shown is written
/// as `\x1B` or `\u{202E}`. In such a name, and in one that has those very letters, a backslash is
/// two, so that no two names look the same.
/// What does not fit in `buf` is left out.
pub fn safe(buf: []u8, name: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    const as_is = plain(name) and std.mem.indexOf(u8, name, "\\x") == null and
        std.mem.indexOf(u8, name, "\\u") == null and std.mem.indexOf(u8, name, "\\\\") == null;
    var i: usize = 0;
    while (i < name.len) {
        const p = next(name[i..]);
        const kept = w.end;
        var b: [max_spelled]u8 = undefined;
        const r = if (as_is)
            w.writeAll(name[i..][0..p.len])
        else if (p.cp) |cp| (if (cp == '\\') w.writeAll("\\\\") else if (!hidden(cp)) w.writeAll(name[i..][0..p.len]) else w.writeAll(spell(&b, cp))) else w.print("\\x{X:0>2}", .{name[i]});
        r catch {
            w.end = kept;
            break;
        };
        i += p.len;
    }
    return buf[0..w.end];
}

/// The name that `safe` shows as `text`; null: `text` has a backslash that spells nothing, or `buf`
/// is too short.
pub fn unsafe(buf: []u8, text: []const u8) ?[]const u8 {
    const spelled = std.mem.indexOf(u8, text, "\\x") != null or std.mem.indexOf(u8, text, "\\u") != null or std.mem.indexOf(u8, text, "\\\\") != null;
    var w: std.Io.Writer = .fixed(buf);
    if (!spelled) {
        w.writeAll(text) catch return null;
        return w.buffered();
    }
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '\\') {
            w.writeByte(text[i]) catch return null;
            i += 1;
            continue;
        }
        const rest = text[i + 1 ..];
        if (rest.len == 0) return null;
        switch (rest[0]) {
            '\\' => {
                w.writeByte('\\') catch return null;
                i += 2;
            },
            'x' => {
                if (rest.len < 3) return null;
                const c = std.fmt.parseInt(u8, rest[1..3], 16) catch return null;
                // No name has it, and a system call would take the path to end there.
                if (c == 0) return null;
                w.writeByte(c) catch return null;
                i += 4;
            },
            'u' => {
                const end = std.mem.indexOfScalar(u8, rest, '}') orelse return null;
                if (rest.len < 2 or rest[1] != '{' or end < 3) return null;
                var u: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(std.fmt.parseInt(u21, rest[2..end], 16) catch return null, &u) catch return null;
                if (u[0] == 0) return null;
                w.writeAll(u[0..n]) catch return null;
                i += 1 + end + 1;
            },
            else => return null,
        }
    }
    return w.buffered();
}

pub const Bad = enum { empty, dots, slash, too_long, hidden };

/// What is wrong with `name` for a new file; null: nothing.
pub fn wrong(name: []const u8) ?Bad {
    if (name.len == 0) return .empty;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return .dots;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return .slash;
    if (name.len > max) return .too_long;
    if (!plain(name)) return .hidden;
    return null;
}

pub fn why(b: Bad) []const u8 {
    return switch (b) {
        .empty => "Give it a name.",
        .dots => "\".\" and \"..\" are taken: they mean this folder and the one above.",
        .slash => "A name cannot have a \"/\" in it.",
        .too_long => "That name is too long.",
        .hidden => "That name has characters in it that do not show.",
    };
}

/// The `n`th other name for `name`: "photo (2).jpg" for "photo.jpg". Cut between characters to
/// fit a file system.
pub fn numbered(buf: *[max]u8, name: []const u8, n: usize) []const u8 {
    // A leading dot begins the name, not an extension.
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
    var stem = if (dot == 0 or name.len - dot > 16) name else name[0..dot];
    const ext = name[stem.len..];
    var b: [32]u8 = undefined;
    const tail = std.fmt.bufPrint(&b, " ({d})", .{n}) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE twenty digits and three characters fit
    while (stem.len + tail.len + ext.len > max) {
        stem.len -= 1;
        while (stem.len > 0 and stem.ptr[stem.len] & 0xc0 == 0x80) stem.len -= 1;
    }
    @memcpy(buf[0..stem.len], stem);
    @memcpy(buf[stem.len..][0..tail.len], tail);
    @memcpy(buf[stem.len + tail.len ..][0..ext.len], ext);
    return buf[0 .. stem.len + tail.len + ext.len];
}

/// Folders first, then by letters without their case, then by bytes, so that the order is one.
pub fn before(a_dir: bool, a: []const u8, b_dir: bool, b: []const u8) bool {
    if (a_dir != b_dir) return a_dir;
    return switch (std.ascii.orderIgnoreCase(a, b)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.lessThan(u8, a, b),
    };
}

/// The last component of a path; "/" for the root.
pub fn base(path: []const u8) []const u8 {
    const p = std.mem.trimEnd(u8, path, "/");
    if (p.len == 0) return "/";
    return p[if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| i + 1 else 0..];
}

/// The folder a path is in; "/" for the root.
pub fn parent(path: []const u8) []const u8 {
    const p = std.mem.trimEnd(u8, path, "/");
    const i = std.mem.lastIndexOfScalar(u8, p, '/') orelse return "/";
    return if (i == 0) "/" else p[0..i];
}

/// Whether `path` is `dir` or in it, by their names.
pub fn within(path: []const u8, dir: []const u8) bool {
    const d = std.mem.trimEnd(u8, dir, "/");
    return std.mem.startsWith(u8, path, d) and (path.len == d.len or path[d.len] == '/');
}

pub fn join(a: std.mem.Allocator, dir: []const u8, name: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), name });
}
