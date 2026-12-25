//! Multicast DNS messages (RFC 6762 section 18). Reading: the whole structure is checked once,
//! then questions and records are walked without allocation. Writing: into a caller's buffer,
//! with name compression, whole records or nothing.

const std = @import("std");
const dns = @import("dns");
const name = @import("name.zig");
const Name = name.Name;

pub const Type = dns.types.RecordType;
pub const Header = dns.types.Header;
pub const class_in: u16 = 1;
pub const class_any: u16 = 255;
/// Cache-flush in a record, unicast-response in a question.
pub const top_bit: u16 = 0x8000;
/// 9000 bytes with the IPv4 and UDP headers (RFC 6762 section 17).
pub const max_message = 8972;

pub const Section = enum(u2) { answer, authority, additional };

pub const Question = struct {
    name: Name,
    type: Type,
    class: u16,
    /// The querier would like a unicast answer ("QU").
    unicast: bool,
};

/// Names are in wire form, also inside `rdata`, where nothing is compressed.
pub const Record = struct {
    name: []const u8,
    type: Type,
    class: u16 = class_in,
    /// The cache-flush bit: a member of a set that has one owner.
    flush: bool = false,
    /// Seconds.
    ttl: u32,
    rdata: []const u8,
};

/// Where names sit in the data of the types that may use compression (section 18.14):
/// bytes in front, names, bytes behind; null means any number.
const Shape = struct { before: usize, names: usize, after: ?usize = 0 };

fn shape(t: Type) ?Shape {
    return switch (t) {
        .NS, .CNAME, .PTR, .DNAME => .{ .before = 0, .names = 1 },
        .MX, .AFSDB, .RT, .KX => .{ .before = 2, .names = 1 },
        .RP => .{ .before = 0, .names = 2 },
        .PX => .{ .before = 2, .names = 2 },
        .SRV => .{ .before = 6, .names = 1 },
        .SOA => .{ .before = 0, .names = 2, .after = 20 },
        .NSEC => .{ .before = 0, .names = 1, .after = null },
        else => null,
    };
}

/// Holds what a record's slices point to when they cannot point into the message.
pub const Scratch = struct {
    name: Name = .{},
    rdata: [2 * name.max_name + 34]u8 = undefined,
};

pub const Message = struct {
    bytes: []const u8,
    header: Header,
    records_at: usize,

    pub const Error = error{ TooLong, Malformed };

    pub fn parse(bytes: []const u8) Error!Message {
        if (bytes.len > max_message) return error.TooLong;
        var p = dns.Parser.init(bytes);
        const h = p.parseHeader() catch return error.Malformed;
        for (0..h.qd_count) |_| _ = p.parseQuestion() catch return error.Malformed;
        const m: Message = .{ .bytes = bytes, .header = h, .records_at = p.pos };
        for (0..m.recordCount()) |_| _ = head(&p) catch return error.Malformed;
        return m;
    }

    fn recordCount(m: *const Message) usize {
        return @as(usize, m.header.an_count) + m.header.ns_count + m.header.ar_count;
    }

    pub fn questions(m: *const Message) Questions {
        var p = dns.Parser.init(m.bytes);
        p.pos = 12;
        return .{ .parser = p, .left = m.header.qd_count };
    }

    pub fn records(m: *const Message) Records {
        var p = dns.Parser.init(m.bytes);
        p.pos = m.records_at;
        return .{ .parser = p, .header = m.header };
    }
};

const Head = struct { name: Name, type: Type, class: u16, ttl: u32, data: usize, end: usize };

fn head(p: *dns.Parser) error{Malformed}!Head {
    const n = p.parseName() catch return error.Malformed;
    if (p.remaining() < 10) return error.Malformed;
    const fixed = p.data[p.pos..][0..10];
    const start = p.pos + 10;
    const end = start + std.mem.readInt(u16, fixed[8..10], .big);
    if (end > p.data.len) return error.Malformed;
    p.pos = end;
    return .{
        .name = n,
        .type = @fromBackingInt(@intCast(std.mem.readInt(u16, fixed[0..2], .big))),
        .class = std.mem.readInt(u16, fixed[2..4], .big),
        .ttl = std.mem.readInt(u32, fixed[4..8], .big),
        .data = start,
        .end = end,
    };
}

pub const Questions = struct {
    parser: dns.Parser,
    left: usize,

    pub fn next(it: *Questions) ?Question {
        if (it.left == 0) return null;
        it.left -= 1;
        const q = it.parser.parseQuestion() catch return null;
        const class = @backingInt(q.qclass);
        return .{ .name = q.name, .type = q.qtype, .class = class & ~top_bit, .unicast = class & top_bit != 0 };
    }
};

