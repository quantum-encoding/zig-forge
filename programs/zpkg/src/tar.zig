//! POSIX ustar (IEEE Std 1003.1, pax), the part packages use: regular files, directories and
//! symbolic links. The writer gives the bytes GNU tar gives for
//! `--format=ustar --numeric-owner --owner=0 --group=0 --mtime=@0 -b1`. The reader refuses all else.

const std = @import("std");
const limits = @import("limits.zig");

pub const block = 512;
pub const Kind = enum { file, dir, link };

pub const Header = struct {
    /// Without the slash that ustar puts behind a directory's name.
    path: []const u8,
    kind: Kind,
    mode: u16,
    size: u64 = 0,
    target: []const u8 = "",
};

pub const Error = error{
    /// Not ustar, or a damaged header.
    BadHeader,
    /// Something ustar allows and packages do not.
    Unsupported,
    UnsafePath,
    TrailingData,
    Truncated,
    ReadFailed,
};

const Field = struct { at: usize, len: usize };
const f_name: Field = .{ .at = 0, .len = 100 };
const f_mode: Field = .{ .at = 100, .len = 8 };
const f_uid: Field = .{ .at = 108, .len = 8 };
const f_gid: Field = .{ .at = 116, .len = 8 };
const f_size: Field = .{ .at = 124, .len = 12 };
const f_mtime: Field = .{ .at = 136, .len = 12 };
const f_sum: Field = .{ .at = 148, .len = 8 };
const f_link: Field = .{ .at = 157, .len = 100 };
/// Major and minor number.
const f_devices: Field = .{ .at = 329, .len = 16 };
const f_prefix: Field = .{ .at = 345, .len = 155 };

fn slice(h: *const [block]u8, f: Field) []const u8 {
    return h[f.at..][0..f.len];
}

/// Whether UTF-8 text has one of U+0080 to U+009F, which terminals take for commands.
pub fn hasC1(s: []const u8) bool {
    for (s, 1..) |c, next| if (c == 0xc2 and next < s.len and s[next] >= 0x80 and s[next] < 0xa0) return true;
    return false;
}

/// Whether UTF-8 text has something that changes how the rest is shown: U+0080 to U+009F, U+061C, U+200E, U+200F,
/// U+2028 to U+202E or U+2066 to U+2069. They break lines or turn the order round.
pub fn hasHidden(s: []const u8) bool {
    if (hasC1(s)) return true;
    for (s, 0..) |c, i| switch (c) {
        0xd8 => if (std.mem.startsWith(u8, s[i..], "\u{61c}")) return true,
        0xe2 => if (s.len - i >= 3) switch (std.mem.readInt(u16, s[i + 1 ..][0..2], .big)) {
            0x808e, 0x808f, 0x80a8...0x80ae, 0x81a6...0x81a9 => return true,
            else => {},
        },
        else => {},
    };
    return false;
}

/// Relative, no empty, "." or ".." part, no byte that a name should not have.
pub fn safePath(path: []const u8) bool {
    if (path.len == 0 or path.len > limits.max_path) return false;
    for (path) |c| if (c < 0x20 or c == 0x7f or c == '\\') return false;
    if (!std.unicode.utf8ValidateSlice(path)) return false;
    if (hasHidden(path)) return false;
    var depth: usize = 0;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or part.len > 200) return false;
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        depth += 1;
    }
    return depth <= limits.max_path_depth;
}

/// Whether a link at `path` to `target` stays below the root all the way. ".." may only stand at the
/// front: behind a name that is itself a link it would climb from wherever that link leads.
pub fn safeLink(path: []const u8, target: []const u8) bool {
    if (target.len == 0 or target.len > limits.max_link or target[0] == '/') return false;
    for (target) |c| if (c < 0x20 or c == 0x7f or c == '\\') return false;
    if (!std.unicode.utf8ValidateSlice(target)) return false;
    if (hasHidden(target)) return false;
    var depth: usize = std.mem.count(u8, path, "/");
    var it = std.mem.splitScalar(u8, target, '/');
    var named = false;
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) {
            if (depth == 0 or named) return false;
            depth -= 1;
        } else named = true;
    }
    return true;
}

