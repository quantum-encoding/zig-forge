//! Parses what arrives on /dev/log: RFC 5424 messages, and the older form RFC 3164 describes and
//! glibc's syslog(3) sends. Nothing is copied; every slice points into the datagram. A datagram
//! that fits neither is still a message: all of it, as it came.
const std = @import("std");
const entry = @import("entry.zig");
const time = @import("time.zig");

pub const Priority = struct { facility: entry.Facility, severity: entry.Severity };

/// RFC 3164 §4.3.3: a message without a usable PRI gets 13, user.notice.
pub const default_priority: Priority = .{ .facility = .user, .severity = .notice };

pub const Message = struct {
    form: enum { rfc5424, bsd },
    priority: Priority = default_priority,
    has_priority: bool = false,
    /// As written by the sender; the older form has neither year nor zone.
    timestamp: ?[]const u8 = null,
    hostname: ?[]const u8 = null,
    tag: ?[]const u8 = null,
    procid: ?[]const u8 = null,
    msgid: ?[]const u8 = null,
    /// Checked STRUCTURED-DATA, for `SdIterator`; empty when there is none.
    structured: []const u8 = "",
    text: []const u8,
};

/// `<N>` with N from 0 to 191 and no leading zero; returns the bytes used.
pub fn parsePriority(s: []const u8) ?struct { priority: Priority, len: usize } {
    if (s.len < 3 or s[0] != '<') return null;
    var n: u32 = 0;
    var i: usize = 1;
    while (i < s.len and i <= 4 and s[i] != '>') : (i += 1) {
        if (s[i] < '0' or s[i] > '9' or (i == 2 and s[1] == '0')) return null;
        n = n * 10 + (s[i] - '0');
    }
    if (i == 1 or i > 4 or i == s.len or n > 191) return null;
    return .{
        .priority = .{ .facility = @fromBackingInt(@intCast(n >> 3)), .severity = @fromBackingInt(@intCast(n & 7)) },
        .len = i + 1,
    };
}

pub fn parse(datagram: []const u8) Message {
    // glibc's stream mode ends messages with a NUL, and programs add newlines; neither is part
    // of the text.
    const s = std.mem.trimEnd(u8, datagram, "\x00\n");
    if (parsePriority(s)) |p| {
        const rest = s[p.len..];
        if (std.mem.startsWith(u8, rest, "1 ")) if (parse5424(rest[2..])) |found| {
            var m = found;
            m.priority = p.priority;
            m.has_priority = true;
            return m;
        };
        var m = parseBsd(rest);
        m.priority = p.priority;
        m.has_priority = true;
        return m;
    }
    return .{ .form = .bsd, .text = s };
}

fn printable(s: []const u8) bool {
    for (s) |c| if (c < 33 or c > 126) return false;
    return true;
}

/// One header field: 1 to `max` printable bytes and the space after them. NILVALUE is null.
fn header(rest: *[]const u8, max: usize) ?struct { value: ?[]const u8 } {
    const end = std.mem.findScalar(u8, rest.*[0..@min(rest.len, max + 1)], ' ') orelse return null;
    const v = rest.*[0..end];
    if (end == 0 or !printable(v)) return null;
    rest.* = rest.*[end + 1 ..];
    return .{ .value = if (std.mem.eql(u8, v, "-")) null else v };
}

const bom = "\xef\xbb\xbf";

/// After "<PRI>1 ". Null unless everything before MSG follows the grammar.
fn parse5424(s: []const u8) ?Message {
    var rest = s;
    const ts = (header(&rest, 32) orelse return null).value;
    if (ts) |t| _ = time.parse5424(t) catch return null;
    const host = (header(&rest, 255) orelse return null).value;
    const app = (header(&rest, 48) orelse return null).value;
    const proc = (header(&rest, 128) orelse return null).value;
    const id = (header(&rest, 32) orelse return null).value;
    var sd: []const u8 = "";
    if (rest.len > 0 and rest[0] == '-') {
        rest = rest[1..];
    } else {
        const len = structuredLen(rest) orelse return null;
        sd = rest[0..len];
        rest = rest[len..];
    }
    if (rest.len > 0) {
        if (rest[0] != ' ') return null;
        rest = rest[1..];
        if (std.mem.startsWith(u8, rest, bom)) rest = rest[bom.len..];
    }
    return .{
        .form = .rfc5424,
        .timestamp = ts,
        .hostname = host,
        .tag = app,
        .procid = proc,
        .msgid = id,
        .structured = sd,
        .text = rest,
    };
}

