//! Zones: the text of RFC 1035 master files in, and who answers for a name out.
//!
//! A file is taken whole or refused, with the line in `ZoneParser.line`: a record left out in
//! silence would be answered with "no such name". `$INCLUDE`, `$GENERATE` and record types
//! that are not in `RecordType.fromText` are refused; RFC 3597's `TYPE123 \# 2 abcd` works
//! for any type but DNAME.

const std = @import("std");
const types = @import("../protocol/types.zig");

const Name = types.Name;
const RecordType = types.RecordType;
const Class = types.Class;
const ResourceRecord = types.ResourceRecord;
const SOARecord = types.SOARecord;

/// The largest file that is read.
pub const max_file = 256 << 20;

pub const ZoneRecord = struct {
    name: Name,
    rtype: RecordType,
    class: Class = .IN,
    ttl: u32,
    rdata: [types.RDATA_BUFFER_SIZE]u8 = undefined,
    rdlength: u16 = 0,

    pub fn data(self: *const ZoneRecord) []const u8 {
        return self.rdata[0..self.rdlength];
    }

    pub fn toResourceRecord(self: *const ZoneRecord) ResourceRecord {
        var rr = ResourceRecord{
            .name = self.name,
            .rtype = self.rtype,
            .class = self.class,
            .ttl = self.ttl,
            .rdlength = self.rdlength,
        };
        @memcpy(rr.rdata[0..self.rdlength], self.data());
        return rr;
    }
};

const NameContext = struct {
    pub fn hash(_: NameContext, name: Name) u64 {
        var lower: [types.MAX_NAME_LENGTH]u8 = undefined;
        return std.hash.Wyhash.hash(0, std.ascii.lowerString(&lower, name.wireFormat()));
    }
    pub fn eql(_: NameContext, a: Name, b: Name) bool {
        return a.eql(&b);
    }
};

/// Records of one name, as positions in `Zone.records`. Empty for a name that only has names
/// below it, which exists too (RFC 8020).
pub const Node = []const u32;