/// Where a path too long for the name field is cut, as GNU tar cuts it.
fn split(name: []const u8) ?usize {
    if (name.len <= f_name.len) return 0;
    var i: usize = if (name.len > f_prefix.len + 1) f_prefix.len + 1 else if (name[name.len - 1] == '/') name.len - 1 else name.len;
    i -= 1;
    while (i > 0 and name[i] != '/') i -= 1;
    if (i == 0) return null;
    const rest = name.len - i - 1;
    return if (rest == 0 or rest > f_name.len) null else i;
}

/// Whether ustar has room for this path.
pub fn fits(path: []const u8, dir: bool) bool {
    var buf: [limits.max_path + 1]u8 = undefined;
    if (path.len > limits.max_path) return false;
    @memcpy(buf[0..path.len], path);
    if (dir) buf[path.len] = '/';
    return split(buf[0 .. path.len + @intFromBool(dir)]) != null;
}

pub fn encodeHeader(h: Header) error{UnsafePath}![block]u8 {
    if (!safePath(h.path) or !fits(h.path, h.kind == .dir)) return error.UnsafePath;
    if (h.kind == .link and !safeLink(h.path, h.target)) return error.UnsafePath;
    var out: [block]u8 = @splat(0);
    var buf: [limits.max_path + 1]u8 = undefined;
    @memcpy(buf[0..h.path.len], h.path);
    if (h.kind == .dir) buf[h.path.len] = '/';
    const name = buf[0 .. h.path.len + @intFromBool(h.kind == .dir)];
    const cut = split(name).?;
    if (cut == 0) {
        @memcpy(out[0..name.len], name);
    } else {
        @memcpy(out[f_prefix.at..][0..cut], name[0..cut]);
        @memcpy(out[0 .. name.len - cut - 1], name[cut + 1 ..]);
    }
    octal(&out, f_mode, h.mode);
    octal(&out, f_uid, 0);
    octal(&out, f_gid, 0);
    octal(&out, f_size, h.size);
    octal(&out, f_mtime, 0);
    out[156] = switch (h.kind) {
        .file => '0',
        .link => '2',
        .dir => '5',
    };
    @memcpy(out[f_link.at..][0..h.target.len], h.target);
    @memcpy(out[257..265], "ustar\x0000");
    writeChecksum(&out);
    return out;
}

fn octal(out: *[block]u8, f: Field, value: u64) void {
    var v = value;
    var i = f.len - 1;
    while (i > 0) {
        i -= 1;
        out[f.at + i] = '0' + @as(u8, @intCast(v & 7));
        v >>= 3;
    }
    std.debug.assert(v == 0);
}

/// Six digits, NUL, blank.
pub fn writeChecksum(h: *[block]u8) void {
    octal(h, .{ .at = f_sum.at, .len = 7 }, checksum(h));
    h[f_sum.at + 6] = 0;
    h[f_sum.at + 7] = ' ';
}

fn checksum(h: *const [block]u8) u32 {
    var sum: u32 = 0;
    for (h, 0..) |c, i| sum += if (i >= f_sum.at and i < f_sum.at + f_sum.len) ' ' else c;
    return sum;
}

fn number(field: []const u8) Error!u64 {
    var n: u64 = 0;
    var i: usize = 0;
    while (i < field.len and field[i] >= '0' and field[i] <= '7') : (i += 1) n = n * 8 + (field[i] - '0');
    // Base-256 numbers, signs and leading blanks all end here.
    if (i == 0) return error.BadHeader;
    for (field[i..]) |c| if (c != 0 and c != ' ') return error.BadHeader;
    return n;
}