pub const Records = struct {
    parser: dns.Parser,
    header: Header,
    at: usize = 0,

    pub const Item = struct { section: Section, record: Record };

    /// Records whose data does not fit their type are left out. The slices are good until
    /// `scratch` is used again.
    pub fn next(it: *Records, scratch: *Scratch) ?Item {
        const answers: usize = it.header.an_count;
        const authority = answers + it.header.ns_count;
        const total = authority + it.header.ar_count;
        while (it.at < total) {
            const h = head(&it.parser) catch return null;
            const section: Section = if (it.at < answers) .answer else if (it.at < authority) .authority else .additional;
            it.at += 1;
            const rdata = expand(it.parser.data, h, &scratch.rdata) orelse continue;
            scratch.name = h.name;
            // The class of these is not one (RFC 6762 section 10.2).
            const pseudo = isPseudo(h.type);
            return .{ .section = section, .record = .{
                .name = scratch.name.wireFormat(),
                .type = h.type,
                .class = if (pseudo) h.class else h.class & ~top_bit,
                .flush = !pseudo and h.class & top_bit != 0,
                .ttl = h.ttl,
                .rdata = rdata,
            } };
        }
        return null;
    }
};

/// Records about the message or the transaction, never data.
pub fn isPseudo(t: Type) bool {
    return switch (t) {
        .OPT, .TSIG, .TKEY, .SIG => true,
        else => @backingInt(t) == 0 or (@backingInt(t) >= 251 and @backingInt(t) <= 255),
    };
}

fn expand(message: []const u8, h: Head, out: []u8) ?[]const u8 {
    const raw = message[h.data..h.end];
    switch (h.type) {
        .A => if (raw.len != 4) return null,
        .AAAA => if (raw.len != 16) return null,
        else => {},
    }
    const s = shape(h.type) orelse return raw;
    if (raw.len < s.before) return null;
    @memcpy(out[0..s.before], raw[0..s.before]);
    var len = s.before;
    // Cut off at the end of the data, so that no name can run past it.
    var p = dns.Parser.init(message[0..h.end]);
    p.pos = h.data + s.before;
    for (0..s.names) |_| {
        const n = p.parseName() catch return null;
        @memcpy(out[len..][0..n.len], n.wireFormat());
        len += n.len;
    }
    const after = message[p.pos..h.end];
    if (s.after) |want| if (after.len != want) return null;
    if (len + after.len > out.len) return null;
    @memcpy(out[len..][0..after.len], after);
    return out[0 .. len + after.len];
}

/// Equal data, where names in it are equal in any case.
pub fn sameData(t: Type, a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    const s = shape(t) orelse return std.mem.eql(u8, a, b);
    if (a.len < s.before) return false;
    var rest = a[s.before..];
    for (0..s.names) |_| {
        var it: name.Labels = .{ .wire = rest };
        while (it.next()) |_| {}
        rest = it.wire[@min(1, it.wire.len)..];
    }
    const tail = a.len - rest.len;
    return std.mem.eql(u8, a[0..s.before], b[0..s.before]) and
        name.eql(a[s.before..tail], b[s.before..tail]) and std.mem.eql(u8, a[tail..], b[tail..]);
}

/// Which types an NSEC record's data says exist (RFC 6762 section 6.1). Null when it is not in
/// the restricted form.
pub fn nsecHas(rdata: []const u8, t: Type) ?bool {
    var it: name.Labels = .{ .wire = rdata };
    while (it.next()) |_| {}
    if (it.wire.len < 3 or it.wire[0] != 0) return null;
    const block = it.wire[1..];
    if (block[0] != 0 or block[1] == 0 or block[1] > 32 or block.len != 2 + @as(usize, block[1])) return null;
    const n = @backingInt(t);
    if (n > 255) return null;
    const byte = n / 8;
    if (byte >= block[1]) return false;
    return block[2 + byte] & (@as(u8, 0x80) >> @intCast(n % 8)) != 0;
}

pub const Srv = struct {
    priority: u16,
    weight: u16,
    port: u16,
    /// Wire form.
    target: []const u8,

    pub fn parse(rdata: []const u8) ?Srv {
        if (rdata.len < 7) return null;
        return .{
            .priority = std.mem.readInt(u16, rdata[0..2], .big),
            .weight = std.mem.readInt(u16, rdata[2..4], .big),
            .port = std.mem.readInt(u16, rdata[4..6], .big),
            .target = rdata[6..],
        };
    }
};