pub const Zone = struct {
    allocator: std.mem.Allocator,
    origin: Name,
    soa: ?SOARecord = null,
    /// To be added to with `addRecord`, which keeps `index`.
    records: std.ArrayListUnmanaged(ZoneRecord) = .empty,
    index: std.HashMapUnmanaged(Name, std.ArrayListUnmanaged(u32), NameContext, 80) = .empty,

    pub fn init(allocator: std.mem.Allocator, origin: Name) Zone {
        return .{ .allocator = allocator, .origin = origin };
    }

    pub fn deinit(self: *Zone) void {
        var it = self.index.valueIterator();
        while (it.next()) |list| list.deinit(self.allocator);
        self.index.deinit(self.allocator);
        self.records.deinit(self.allocator);
    }

    pub fn addRecord(self: *Zone, record: ZoneRecord) !void {
        if (record.class != .IN) return error.UnsupportedClass;
        if (!record.name.isSubdomainOf(&self.origin)) return error.OutOfZone;
        const apex = record.name.len == self.origin.len;
        var soa: ?SOARecord = null;
        if (record.rtype == .SOA) {
            if (!apex) return error.SoaNotAtOrigin;
            if (self.soa != null) return error.SecondSoa;
            soa = SOARecord.fromRdata(record.data()) orelse return error.InvalidRdata;
        }
        // Neither has a meaning there that servers agree on (RFC 4592 section 4.2).
        if (record.rtype == .NS and record.name.data[0] == 1 and record.name.data[1] == '*') return error.WildcardNs;

        var ttl = record.ttl;
        if (self.index.get(record.name)) |node| for (node.items) |i| {
            const other = &self.records.items[i];
            if (other.rtype == record.rtype) {
                if (std.mem.eql(u8, other.data(), record.data())) return;
                if (record.rtype == .CNAME) return error.SecondCname;
                ttl = other.ttl; // one for the whole set, RFC 2181 section 5.2
            } else if ((other.rtype == .CNAME and !besideCname(record.rtype)) or
                (record.rtype == .CNAME and !besideCname(other.rtype))) return error.CnameAndOther;
        };

        const at: u32 = @intCast(self.records.items.len);
        try self.records.append(self.allocator, record);
        errdefer self.records.items.len -= 1;
        self.records.items[at].ttl = ttl;
        var name = record.name;
        while (true) {
            const node = try self.index.getOrPut(self.allocator, name);
            if (!node.found_existing) node.value_ptr.* = .empty;
            if (name.len <= self.origin.len) break;
            name = name.parent();
        }
        try self.index.getPtr(record.name).?.append(self.allocator, at);
        if (soa) |s| self.soa = s;
    }

    fn besideCname(t: RecordType) bool {
        return t == .RRSIG or t == .NSEC or t == .KEY;
    }

    pub fn has(self: *const Zone, node: Node, rtype: RecordType) bool {
        for (node) |i| if (self.records.items[i].rtype == rtype) return true;
        return false;
    }

    pub const Found = union(enum) {
        /// Another zone's from this name down; these are its name servers.
        cut: Name,
        node: Node,
        /// No such name, but a wildcard that stands for it.
        wildcard: Node,
        missing,
    };

    /// RFC 1034 section 4.3.2 with RFC 4592. `name` is in the zone. `above_cut` asks for what
    /// the parent itself has at a cut, which is DS.
    pub fn find(self: *const Zone, name: *const Name, above_cut: bool) Found {
        var closest: ?Name = null;
        var exact: ?Node = null;
        var cut: ?Name = null;
        var at = name.*;
        while (true) {
            if (self.index.get(at)) |node| {
                if (closest == null) closest = at;
                const whole = at.len == name.len;
                if (whole) exact = node.items;
                if (at.len > self.origin.len and self.has(node.items, .NS) and !(whole and above_cut)) cut = at;
            }
            if (at.len <= self.origin.len) break;
            at = at.parent();
        }
        if (cut) |c| return .{ .cut = c };
        if (exact) |node| return .{ .node = node };
        const encloser = closest orelse return .missing;
        const star = encloser.child("*") orelse return .missing;
        return if (self.index.get(star)) |node| .{ .wildcard = node.items } else .missing;
    }

    /// Records of exactly this name; for ANY all of them. For looking into a zone: `find` is
    /// what answers are made with.
    pub fn findRecords(self: *const Zone, name: *const Name, rtype: RecordType, results: []ResourceRecord) usize {
        const node = self.index.get(name.*) orelse return 0;
        var count: usize = 0;
        for (node.items) |i| {
            const record = &self.records.items[i];
            if (rtype != .ANY and record.rtype != rtype) continue;
            if (count == results.len) break;
            results[count] = record.toResourceRecord();
            count += 1;
        }
        return count;
    }

    pub fn getSOA(self: *const Zone) ?ResourceRecord {
        var soa: [1]ResourceRecord = undefined;
        return if (self.findRecords(&self.origin, .SOA, &soa) == 1) soa[0] else null;
    }
};

/// The zones of a server. All are added before it starts; then it is only read.
pub const ZoneStore = struct {
    allocator: std.mem.Allocator,
    zones: std.ArrayListUnmanaged(Zone) = .empty,

    pub fn init(allocator: std.mem.Allocator) ZoneStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ZoneStore) void {
        for (self.zones.items) |*zone| zone.deinit();
        self.zones.deinit(self.allocator);
    }

    /// The store owns the zone unless this fails. The pointers of `findZone` end here.
    pub fn addZone(self: *ZoneStore, zone: Zone) !void {
        for (self.zones.items) |*z| if (z.origin.eql(&zone.origin)) return error.ZoneTwice;
        try self.zones.append(self.allocator, zone);
    }

    /// The zone with the longest origin that `name` is in. `parent` leaves out the zone that
    /// begins at the name, if another one has it: for DS.
    pub fn findZone(self: *const ZoneStore, name: *const Name, parent: bool) ?*const Zone {
        var best: ?*const Zone = null;
        var own: ?*const Zone = null;
        for (self.zones.items) |*zone| {
            if (!name.isSubdomainOf(&zone.origin)) continue;
            if (parent and zone.origin.len == name.len) {
                own = zone;
            } else if (best == null or zone.origin.len > best.?.origin.len) best = zone;
        }
        return best orelse own;
    }

    /// `origin` is what the file's names are relative to until it says $ORIGIN itself.
    pub fn loadFile(self: *ZoneStore, io: std.Io, path: []const u8, origin: Name, line: ?*usize) !void {
        const content = try std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(max_file));
        defer self.allocator.free(content);
        var parser: ZoneParser = .init(self.allocator, origin);
        defer if (line) |l| {
            l.* = parser.line;
        };
        var zone = try parser.parse(content);
        errdefer zone.deinit();
        try self.addZone(zone);
    }
};

