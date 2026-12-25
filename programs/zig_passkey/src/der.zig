//! A bounded reader for DER (X.690): definite, minimal lengths. Tag numbers up to 16383,
//! because Android's key description has context tags in the hundreds.

const std = @import("std");

pub const Error = error{BadDer};

pub const boolean = universal(1);
pub const integer = universal(2);
pub const bit_string = universal(3);
pub const octet_string = universal(4);
pub const oid = universal(6);
pub const enumerated = universal(10);
pub const sequence: Tag = .{ .first = 0x30, .number = 16 };
pub const set: Tag = .{ .first = 0x31, .number = 17 };

pub const Tag = struct {
    /// Class and form, with the number's place filled as in the first octet.
    first: u8,
    number: u16,

    pub fn eql(a: Tag, b: Tag) bool {
        return a.first == b.first and a.number == b.number;
    }
};

fn universal(number: u5) Tag {
    return .{ .first = number, .number = number };
}

/// [n], constructed: how an EXPLICIT tag is written.
pub fn context(number: u16) Tag {
    return .{ .first = 0xa0 | @as(u8, @intCast(@min(number, 31))), .number = number };
}

pub const Element = struct {
    tag: Tag,
    /// The contents.
    body: []const u8,
    /// Tag, length and contents.
    raw: []const u8,
};

/// Reads elements off the front of `rest`.
pub const Reader = struct {
    rest: []const u8,

    pub fn done(r: *const Reader) bool {
        return r.rest.len == 0;
    }

    pub fn any(r: *Reader) Error!Element {
        const b = r.rest;
        if (b.len < 2) return error.BadDer;
        var at: usize = 1;
        var number: u16 = b[0] & 0x1f;
        if (number == 0x1f) {
            // One or two octets of seven bits, not starting with zero, and only from 31 up.
            const low = b[1] & 0x7f;
            if (b[1] & 0x80 == 0) {
                number = low;
                at = 2;
                if (number < 31) return error.BadDer;
            } else {
                if (low == 0 or b.len < 3 or b[2] & 0x80 != 0) return error.BadDer;
                number = @as(u16, low) << 7 | b[2];
                at = 3;
            }
        }
        if (b.len <= at) return error.BadDer;
        var len: usize = b[at];
        at += 1;
        if (len >= 0x80) {
            const n = len & 0x7f;
            if (n == 0 or n > 4 or b.len - at < n) return error.BadDer;
            len = 0;
            for (b[at..][0..n]) |c| len = len << 8 | c;
            if (b[at] == 0 or len < 0x80) return error.BadDer;
            at += n;
        }
        if (len > b.len - at) return error.BadDer;
        r.rest = b[at + len ..];
        return .{ .tag = .{ .first = b[0], .number = number }, .body = b[at..][0..len], .raw = b[0 .. at + len] };
    }

    pub fn expect(r: *Reader, t: Tag) Error![]const u8 {
        const e = try r.any();
        return if (e.tag.eql(t)) e.body else error.BadDer;
    }

    pub fn enter(r: *Reader, t: Tag) Error!Reader {
        return .{ .rest = try r.expect(t) };
    }

    /// The element, if the next one has this tag.
    pub fn optional(r: *Reader, t: Tag) Error!?[]const u8 {
        if (r.done()) return null;
        var copy = r.*;
        const e = try copy.any();
        if (!e.tag.eql(t)) return null;
        r.* = copy;
        return e.body;
    }

    pub fn finish(r: *const Reader) Error!void {
        if (!r.done()) return error.BadDer;
    }
};

/// A small non-negative INTEGER or ENUMERATED, from its contents.
pub fn small(body: []const u8) Error!u32 {
    if (body.len == 0 or body.len > 4 or body[0] & 0x80 != 0) return error.BadDer;
    if (body.len > 1 and body[0] == 0 and body[1] & 0x80 == 0) return error.BadDer;
    return std.mem.readVarInt(u32, body, .big);
}