fn sdName(s: []const u8) usize {
    for (s, 0..) |c, i| if (c < 33 or c > 126 or c == '=' or c == ']' or c == '"') return i;
    return s.len;
}

/// Length of the SD-ELEMENTs at the start of `s`, at least one; null if they are malformed.
fn structuredLen(s: []const u8) ?usize {
    var i: usize = 0;
    while (i < s.len and s[i] == '[') {
        i += 1;
        const id = sdName(s[i..]);
        if (id == 0 or id > 32) return null;
        i += id;
        while (i < s.len and s[i] == ' ') {
            i += 1;
            const name = sdName(s[i..]);
            if (name == 0 or name > 32) return null;
            i += name;
            if (s.len - i < 2 or s[i] != '=' or s[i + 1] != '"') return null;
            i += 2;
            const len = valueLen(s[i..]) orelse return null;
            i += len + 1;
        }
        if (i == s.len or s[i] != ']') return null;
        i += 1;
    }
    return if (i == 0) null else i;
}

/// Bytes before the closing quote. An unescaped ']' is an error (§6.3.3: it MUST be escaped).
fn valueLen(s: []const u8) ?usize {
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '"' => return i,
        ']' => return null,
        '\\' => if (i + 1 < s.len and isEscapable(s[i + 1])) {
            i += 1;
        },
        else => {},
    };
    return null;
}

fn isEscapable(c: u8) bool {
    return c == '"' or c == '\\' or c == ']';
}

/// Walks STRUCTURED-DATA that `parse` has checked.
pub const SdIterator = struct {
    rest: []const u8,
    id: []const u8 = "",

    pub const Item = struct {
        id: []const u8,
        /// Null for the element itself, which comes before its parameters.
        param: ?struct { name: []const u8, escaped: []const u8 },
    };

    pub fn next(it: *SdIterator) ?Item {
        if (it.rest.len == 0) return null;
        if (it.rest[0] == ']') it.rest = it.rest[1..];
        if (it.rest.len == 0) return null;
        if (it.rest[0] == '[') {
            const n = sdName(it.rest[1..]);
            it.id = it.rest[1..][0..n];
            it.rest = it.rest[1 + n ..];
            return .{ .id = it.id, .param = null };
        }
        const n = sdName(it.rest[1..]);
        const name = it.rest[1..][0..n];
        const value = it.rest[1 + n + 2 ..];
        const len = valueLen(value).?;
        it.rest = value[len + 1 ..];
        return .{ .id = it.id, .param = .{ .name = name, .escaped = value[0..len] } };
    }
};

/// The pieces of a PARAM-VALUE with its escapes undone. A backslash before any other character
/// is an ordinary backslash (§6.3.3).
pub const Unescape = struct {
    rest: []const u8,

    pub fn next(u: *Unescape) ?[]const u8 {
        if (u.rest.len == 0) return null;
        var start: usize = 0;
        if (u.rest.len >= 2 and u.rest[0] == '\\' and isEscapable(u.rest[1])) start = 1;
        var i = start + 1;
        while (i < u.rest.len) : (i += 1) {
            if (u.rest[i] == '\\' and i + 1 < u.rest.len and isEscapable(u.rest[i + 1])) break;
        }
        defer u.rest = u.rest[i..];
        return u.rest[start..i];
    }
};

/// "Mmm dd hh:mm:ss " (RFC 3164 §4.1.2).
fn bsdTimestamp(s: []const u8) ?[]const u8 {
    if (s.len < 16 or s[15] != ' ') return null;
    const months = "JanFebMarAprMayJunJulAugSepOctNovDec";
    const month = for (0..12) |i| {
        if (std.mem.eql(u8, s[0..3], months[i * 3 ..][0..3])) break i;
    } else return null;
    _ = month;
    const pattern = "Mmm dd hh:mm:ss";
    for (pattern[3..], s[3..15]) |p, c| switch (p) {
        ' ', ':' => if (c != p) return null,
        else => if ((c < '0' or c > '9') and !(p == 'd' and c == ' ')) return null,
    };
    if (s[5] == ' ') return null;
    const n = struct {
        fn two(b: []const u8) u8 {
            return (if (b[0] == ' ') 0 else (b[0] - '0') * 10) + (b[1] - '0');
        }
    };
    const day = n.two(s[4..6]);
    if (day < 1 or day > 31 or n.two(s[7..9]) > 23 or n.two(s[10..12]) > 59 or n.two(s[13..15]) > 60) return null;
    return s[0..15];
}