// ── Master files ──

const Token = struct { text: []const u8, quoted: bool };

pub const ZoneParser = struct {
    allocator: std.mem.Allocator,
    origin: Name,
    /// Where the last entry began that was looked at; after an error, the one to blame.
    line: usize = 1,

    at: usize = 0,
    next_line: usize = 1,
    default_ttl: ?u32 = null,
    last_ttl: ?u32 = null,
    owner: ?Name = null,

    pub fn init(allocator: std.mem.Allocator, origin: Name) ZoneParser {
        return .{ .allocator = allocator, .origin = origin };
    }

    /// The zone is named by its SOA, which has to come first.
    pub fn parse(self: *ZoneParser, text: []const u8) !Zone {
        var tokens: std.ArrayListUnmanaged(Token) = .empty;
        defer tokens.deinit(self.allocator);
        var zone: ?Zone = null;
        errdefer if (zone) |*z| z.deinit();
        while (try self.entry(text, &tokens)) |blank| {
            const t = tokens.items;
            if (!blank and !t[0].quoted and t[0].text[0] == '$') {
                if (t.len != 2) return error.InvalidDirective;
                if (std.ascii.eqlIgnoreCase(t[0].text, "$ORIGIN")) {
                    self.origin = try self.name(t[1]);
                } else if (std.ascii.eqlIgnoreCase(t[0].text, "$TTL")) {
                    self.default_ttl = try parseTTL(t[1].text);
                } else return error.UnsupportedDirective;
                continue;
            }
            const record = try self.parseRecord(t, blank);
            if (zone == null) {
                if (record.rtype != .SOA) return error.SoaNotFirst;
                zone = .init(self.allocator, record.name);
            }
            try zone.?.addRecord(record);
        }
        const z = zone orelse return error.NoSoa;
        if (!z.has(z.index.get(z.origin).?.items, .NS)) return error.NoNameServers;
        return z;
    }

    /// The tokens of the next line that has some, with what parentheses join to it. Whether it
    /// began with a blank, or null at the end.
    fn entry(self: *ZoneParser, text: []const u8, tokens: *std.ArrayListUnmanaged(Token)) !?bool {
        tokens.clearRetainingCapacity();
        var depth: usize = 0;
        var blank = false;
        self.line = self.next_line;
        while (self.at < text.len) {
            const c = text[self.at];
            switch (c) {
                '\n' => {
                    self.at += 1;
                    self.next_line += 1;
                    if (depth != 0) continue;
                    if (tokens.items.len != 0) return blank;
                    self.line = self.next_line;
                    blank = false;
                },
                ' ', '\t', '\r' => {
                    if (tokens.items.len == 0 and depth == 0) blank = true;
                    self.at += 1;
                },
                ';' => self.at = std.mem.indexOfScalarPos(u8, text, self.at, '\n') orelse text.len,
                '(' => {
                    depth += 1;
                    self.at += 1;
                },
                ')' => {
                    if (depth == 0) return error.UnbalancedParentheses;
                    depth -= 1;
                    self.at += 1;
                },
                else => {
                    const quoted = c == '"';
                    if (quoted) self.at += 1;
                    const start = self.at;
                    while (self.at < text.len) : (self.at += 1) {
                        const d = text[self.at];
                        if (d == '\n') break;
                        if (d == '\\') {
                            if (self.at + 1 < text.len and text[self.at + 1] != '\n') self.at += 1;
                        } else if (if (quoted) d == '"' else std.mem.indexOfScalar(u8, " \t\r;()\"", d) != null) break;
                    }
                    try tokens.append(self.allocator, .{ .text = text[start..self.at], .quoted = quoted });
                    if (quoted) {
                        if (self.at == text.len or text[self.at] != '"') return error.UnterminatedString;
                        self.at += 1;
                    }
                },
            }
        }
        if (depth != 0) return error.UnbalancedParentheses;
        return if (tokens.items.len != 0) blank else null;
    }

    fn parseRecord(self: *ZoneParser, tokens: []const Token, blank: bool) !ZoneRecord {
        var t = tokens;
        if (!blank) {
            self.owner = try self.name(t[0]);
            t = t[1..];
        }
        var ttl: ?u32 = null;
        var class = false;
        const rtype = while (t.len != 0) : (t = t[1..]) {
            const text = t[0].text;
            if (!class and std.ascii.eqlIgnoreCase(text, "IN")) {
                class = true;
            } else if (ttl == null and text.len != 0 and std.ascii.isDigit(text[0])) {
                ttl = try parseTTL(text);
            } else break RecordType.fromText(text) orelse return error.UnsupportedType;
        } else return error.InvalidRecord;

        var out: Rdata = .{};
        try self.parseRdata(rtype, t[1..], &out);
        var record: ZoneRecord = .{ .name = self.owner orelse return error.NoOwner, .rtype = rtype, .ttl = 0, .rdata = out.buf, .rdlength = @intCast(out.len) };
        // RFC 2308 section 4, and RFC 1035 before it.
        record.ttl = ttl orelse self.default_ttl orelse self.last_ttl orelse
            if (rtype == .SOA) std.mem.readInt(u32, out.buf[out.len - 4 ..][0..4], .big) else return error.NoTtl;
        self.last_ttl = record.ttl;
        return record;
    }

    fn parseRdata(self: *ZoneParser, rtype: RecordType, tokens: []const Token, out: *Rdata) !void {
        var t: Fields = .{ .rest = tokens };
        if (tokens.len != 0 and !tokens[0].quoted and std.mem.eql(u8, tokens[0].text, "\\#")) {
            _ = try t.next();
            const len = try t.int(u16);
            try t.hex(out);
            if (out.len != len) return error.InvalidRdata;
            // What is sent for a type has to be of its form, however it was written.
            if (!wellFormed(rtype, out.buf[0..out.len])) return error.InvalidRdata;
            return;
        }
        switch (rtype) {
            .A => try out.put(&try parseIPv4(try t.next())),
            .AAAA => try out.put(&try parseIPv6(try t.next())),
            .NS, .CNAME, .PTR => try out.put((try self.name(try t.token())).wireFormat()),
            .MX => {
                try out.int(try t.int(u16));
                try out.put((try self.name(try t.token())).wireFormat());
            },
            .SRV => {
                for (0..3) |_| try out.int(try t.int(u16));
                try out.put((try self.name(try t.token())).wireFormat());
            },
            .SOA => {
                for (0..2) |_| try out.put((try self.name(try t.token())).wireFormat());
                try out.int(try t.int(u32));
                for (0..4) |_| try out.int(try parseTTL(try t.next()));
            },
            .TXT, .SPF => while (true) {
                var string: [255]u8 = undefined;
                const s = try unescape(try t.next(), &string);
                try out.put(&.{@intCast(s.len)});
                try out.put(s);
                if (t.rest.len == 0) break;
            },
            .CAA => {
                try out.int(try t.int(u8));
                const tag = try t.next();
                if (tag.len == 0 or tag.len > 255) return error.InvalidRdata;
                for (tag) |c| if (!std.ascii.isAlphanumeric(c)) return error.InvalidRdata;
                try out.put(&.{@intCast(tag.len)});
                try out.put(tag);
                var value: [types.RDATA_BUFFER_SIZE]u8 = undefined;
                try out.put(try unescape(try t.next(), &value));
            },
            .DS, .CDS => {
                try out.int(try t.int(u16));
                for (0..2) |_| try out.int(try t.int(u8));
                try t.hex(out);
            },
            .SSHFP => {
                for (0..2) |_| try out.int(try t.int(u8));
                try t.hex(out);
            },
            .TLSA, .SMIMEA => {
                for (0..3) |_| try out.int(try t.int(u8));
                try t.hex(out);
            },
            else => return error.UnsupportedType,
        }
        if (t.rest.len != 0) return error.InvalidRdata;
    }

    fn name(self: *const ZoneParser, token: Token) !Name {
        const text = token.text;
        if (std.mem.eql(u8, text, "@") and !token.quoted) return if (self.origin.len == 0) error.NoOrigin else self.origin;
        if (std.mem.eql(u8, text, ".")) return .{ .len = 1, .data = @as([types.MAX_NAME_LENGTH]u8, @splat(0)) };
        var out: Name = .{};
        var len: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            const start = len;
            len += 1;
            while (i < text.len and text[i] != '.') {
                if (len >= types.MAX_NAME_LENGTH) return error.NameTooLong;
                out.data[len] = try character(text, &i);
                len += 1;
            }
            const n = len - start - 1;
            if (n == 0) return error.EmptyLabel;
            if (n > types.MAX_LABEL_LENGTH) return error.LabelTooLong;
            out.data[start] = @intCast(n);
            if (i == text.len) {
                if (self.origin.len == 0) return error.NoOrigin;
                if (len + self.origin.len > types.MAX_NAME_LENGTH) return error.NameTooLong;
                @memcpy(out.data[len..][0..self.origin.len], self.origin.wireFormat());
                out.len = @intCast(len + self.origin.len);
                return out;
            }
            i += 1; // the dot
            if (len >= types.MAX_NAME_LENGTH) return error.NameTooLong;
        }
        if (len == 0) return error.EmptyLabel;
        out.data[len] = 0;
        out.len = @intCast(len + 1);
        return out;
    }
};

