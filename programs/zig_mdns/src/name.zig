//! Names: escaping for people (RFC 6763 section 4.3), comparison, hashing, and the parts of a
//! service name. The wire form is the DNS server's `Name`.

const std = @import("std");
const dns = @import("dns");

pub const Name = dns.types.Name;
pub const max_name = dns.types.MAX_NAME_LENGTH;
pub const max_label = dns.types.MAX_LABEL_LENGTH;

pub const Error = error{ EmptyLabel, LabelTooLong, NameTooLong, BadEscape };

/// One label by itself.
pub const Label = struct {
    buf: [max_label]u8 = undefined,
    len: u8 = 0,

    pub fn from(bytes: []const u8) Error!Label {
        if (bytes.len == 0) return error.EmptyLabel;
        if (bytes.len > max_label) return error.LabelTooLong;
        var l: Label = .{ .len = @intCast(bytes.len) };
        @memcpy(l.buf[0..bytes.len], bytes);
        return l;
    }

    pub fn slice(l: *const Label) []const u8 {
        return l.buf[0..l.len];
    }
};

/// Labels in front of a name in wire form.
pub fn join(labels: []const []const u8, suffix: []const u8) Error!Name {
    var n: Name = .{};
    var at: usize = 0;
    for (labels) |l| {
        if (l.len == 0) return error.EmptyLabel;
        if (l.len > max_label) return error.LabelTooLong;
        if (at + 1 + l.len + suffix.len > max_name) return error.NameTooLong;
        n.data[at] = @intCast(l.len);
        @memcpy(n.data[at + 1 ..][0..l.len], l);
        at += 1 + l.len;
    }
    if (at + suffix.len > max_name) return error.NameTooLong;
    @memcpy(n.data[at..][0..suffix.len], suffix);
    n.len = @intCast(at + suffix.len);
    return n;
}

/// From text, where `\.`, `\\` and `\DDD` (decimal) stand for one byte of a label. A final dot
/// changes nothing.
pub fn parse(text: []const u8) Error!Name {
    var n: Name = .{};
    var at: usize = 0;
    var rest = text;
    if (rest.len == 0) return error.EmptyLabel;
    while (rest.len != 0) {
        const start = at;
        at += 1;
        while (rest.len != 0 and rest[0] != '.') {
            var byte = rest[0];
            var used: usize = 1;
            if (byte == '\\') {
                if (rest.len < 2) return error.BadEscape;
                byte = rest[1];
                used = 2;
                if (std.ascii.isDigit(byte)) {
                    if (rest.len < 4) return error.BadEscape;
                    byte = std.fmt.parseInt(u8, rest[1..4], 10) catch return error.BadEscape;
                    used = 4;
                }
            }
            if (at - start > max_label) return error.LabelTooLong;
            if (at + 1 >= max_name) return error.NameTooLong;
            n.data[at] = byte;
            at += 1;
            rest = rest[used..];
        }
        if (at == start + 1) {
            if (text.len == 1) { // the root, "."
                at = start;
                break;
            }
            return error.EmptyLabel;
        }
        n.data[start] = @intCast(at - start - 1);
        if (rest.len != 0) rest = rest[1..];
    }
    n.data[at] = 0;
    n.len = @intCast(at + 1);
    return n;
}

/// Labels of a name in wire form, without the root.
pub const Labels = struct {
    wire: []const u8,

    pub fn next(it: *Labels) ?[]const u8 {
        if (it.wire.len == 0 or it.wire[0] == 0) return null;
        const len: usize = it.wire[0];
        if (len + 1 > it.wire.len) return null;
        defer it.wire = it.wire[len + 1 ..];
        return it.wire[1..][0..len];
    }
};

/// Safe to show on a terminal: control characters and invalid UTF-8 are written as `\DDD`.
pub fn print(w: *std.Io.Writer, wire: []const u8) std.Io.Writer.Error!void {
    var it: Labels = .{ .wire = wire };
    var first = true;
    while (it.next()) |l| {
        if (!first) try w.writeByte('.');
        first = false;
        try printText(w, l, ".\\");
    }
    if (first) try w.writeByte('.');
}