const Tag = struct { tag: []const u8, pid: ?[]const u8, len: usize };

/// "name: ", "name[pid]: " or "name:" at the very end.
fn bsdTag(s: []const u8) ?Tag {
    var i: usize = 0;
    while (i < s.len and i <= entry.max_unit and s[i] > 32 and s[i] < 127 and s[i] != ':' and s[i] != '[') i += 1;
    if (i == 0 or i > entry.max_unit or i == s.len) return null;
    const tag = s[0..i];
    var pid: ?[]const u8 = null;
    if (s[i] == '[') {
        const start = i + 1;
        i = start;
        while (i < s.len and i - start < 32 and s[i] > 32 and s[i] < 127 and s[i] != ']') i += 1;
        if (i == s.len or s[i] != ']' or i == start) return null;
        pid = s[start..i];
        i += 1;
    }
    if (i == s.len or s[i] != ':') return null;
    i += 1;
    if (i < s.len) {
        if (s[i] != ' ') return null;
        i += 1;
    }
    return .{ .tag = tag, .pid = pid, .len = i };
}

/// After the PRI. A local sender leaves the hostname out (glibc always does), a forwarded message
/// has it; the word after the timestamp is a hostname if a tag follows it or if it is an address.
fn parseBsd(s: []const u8) Message {
    var m: Message = .{ .form = .bsd, .text = s };
    const ts = bsdTimestamp(s) orelse {
        // Without a timestamp the whole of it is content (RFC 3164 §4.3.2), but the daemons that
        // send "<PRI>tag: text" are common enough to look for the tag.
        if (bsdTag(s)) |t| {
            m.tag = t.tag;
            m.procid = t.pid;
            m.text = s[t.len..];
        }
        return m;
    };
    m.timestamp = ts;
    var rest = s[16..];
    m.text = rest;
    if (bsdTag(rest) == null) if (std.mem.findScalar(u8, rest[0..@min(rest.len, 256)], ' ')) |sp| {
        const word = rest[0..sp];
        if (sp > 0 and printable(word) and (bsdTag(rest[sp + 1 ..]) != null or isAddress(word))) {
            m.hostname = word;
            rest = rest[sp + 1 ..];
            m.text = rest;
        }
    };
    if (bsdTag(rest)) |t| {
        m.tag = t.tag;
        m.procid = t.pid;
        m.text = rest[t.len..];
    }
    return m;
}

/// The text forms of RFC 1123 §2.1 and RFC 4291 §2.2, without a zone.
fn isAddress(word: []const u8) bool {
    if (isIp4(word)) return true;
    if (std.mem.findScalar(u8, word, ':') == null) return false;
    const gap = std.mem.find(u8, word, "::") orelse return groups(word, true) == 8;
    const before = groups(word[0..gap], false) orelse return false;
    const after = groups(word[gap + 2 ..], true) orelse return false;
    return before + after < 8;
}

/// How many groups of 16 bits; an IPv4 address at the end (if it may be there) is two.
fn groups(s: []const u8, ip4: bool) ?usize {
    if (s.len == 0) return 0;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, s, ':');
    while (it.next()) |g| {
        if (ip4 and it.peek() == null and isIp4(g)) return n + 2;
        if (g.len == 0 or g.len > 4) return null;
        for (g) |c| if (!std.ascii.isHex(c)) return null;
        n += 1;
    }
    return n;
}

fn isIp4(s: []const u8) bool {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |part| : (n += 1) {
        if (part.len == 0 or part.len > 3 or (part.len > 1 and part[0] == '0')) return false;
        for (part) |c| if (!std.ascii.isDigit(c)) return false;
        if ((std.fmt.parseInt(u16, part, 10) catch return false) > 255) return false;
    }
    return n == 4;
}