const Rdata = struct {
    buf: [types.RDATA_BUFFER_SIZE]u8 = undefined,
    len: usize = 0,

    fn put(self: *Rdata, bytes: []const u8) !void {
        if (bytes.len > self.buf.len - self.len) return error.RdataTooLong;
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    fn int(self: *Rdata, value: anytype) !void {
        var bytes: [@sizeOf(@TypeOf(value))]u8 = undefined;
        std.mem.writeInt(@TypeOf(value), &bytes, value, .big);
        try self.put(&bytes);
    }
};

const Fields = struct {
    rest: []const Token,

    fn token(self: *Fields) !Token {
        if (self.rest.len == 0) return error.InvalidRdata;
        defer self.rest = self.rest[1..];
        return self.rest[0];
    }

    fn next(self: *Fields) ![]const u8 {
        return (try self.token()).text;
    }

    fn int(self: *Fields, comptime T: type) !T {
        return parseDigits(T, try self.next()) orelse error.InvalidRdata;
    }

    /// All that is left, whose blanks mean nothing.
    fn hex(self: *Fields, out: *Rdata) !void {
        var high: ?u8 = null;
        while (self.rest.len != 0) for (try self.next()) |c| {
            const digit = std.fmt.charToDigit(c, 16) catch return error.InvalidRdata;
            if (high) |h| try out.put(&.{h << 4 | digit});
            high = if (high == null) digit else null;
        };
        if (high != null) return error.InvalidRdata;
    }
};

/// One character, which may be escaped as \X or \DDD.
fn character(text: []const u8, i: *usize) !u8 {
    const c = text[i.*];
    i.* += 1;
    if (c != '\\') return c;
    if (i.* == text.len) return error.InvalidEscape;
    if (!std.ascii.isDigit(text[i.*])) {
        i.* += 1;
        return text[i.* - 1];
    }
    if (text.len - i.* < 3) return error.InvalidEscape;
    i.* += 3;
    return parseDigits(u8, text[i.* - 3 .. i.*]) orelse error.InvalidEscape;
}

fn unescape(text: []const u8, out: []u8) ![]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (len += 1) {
        if (len == out.len) return error.StringTooLong;
        out[len] = try character(text, &i);
    }
    return out[0..len];
}