fn text(field: []const u8) Error![]const u8 {
    const end = std.mem.indexOfScalar(u8, field, 0) orelse field.len;
    // Bytes behind the terminator are a place to hide something.
    for (field[end..]) |c| if (c != 0) return error.BadHeader;
    return field[0..end];
}

pub const Reader = struct {
    in: *std.Io.Reader,
    raw: [block]u8 = undefined,
    path: [limits.max_path + 2]u8 = undefined,
    /// Content of the present member not read yet, and its padding.
    left: u64 = 0,
    padding: usize = 0,

    /// The next member, or null after the end mark, behind which there must be nothing. What is
    /// returned is valid until the next call.
    pub fn next(r: *Reader) Error!?Header {
        std.debug.assert(r.left == 0);
        try r.pad();
        try r.fill(&r.raw);
        const h = &r.raw;
        if (std.mem.allEqual(u8, h, 0)) {
            try r.fill(&r.raw);
            if (!std.mem.allEqual(u8, h, 0)) return error.BadHeader;
            _ = r.in.takeByte() catch |e| return switch (e) {
                error.EndOfStream => null,
                error.ReadFailed => error.ReadFailed,
            };
            return error.TrailingData;
        }
        if (try number(slice(h, f_sum)) != checksum(h)) return error.BadHeader;
        if (!std.mem.eql(u8, h[257..265], "ustar\x0000")) return error.Unsupported;
        for (h[500..]) |c| if (c != 0) return error.BadHeader;
        const kind: Kind = switch (h[156]) {
            '0' => .file,
            '2' => .link,
            '5' => .dir,
            else => return error.Unsupported,
        };
        const name = try text(slice(h, f_name));
        const prefix = try text(slice(h, f_prefix));
        var n: usize = 0;
        if (prefix.len != 0) {
            @memcpy(r.path[0..prefix.len], prefix);
            r.path[prefix.len] = '/';
            n = prefix.len + 1;
        }
        @memcpy(r.path[n..][0..name.len], name);
        n += name.len;
        if (kind == .dir) {
            if (n == 0 or r.path[n - 1] != '/') return error.BadHeader;
            n -= 1;
        }
        const path = r.path[0..n];
        if (!safePath(path)) return error.UnsafePath;
        const target = try text(slice(h, f_link));
        if (kind == .link) {
            if (!safeLink(path, target)) return error.UnsafePath;
        } else if (target.len != 0) return error.BadHeader;
        for ([_]Field{ f_uid, f_gid, f_mtime }) |f| _ = try number(slice(h, f));
        const mode = try number(slice(h, f_mode));
        if (mode > 0o777) return error.Unsupported;
        const size = try number(slice(h, f_size));
        if (kind != .file and size != 0) return error.BadHeader;
        if (size > limits.max_package) return error.Unsupported;
        // GNU tar and CPython leave these blank for everything but devices.
        if (!std.mem.allEqual(u8, slice(h, f_devices), 0)) return error.BadHeader;
        r.left = size;
        r.padding = @intCast((block - size % block) % block);
        return .{ .path = path, .kind = kind, .mode = @intCast(mode), .size = size, .target = target };
    }

    /// Up to `buf.len` bytes of the member's content; 0 at its end.
    pub fn read(r: *Reader, buf: []u8) Error!usize {
        const n: usize = @intCast(@min(buf.len, r.left));
        try r.fill(buf[0..n]);
        r.left -= n;
        return n;
    }

    fn pad(r: *Reader) Error!void {
        var buf: [block]u8 = undefined;
        try r.fill(buf[0..r.padding]);
        if (!std.mem.allEqual(u8, buf[0..r.padding], 0)) return error.BadHeader;
        r.padding = 0;
    }

    fn fill(r: *Reader, buf: []u8) Error!void {
        r.in.readSliceAll(buf) catch |e| return switch (e) {
            error.EndOfStream => error.Truncated,
            error.ReadFailed => error.ReadFailed,
        };
    }
};