/// `special` characters get a backslash in front.
pub fn printText(w: *std.Io.Writer, bytes: []const u8, special: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < bytes.len) {
        const c = bytes[i];
        if (c >= 0x20 and c < 0x7f) {
            if (std.mem.indexOfScalar(u8, special, c) != null) try w.writeByte('\\');
            try w.writeByte(c);
            i += 1;
            continue;
        }
        if (c >= 0x80) if (printable(bytes[i..])) |len| {
            try w.writeAll(bytes[i..][0..len]);
            i += len;
            continue;
        };
        try w.print("\\{d:0>3}", .{c});
        i += 1;
    }
}

/// The length of the character at the start, if a terminal will simply draw it.
fn printable(bytes: []const u8) ?usize {
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (len > bytes.len) return null;
    const c = std.unicode.utf8Decode(bytes[0..len]) catch return null;
    return switch (c) {
        // C1 controls; characters that reorder, hide or break a line.
        0...0x9f, 0x061c, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff, 0xfff0...0xfffb, 0xe0000...0xe0fff => null,
        else => len,
    };
}

/// Only a to z match A to Z (RFC 6762 section 16). Length bytes are below 'A' and are unchanged.
pub fn eql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Equal for equal names. The seed keeps others from choosing names that collide.
pub fn hash(seed: u64, wire: []const u8) u32 {
    var low: [max_name]u8 = undefined;
    const bytes = wire[0..@min(wire.len, low.len)];
    return @truncate(std.hash.Wyhash.hash(seed, std.ascii.lowerString(&low, bytes)));
}

pub const local = "\x05local\x00";

/// `_http._tcp` and the like, as two labels (RFC 6763 section 7, RFC 6335 section 5.1).
pub const ServiceType = struct {
    service: Label,
    proto: Label,

    pub const TypeError = error{BadServiceType};

    pub fn parse(text: []const u8) TypeError!ServiceType {
        const dot = std.mem.indexOfScalar(u8, text, '.') orelse return error.BadServiceType;
        const service, const proto = .{ text[0..dot], text[dot + 1 ..] };
        if (service.len < 2 or service.len > 16 or service[0] != '_') return error.BadServiceType;
        if (!std.ascii.eqlIgnoreCase(proto, "_tcp") and !std.ascii.eqlIgnoreCase(proto, "_udp")) return error.BadServiceType;
        var letters = false;
        for (service[1..]) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-') return error.BadServiceType;
            letters = letters or std.ascii.isAlphabetic(c);
        }
        if (!letters or service[1] == '-' or service[service.len - 1] == '-' or
            std.mem.indexOf(u8, service, "--") != null) return error.BadServiceType;
        return .{ .service = Label.from(service) catch return error.BadServiceType, .proto = Label.from(proto) catch return error.BadServiceType };
    }

    /// `_http._tcp.local`
    pub fn name(t: *const ServiceType) Error!Name {
        return join(&.{ t.service.slice(), t.proto.slice() }, local);
    }

    pub fn instance(t: *const ServiceType, label: []const u8) Error!Name {
        return join(&.{ label, t.service.slice(), t.proto.slice() }, local);
    }

    pub fn subtype(t: *const ServiceType, label: []const u8) Error!Name {
        return join(&.{ label, "_sub", t.service.slice(), t.proto.slice() }, local);
    }

    pub fn eql(a: *const ServiceType, b: *const ServiceType) bool {
        return std.ascii.eqlIgnoreCase(a.service.slice(), b.service.slice()) and
            std.ascii.eqlIgnoreCase(a.proto.slice(), b.proto.slice());
    }
};

/// The name under which every service type is listed (RFC 6763 section 9).
pub const service_types = "\x09_services\x07_dns-sd\x04_udp" ++ local;