/// Digits and nothing else: `std.fmt.parseInt` takes a sign and underscores.
pub fn parseDigits(comptime T: type, text: []const u8) ?T {
    if (text.len == 0) return null;
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(T, text, 10) catch null;
}

/// Seconds, or like 1h30m. At most 2^31-1 (RFC 2181 section 8).
fn parseTTL(text: []const u8) !u32 {
    var total: u64 = 0;
    var start: usize = 0;
    for (text, 0..) |c, i| {
        const unit: u64 = switch (std.ascii.toLower(c)) {
            '0'...'9' => continue,
            's' => 1,
            'm' => 60,
            'h' => 3600,
            'd' => 86400,
            'w' => 604800,
            else => return error.InvalidTtl,
        };
        total += unit * (parseDigits(u32, text[start..i]) orelse return error.InvalidTtl);
        start = i + 1;
        if (total > std.math.maxInt(u31)) return error.InvalidTtl;
    }
    if (start == 0 or start < text.len) total += parseDigits(u32, text[start..]) orelse return error.InvalidTtl;
    if (total > std.math.maxInt(u31)) return error.InvalidTtl;
    return @intCast(total);
}

pub fn parseIPv4(text: []const u8) ![4]u8 {
    var out: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    for (&out) |*b| {
        const part = parts.next() orelse return error.InvalidIPv4;
        // Some read 010 as eight.
        if (part.len > 1 and part[0] == '0') return error.InvalidIPv4;
        b.* = parseDigits(u8, part) orelse return error.InvalidIPv4;
    }
    if (parts.next() != null) return error.InvalidIPv4;
    return out;
}

