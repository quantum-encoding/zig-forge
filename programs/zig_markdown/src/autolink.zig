//! Links that are written without any mark (GFM's extended autolinks).

const std = @import("std");
const chars = @import("chars.zig");
const Document = @import("Document.zig");
const Autolink = @This();

pub const Match = struct { start: usize, end: usize, prefix: Document.Prefix = .none };

/// What may be read: `text[from..]`. Set both, and `domain` to null, for another piece.
text: []const u8,
from: usize = 0,
/// The last run of host characters. Every address in it has the same end.
domain: ?struct { start: usize, end: usize, last_dot: ?usize, dot_before: ?usize, underscore: ?usize } = null,

fn hostChar(s: []const u8, i: usize) u3 {
    if (i >= s.len) return 0;
    const c = s[i];
    if (c < 0x80) return @intFromBool(std.ascii.isAlphanumeric(c));
    const d = chars.decode(s[i..]);
    return if (chars.isUnicodeSpace(d.c) or chars.isUnicodePunctuation(d.c) and d.c < 0x2100) 0 else d.len;
}

/// Whether the host that starts at `at` is valid: no underscore in its last two parts.
fn hostAt(a: *Autolink, at: usize) ?usize {
    const s = a.text;
    if (a.domain == null or at < a.domain.?.start or at >= a.domain.?.end) {
        a.domain = .{ .start = at, .end = at, .last_dot = null, .dot_before = null, .underscore = null };
        const d = &a.domain.?;
        while (d.end < s.len) switch (s[d.end]) {
            '.' => {
                if (d.end > at and s[d.end - 1] == '_') d.underscore = d.end - 1;
                d.dot_before = d.last_dot;
                d.last_dot = d.end;
                d.end += 1;
            },
            '_' => d.end += 1,
            else => |c| {
                const n = if (c == '-') 1 else hostChar(s, d.end);
                if (n == 0) break;
                // Underscores at the end are not of the host but of emphasis.
                if (d.end > at and s[d.end - 1] == '_') d.underscore = d.end - 1;
                d.end += n;
            },
        };
    }
    const d = a.domain.?;
    var parts = at;
    if (d.dot_before) |dot| parts = @max(parts, dot);
    if (d.underscore) |u| if (u >= parts) return null;
    return d.end;
}

/// Where a link that is `text[start..]` and has no spaces ends.
fn linkEnd(a: *Autolink, start: usize, from: usize, brackets: bool) usize {
    const s = a.text;
    var end = from;
    var open: usize = 0;
    var close: usize = 0;
    while (end < s.len and !chars.isSpace(s[end]) and s[end] != '<') : (end += 1) {
        if (brackets and s[end] == ']') break;
        if (s[end] == '(') open += 1;
        if (s[end] == ')') close += 1;
    }
    while (end > start) switch (s[end - 1]) {
        '?', '!', '.', ',', ':', '*', '_', '~', '\'', '"' => end -= 1,
        ')' => {
            if (close <= open) break;
            close -= 1;
            end -= 1;
        },
        ';' => {
            // Something like a character reference is not part of the link.
            var i = end - 1;
            while (i > start and std.ascii.isAlphanumeric(s[i - 1])) i -= 1;
            end = if (i > start and i < end - 1 and s[i - 1] == '&') i - 1 else end - 1;
        },
        else => break,
    };
    return end;
}

/// An address that starts with the "www." at `at`. With `brackets`, it ends before a ']'.
pub fn www(a: *Autolink, at: usize, brackets: bool) ?Match {
    const s = a.text;
    if (!std.mem.startsWith(u8, s[at..], "www.") or hostChar(s, at + 4) == 0 and !std.mem.startsWith(u8, s[at + 4 ..], "_")) return null;
    if (at > 0 and !chars.isSpace(s[at - 1]) and std.mem.indexOfScalar(u8, "*_~(", s[at - 1]) == null) return null;
    const host = a.hostAt(at) orelse return null;
    return .{ .start = at, .end = a.linkEnd(at, host, brackets), .prefix = .http };
}

/// An address whose scheme ends with the ':' at `colon`.
pub fn url(a: *Autolink, colon: usize, brackets: bool) ?Match {
    const s = a.text;
    if (!std.mem.startsWith(u8, s[colon..], "://") or hostChar(s, colon + 3) == 0) return null;
    for ([_][]const u8{ "http", "https", "ftp" }) |scheme| {
        if (colon < a.from + scheme.len) continue;
        const start = colon - scheme.len;
        if (!std.ascii.eqlIgnoreCase(scheme, s[start..colon])) continue;
        if (start > 0 and std.ascii.isAlphabetic(s[start - 1])) continue;
        const host = a.hostAt(colon + 3) orelse return null;
        return .{ .start = start, .end = a.linkEnd(start, host, brackets) };
    }
    return null;
}

/// A mail address with the '@' at `at`, and `mailto:` or `xmpp:` if that is before it.
pub fn email(a: *Autolink, at: usize) ?Match {
    const s = a.text;
    var start = at;
    while (start > a.from and (std.ascii.isAlphanumeric(s[start - 1]) or std.mem.indexOfScalar(u8, ".+-_", s[start - 1]) != null)) start -= 1;
    if (start == at) return null;
    var end = at + 1;
    var dots: usize = 0;
    while (end < s.len) : (end += 1) switch (s[end]) {
        '.' => {
            if (end + 1 == s.len or !std.ascii.isAlphanumeric(s[end + 1])) break;
            dots += 1;
        },
        '-', '_' => {},
        else => |c| if (!std.ascii.isAlphanumeric(c)) break,
    };
    if (dots == 0 or !std.ascii.isAlphanumeric(s[end - 1]) or s[at + 1] == '.') return null;
    if (end < s.len and s[end] == '@') return null;
    for ([_][]const u8{ "mailto:", "xmpp:" }) |scheme| {
        if (start < a.from + scheme.len or !std.mem.endsWith(u8, s[0..start], scheme)) continue;
        const first = start - scheme.len;
        if (first > 0 and std.ascii.isAlphanumeric(s[first - 1])) continue;
        if (scheme[0] == 'x' and end < s.len and s[end] == '/') {
            var i = end + 1;
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '@' or s[i] == '.')) i += 1;
            while (!std.ascii.isAlphanumeric(s[i - 1]) and i > end + 1) i -= 1;
            if (i > end + 1) end = i;
        }
        return .{ .start = first, .end = end };
    }
    return .{ .start = start, .end = end, .prefix = .mailto };
}