pub const Writer = struct {
    buf: []u8,
    len: usize = 12,
    /// Questions, answers, authority, additional.
    counts: [4]u16 = @splat(0),
    /// Where names were written that later ones can point to.
    offsets: [96]u16 = undefined,
    offset_count: usize = 0,
    /// Off for legacy answers, whose readers may not expect it (RFC 6762 section 18.14).
    compress_srv: bool = true,

    /// `buf` holds at least a header.
    pub fn init(buf: []u8) Writer {
        std.debug.assert(buf.len >= 12);
        return .{ .buf = buf };
    }

    pub fn isEmpty(w: *const Writer) bool {
        return w.len == 12;
    }

    /// Questions come before all records, and the sections in their order.
    pub fn question(w: *Writer, n: []const u8, t: Type, unicast: bool) error{Full}!void {
        std.debug.assert(w.counts[1] == 0 and w.counts[2] == 0 and w.counts[3] == 0);
        const mark = w.*;
        errdefer w.reset(mark);
        try w.putName(n, true);
        try w.putInt(u16, @backingInt(t));
        try w.putInt(u16, class_in | if (unicast) top_bit else 0);
        w.counts[0] += 1;
    }

    pub fn record(w: *Writer, section: Section, r: Record) error{Full}!void {
        const index = 1 + @as(usize, @backingInt(section));
        for (w.counts[index + 1 ..]) |c| std.debug.assert(c == 0);
        const mark = w.*;
        errdefer w.reset(mark);
        try w.putName(r.name, true);
        try w.putInt(u16, @backingInt(r.type));
        try w.putInt(u16, r.class | if (r.flush) top_bit else 0);
        try w.putInt(u32, r.ttl);
        const length_at = w.len;
        try w.putInt(u16, 0);
        if (shape(r.type)) |s| {
            const compress = r.type != .SRV or w.compress_srv;
            try w.put(r.rdata[0..s.before]);
            var rest = r.rdata[s.before..];
            for (0..s.names) |_| {
                var it: name.Labels = .{ .wire = rest };
                while (it.next()) |_| {}
                const n = rest.len - it.wire.len + 1;
                try w.putName(rest[0..n], compress);
                rest = rest[n..];
            }
            try w.put(rest);
        } else try w.put(r.rdata);
        std.mem.writeInt(u16, w.buf[length_at..][0..2], @intCast(w.len - length_at - 2), .big);
        w.counts[index] += 1;
    }

    pub const Flags = struct { id: u16 = 0, response: bool = false, truncated: bool = false };

    pub fn finish(w: *Writer, flags: Flags) []u8 {
        std.mem.writeInt(u16, w.buf[0..2], flags.id, .big);
        // A response is always authoritative (section 18.4).
        const bits: u16 = (if (flags.response) @as(u16, 0x8400) else 0) | if (flags.truncated) @as(u16, 0x0200) else 0;
        std.mem.writeInt(u16, w.buf[2..4], bits, .big);
        for (w.counts, 0..) |c, i| std.mem.writeInt(u16, w.buf[4 + 2 * i ..][0..2], c, .big);
        return w.buf[0..w.len];
    }

    fn reset(w: *Writer, mark: Writer) void {
        w.len = mark.len;
        w.offset_count = mark.offset_count;
    }

    fn put(w: *Writer, bytes: []const u8) error{Full}!void {
        if (bytes.len > w.buf.len - w.len) return error.Full;
        @memcpy(w.buf[w.len..][0..bytes.len], bytes);
        w.len += bytes.len;
    }

    fn putInt(w: *Writer, comptime T: type, v: T) error{Full}!void {
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, v, .big);
        try w.put(&bytes);
    }

    fn putName(w: *Writer, wire: []const u8, compress: bool) error{Full}!void {
        var rest = wire;
        while (rest[0] != 0) {
            if (compress) for (w.offsets[0..w.offset_count]) |o| {
                if (w.isAt(o, rest)) return w.putInt(u16, 0xc000 | o);
            };
            const at = w.len;
            const label = rest[0 .. 1 + @as(usize, rest[0])];
            try w.put(label);
            if (at < 0x4000 and w.offset_count < w.offsets.len) {
                w.offsets[w.offset_count] = @intCast(at);
                w.offset_count += 1;
            }
            rest = rest[label.len..];
        }
        try w.put(&.{0});
    }

    /// Whether the name written at `offset` is `wire`, byte for byte: a pointer must not change
    /// how a name is spelled.
    fn isAt(w: *const Writer, offset: u16, wire: []const u8) bool {
        var at: usize = offset;
        var rest = wire;
        while (at < w.len) {
            const len = w.buf[at];
            if (len & 0xc0 == 0xc0) {
                at = @as(usize, len & 0x3f) << 8 | w.buf[at + 1];
                continue;
            }
            const size = 1 + @as(usize, len);
            if (at + size > w.len or !std.mem.eql(u8, w.buf[at..][0..size], rest[0..@min(size, rest.len)])) return false;
            if (len == 0) return true;
            at += size;
            rest = rest[size..];
        }
        return false;
    }
};