fn parseIPv6(text: []const u8) ![16]u8 {
    var out: [16]u8 = @splat(0);
    const gap = std.mem.indexOf(u8, text, "::") orelse {
        if (try groups(text, &out) != 16) return error.InvalidIPv6;
        return out;
    };
    var tail: [16]u8 = undefined;
    const before = if (gap == 0) 0 else try groups(text[0..gap], &out);
    const after = if (gap + 2 == text.len) 0 else try groups(text[gap + 2 ..], &tail);
    if (before + after > 14) return error.InvalidIPv6;
    @memcpy(out[16 - after ..], tail[0..after]);
    return out;
}

/// Groups of hex digits with a colon between, the last of which may be an IPv4 address.
fn groups(text: []const u8, out: *[16]u8) !usize {
    var len: usize = 0;
    var parts = std.mem.splitScalar(u8, text, ':');
    while (parts.next()) |part| {
        if (parts.peek() == null and std.mem.indexOfScalar(u8, part, '.') != null) {
            if (len > 12) return error.InvalidIPv6;
            out[len..][0..4].* = parseIPv4(part) catch return error.InvalidIPv6;
            return len + 4;
        }
        if (part.len == 0 or part.len > 4 or len == 16) return error.InvalidIPv6;
        var n: u16 = 0;
        for (part) |c| n = n << 4 | (std.fmt.charToDigit(c, 16) catch return error.InvalidIPv6);
        std.mem.writeInt(u16, out[len..][0..2], n, .big);
        len += 2;
    }
    return len;
}

/// For the types whose data others take apart. Names are whole, without pointers.
fn wellFormed(rtype: RecordType, data: []const u8) bool {
    const at: usize = switch (rtype) {
        .A => return data.len == 4,
        .AAAA => return data.len == 16,
        .SOA => return SOARecord.fromRdata(data) != null,
        .NS, .CNAME, .PTR => 0,
        .MX => 2,
        .SRV => 6,
        .TXT, .SPF => {
            var i: usize = 0;
            while (i < data.len) i += 1 + @as(usize, data[i]);
            return data.len != 0 and i == data.len;
        },
        else => return true,
    };
    return at < data.len and if (Name.fromWire(data[at..])) |n| n.len == data.len - at else false;
}

// ── Tests ──

const testing = std.testing;

fn load(text: []const u8) !Zone {
    var parser: ZoneParser = .init(testing.allocator, .{});
    return parser.parse(text);
}

const head = "$ORIGIN example.com.\n$TTL 1h\n@ IN SOA ns1 admin ( 1 2 3 ; more\n 4 5 )\n  IN NS ns1\n";

fn expectData(zone: *const Zone, name: []const u8, rtype: RecordType, want: []const u8) !void {
    var rr: [1]ResourceRecord = undefined;
    try testing.expectEqual(1, zone.findRecords(&try Name.fromString(name), rtype, &rr));
    try testing.expectEqualSlices(u8, want, rr[0].rdataSlice());
}

test "the example of RFC 1035 section 5.3" {
    // As printed, with a TTL, which the RFC takes from the SOA.
    var zone = try load(
        \\$ORIGIN ISI.EDU.
        \\@   IN  SOA     VENERA      Action\.domains (
        \\                                 20     ; SERIAL
        \\                                 7200   ; REFRESH
        \\                                 600    ; RETRY
        \\                                 3600000; EXPIRE
        \\                                 60)    ; MINIMUM
        \\
        \\        NS      A.ISI.EDU.
        \\        NS      VENERA
        \\        NS      VAXA
        \\        MX      10      VENERA
        \\        MX      20      VAXA
        \\
        \\A       A       26.3.0.103
        \\
        \\VENERA  A       10.1.0.52
        \\        A       128.9.0.32
        \\
        \\VAXA    A       10.2.0.27
        \\        A       128.9.0.33
    );
    defer zone.deinit();
    try testing.expectEqual(11, zone.records.items.len);
    try testing.expectEqualStrings("\x0eAction.domains\x03ISI\x03EDU\x00", zone.soa.?.rname.wireFormat());
    try testing.expectEqual(3600000, zone.soa.?.expire);
    try expectData(&zone, "a.isi.edu", .A, &.{ 26, 3, 0, 103 });
    try testing.expectEqual(60, zone.records.items[4].ttl);
}

test "data of each type, by hand from its RFC" {
    var zone = try load(head ++
        \\a 300 IN A 192.0.2.1 ; a comment
        \\mx IN 5m A 192.0.2.2
        \\a AAAA 2001:db8::1
        \\four AAAA ::ffff:192.0.2.1
        \\t TXT "a;b \"c\" \195\164" d ( "e"
        \\  )
        \\_s._tcp SRV 1 2 65535 @
        \\caa CAA 128 issue "ca.example; x=y"
        \\ds DS 60485 5 1 ( 2BB183AF5F22588179A53B0A
        \\   98631FAD1A292118 )
        \\e TYPE731 \# 6 abcd (ef 01 23 45)
        \\e2 A \# 4 0A000001
        \\a\.b\032c A 192.0.2.3
    );
    defer zone.deinit();
    try expectData(&zone, "a.example.com", .A, &.{ 192, 0, 2, 1 });
    try expectData(&zone, "mx.example.com", .A, &.{ 192, 0, 2, 2 });
    try expectData(&zone, "a.example.com", .AAAA, "\x20\x01\x0d\xb8\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01");
    try expectData(&zone, "four.example.com", .AAAA, "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xff\xc0\x00\x02\x01");
    try expectData(&zone, "t.example.com", .TXT, "\x0aa;b \"c\" \xc3\xa4\x01d\x01e");
    try expectData(&zone, "_s._tcp.example.com", .SRV, "\x00\x01\x00\x02\xff\xff\x07example\x03com\x00");
    try expectData(&zone, "caa.example.com", .CAA, "\x80\x05issueca.example; x=y");
    try expectData(&zone, "ds.example.com", .DS, "\xec\x45\x05\x01\x2b\xb1\x83\xaf\x5f\x22\x58\x81\x79\xa5\x3b\x0a\x98\x63\x1f\xad\x1a\x29\x21\x18");
    try expectData(&zone, "e.example.com", @enumFromInt(731), "\xab\xcd\xef\x01\x23\x45");
    try expectData(&zone, "e2.example.com", .A, &.{ 10, 0, 0, 1 });
    try testing.expect(zone.index.get(Name.fromWire("\x05a.b c\x07example\x03com\x00").?) != null);
}

test "a file that cannot be followed is refused, with its line" {
    inline for (.{
        .{ error.UnsupportedType, "a FOO x" },
        .{ error.UnsupportedType, "a DNAME b" },
        .{ error.UnsupportedType, "a TYPE39 \\# 1 00" },
        .{ error.UnsupportedType, "a TYPE41 \\# 0" },
        .{ error.UnsupportedDirective, "$INCLUDE x" },
        .{ error.InvalidIPv4, "a A 1.2.3" },
        .{ error.InvalidIPv4, "a A 1.2.3.+4" },
        .{ error.InvalidIPv4, "a A 1.2.3.04" },
        .{ error.InvalidIPv6, "a AAAA 1::2::3" },
        .{ error.InvalidIPv6, "a AAAA 1:2:3:4:5:6:7::8" },
        .{ error.InvalidIPv6, "a AAAA 12345::" },
        .{ error.InvalidRdata, "a A 1.2.3.4 5" },
        .{ error.InvalidRdata, "a MX -1 b" },
        .{ error.InvalidRdata, "a A \\# 3 000000" },
        .{ error.InvalidRdata, "a MX \\# 4 0001c000" },
        .{ error.InvalidRdata, "a DS 1 2 3 abc" },
        .{ error.RdataTooLong, "a TXT" ++ (" " ++ @as([250]u8, @splat('x'))) ++ (" " ++ @as([250]u8, @splat('x'))) ++ (" " ++ @as([250]u8, @splat('x'))) ++ (" " ++ @as([250]u8, @splat('x'))) ++ (" " ++ @as([250]u8, @splat('x'))) },
        .{ error.InvalidTtl, "a 7102w A 1.2.3.4" },
        .{ error.InvalidTtl, "a 2147483648 A 1.2.3.4" },
        .{ error.OutOfZone, "example.net. A 1.2.3.4" },
        .{ error.OutOfZone, "badexample.com. A 1.2.3.4" },
        .{ error.SecondSoa, "@ SOA a b 9 9 9 9 9" },
        .{ error.SoaNotAtOrigin, "x SOA a b 1 2 3 4 5" },
        .{ error.CnameAndOther, "ns1 CNAME x\nns1 A 1.2.3.4" },
        .{ error.CnameAndOther, "x A 1.2.3.4\nx CNAME y" },
        .{ error.SecondCname, "x CNAME y\nx CNAME z" },
        .{ error.WildcardNs, "* NS x" },
        .{ error.EmptyLabel, "a..b A 1.2.3.4" },
        .{ error.InvalidEscape, "a\\999 A 1.2.3.4" },
        .{ error.UnterminatedString, "a TXT \"b" },
        .{ error.UnbalancedParentheses, "a TXT ( b" },
        .{ error.UnbalancedParentheses, "a TXT b )" },
        .{ error.LabelTooLong, "a1234567890123456789012345678901234567890123456789012345678901234 A 1.2.3.4" },
    }) |c| {
        var parser: ZoneParser = .init(testing.allocator, .{});
        try testing.expectError(c[0], parser.parse(head ++ c[1]));
        try testing.expect(parser.line >= 6);
    }
    try testing.expectError(error.NoSoa, load("; nothing"));
    try testing.expectError(error.SoaNotFirst, load("$ORIGIN a.\n$TTL 1\n@ NS b"));
    try testing.expectError(error.NoNameServers, load("$ORIGIN a.\n@ 1 SOA b c 1 2 3 4 5"));
    try testing.expectError(error.NoOrigin, load("@ 1 SOA b c 1 2 3 4 5"));
}

test "who answers for a name: RFC 4592 section 2.2.1" {
    // The zone of the RFC, and its answers.
    var zone = try load(
        \\$ORIGIN example.
        \\example.                 3600 IN  SOA   a. b. 1 2 3 4 5
        \\example.                 3600     NS    ns.example.com.
        \\example.                 3600     NS    ns.example.net.
        \\*.example.               3600     TXT   "this is a wildcard"
        \\*.example.               3600     MX    10 host1.example.
        \\sub.*.example.           3600     TXT   "this is not a wildcard"
        \\host1.example.           3600     A     192.0.2.1
        \\_ssh._tcp.host1.example. 3600     SRV   0 0 22 host1.example.
        \\_ssh._tcp.host2.example. 3600     SRV   0 0 22 host1.example.
        \\subdel.example.          3600     NS    ns.example.com.
        \\subdel.example.          3600     NS    ns.example.net.
        \\below.subdel.example.    3600     NS    ns.example.net.
    );
    defer zone.deinit();
    const Tag = std.meta.Tag(Zone.Found);
    for ([_]struct { []const u8, Tag }{
        .{ "host3.example", .wildcard },
        .{ "foo.bar.example", .wildcard },
        .{ "host1.example", .node },
        .{ "sub.*.example", .node },
        .{ "_telnet._tcp.host1.example", .missing },
        .{ "host.subdel.example", .cut },
        .{ "ghost.*.example", .missing },
        .{ "host2.example", .node },
    }) |c| try testing.expectEqual(c[1], @as(Tag, zone.find(&try Name.fromString(c[0]), false)));
    const subdel = try Name.fromString("subdel.example");
    try testing.expectEqual(Tag.cut, @as(Tag, zone.find(&subdel, false)));
    try testing.expectEqual(Tag.node, @as(Tag, zone.find(&subdel, true)));
    // What is below a cut is not the zone's, another cut neither.
    try testing.expect(zone.find(&try Name.fromString("a.below.subdel.example"), false).cut.eql(&subdel));
}

test "a record that finds no memory leaves the zone as it was" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    for (0..12) |n| {
        failing = .init(testing.allocator, .{ .fail_index = n });
        var parser: ZoneParser = .init(failing.allocator(), .{});
        var zone = parser.parse(head ++ "a.b.c A 1.2.3.4\nd A 1.2.3.4\n") catch continue;
        zone.deinit();
    }
}
