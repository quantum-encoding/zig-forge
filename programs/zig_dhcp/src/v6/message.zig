//! DHCPv6 messages (RFC 8415 sections 8, 9, 21; RFC 3646).
//!
//! A whole option field is checked when it is opened, so walking it cannot fail. Options that
//! may occur once are refused when they occur twice.

const std = @import("std");
const ipv6 = @import("zig_ipv6");
const Address = ipv6.Address;

pub const client_port = 546;
pub const server_port = 547;
/// All_DHCP_Relay_Agents_and_Servers
pub const servers: Address = .fromGroups(.{ 0xff02, 0, 0, 0, 0, 0, 1, 2 });
/// All_DHCP_Servers, for relays
pub const site_servers: Address = .fromGroups(.{ 0xff05, 0, 0, 0, 0, 0, 1, 3 });

/// Fits the smallest IPv6 packet every link carries (RFC 8200 section 5).
pub const max_len = 1280 - 48;
/// RFC 8415 section 11.1: 128 octets after the type.
pub const max_duid = 130;
/// Relay agents between a client and the server.
pub const max_relays = 8;
/// A time value that means "without end".
pub const infinity = 0xffffffff;

pub const Type = enum(u8) { solicit = 1, advertise, request, confirm, renew, rebind, reply, release, decline, reconfigure, information_request, relay_forward, relay_reply };

pub const code = struct {
    pub const client_id = 1;
    pub const server_id = 2;
    pub const ia_na = 3;
    pub const ia_ta = 4;
    pub const ia_address = 5;
    pub const option_request = 6;
    pub const preference = 7;
    pub const elapsed_time = 8;
    pub const relay_message = 9;
    pub const status = 13;
    pub const rapid_commit = 14;
    pub const interface_id = 18;
    pub const dns = 23;
    pub const search = 24;
    pub const ia_pd = 25;
    pub const ia_prefix = 26;
    pub const refresh_time = 32;
    pub const sol_max_rt = 82;
    pub const inf_max_rt = 83;
};

pub const Status = enum(u16) { success = 0, unspecified = 1, no_addresses = 2, no_binding = 3, not_on_link = 4, use_multicast = 5, no_prefixes = 6, _ };

pub const Error = error{Malformed};

pub const Option = struct { code: u16, data: []const u8 };

/// A checked option field.
pub const Options = struct {
    bytes: []const u8,

    pub fn parse(bytes: []const u8) Error!Options {
        var rest = bytes;
        while (rest.len != 0) {
            if (rest.len < 4) return error.Malformed;
            const n = std.mem.readInt(u16, rest[2..4], .big);
            if (n > rest.len - 4) return error.Malformed;
            rest = rest[4 + @as(usize, n) ..];
        }
        return .{ .bytes = bytes };
    }

    pub const Iterator = struct {
        rest: []const u8,
        pub fn next(it: *Iterator) ?Option {
            if (it.rest.len < 4) return null;
            const n: usize = std.mem.readInt(u16, it.rest[2..4], .big);
            defer it.rest = it.rest[4 + n ..];
            return .{ .code = std.mem.readInt(u16, it.rest[0..2], .big), .data = it.rest[4..][0..n] };
        }
    };
    pub fn iterator(o: Options) Iterator {
        return .{ .rest = o.bytes };
    }

    /// The only option with this code.
    pub fn get(o: Options, want: u16) Error!?[]const u8 {
        var it = o.iterator();
        var found: ?[]const u8 = null;
        while (it.next()) |x| if (x.code == want) {
            if (found != null) return error.Malformed;
            found = x.data;
        };
        return found;
    }
    pub fn int(o: Options, comptime T: type, want: u16) Error!?T {
        const v = try o.get(want) orelse return null;
        if (v.len != @sizeOf(T)) return error.Malformed;
        return std.mem.readInt(T, v[0..@sizeOf(T)], .big);
    }
    pub fn duid(o: Options, want: u16) Error!?[]const u8 {
        const v = try o.get(want) orelse return null;
        return if (validDuid(v)) v else error.Malformed;
    }
    /// Success when there is none.
    pub fn status(o: Options) Error!Status {
        const v = try o.get(code.status) orelse return .success;
        if (v.len < 2) return error.Malformed;
        return @enumFromInt(std.mem.readInt(u16, v[0..2], .big));
    }
};

pub fn validDuid(d: []const u8) bool {
    return d.len >= 3 and d.len <= max_duid;
}

/// DUID-LL of an Ethernet address (RFC 8415 section 11.4).
pub fn duidOf(mac: ipv6.Mac) [10]u8 {
    return .{ 0, 3, 0, 1 } ++ mac;
}

/// A message between client and server.
pub const Message = struct {
    type: Type,
    xid: u24,
    options: Options,

    pub fn parse(bytes: []const u8) Error!Message {
        if (bytes.len < 4) return error.Malformed;
        const t = std.enums.fromInt(Type, bytes[0]) orelse return error.Malformed;
        if (t == .relay_forward or t == .relay_reply) return error.Malformed;
        return .{ .type = t, .xid = std.mem.readInt(u24, bytes[1..4], .big), .options = try .parse(bytes[4..]) };
    }
};

/// One relay agent's envelope.
pub const Relay = struct {
    type: Type,
    hops: u8,
    link: Address,
    peer: Address,
    interface_id: ?[]const u8,
    message: []const u8,

    /// Null when `bytes` is not a relay message.
    pub fn parse(bytes: []const u8) Error!?Relay {
        if (bytes.len == 0) return error.Malformed;
        const t = std.enums.fromInt(Type, bytes[0]) orelse return error.Malformed;
        if (t != .relay_forward and t != .relay_reply) return null;
        if (bytes.len < 34) return error.Malformed;
        const o: Options = try .parse(bytes[34..]);
        return .{
            .type = t,
            .hops = bytes[1],
            .link = .{ .bytes = bytes[2..18].* },
            .peer = .{ .bytes = bytes[18..34].* },
            .interface_id = try o.get(code.interface_id),
            .message = try o.get(code.relay_message) orelse return error.Malformed,
        };
    }
};

pub const Kind = enum {
    address,
    prefix,

    pub fn association(k: Kind) u16 {
        return if (k == .address) code.ia_na else code.ia_pd;
    }
    pub fn item(k: Kind) u16 {
        return if (k == .address) code.ia_address else code.ia_prefix;
    }
};

/// IA_NA or IA_PD.
pub const Association = struct {
    kind: Kind,
    id: [4]u8,
    t1: u32,
    t2: u32,
    options: Options,

    /// Null for any other option.
    pub fn parse(o: Option) Error!?Association {
        const kind: Kind = switch (o.code) {
            code.ia_na => .address,
            code.ia_pd => .prefix,
            else => return null,
        };
        if (o.data.len < 12) return error.Malformed;
        return .{
            .kind = kind,
            .id = o.data[0..4].*,
            .t1 = std.mem.readInt(u32, o.data[4..8], .big),
            .t2 = std.mem.readInt(u32, o.data[8..12], .big),
            .options = try .parse(o.data[12..]),
        };
    }

    pub fn items(a: *const Association) Items {
        return .{ .kind = a.kind, .it = a.options.iterator() };
    }
};

/// An address, or a delegated prefix.
pub const Item = struct {
    address: Address,
    /// 128 for an address.
    len: u8,
    preferred: u32,
    valid: u32,
    status: Status = .success,
};

pub const Items = struct {
    kind: Kind,
    it: Options.Iterator,

    pub fn next(i: *Items) Error!?Item {
        while (i.it.next()) |o| if (o.code == i.kind.item()) {
            const d = o.data;
            const fixed: usize = if (i.kind == .address) 24 else 25;
            if (d.len < fixed) return error.Malformed;
            const inner: Options = try .parse(d[fixed..]);
            const times = if (i.kind == .address) d[16..24] else d[0..8];
            const len: u8 = if (i.kind == .address) 128 else d[8];
            if (len > 128) return error.Malformed;
            return .{
                .address = .{ .bytes = if (i.kind == .address) d[0..16].* else d[9..25].* },
                .len = len,
                .preferred = std.mem.readInt(u32, times[0..4], .big),
                .valid = std.mem.readInt(u32, times[4..8], .big),
                .status = try inner.status(),
            };
        };
        return null;
    }
};

pub const WriteError = error{NoSpace};

/// Writes a message; options that hold options are opened with `begin` and closed with `end`.
pub const Writer = struct {
    buf: []u8,
    at: usize = 0,

    pub fn bytes(w: *Writer, b: []const u8) WriteError!void {
        if (b.len > w.buf.len - w.at) return error.NoSpace;
        @memcpy(w.buf[w.at..][0..b.len], b);
        w.at += b.len;
    }
    pub fn int(w: *Writer, comptime T: type, v: T) WriteError!void {
        var b: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .big);
        try w.bytes(&b);
    }
    pub fn header(w: *Writer, t: Type, xid: u24) WriteError!void {
        try w.int(u8, @intFromEnum(t));
        try w.int(u24, xid);
    }
    /// All of the option, or nothing and `NoSpace`.
    pub fn put(w: *Writer, c: u16, data: []const u8) WriteError!void {
        if (data.len > 0xffff or w.buf.len - w.at < data.len + 4) return error.NoSpace;
        try w.int(u16, c);
        try w.int(u16, @intCast(data.len));
        try w.bytes(data);
    }
    pub fn putInt(w: *Writer, c: u16, comptime T: type, v: T) WriteError!void {
        const mark = try w.begin(c);
        errdefer w.at = mark - 4;
        try w.int(T, v);
        w.end(mark);
    }
    pub fn begin(w: *Writer, c: u16) WriteError!usize {
        try w.put(c, "");
        return w.at;
    }
    pub fn end(w: *Writer, mark: usize) void {
        std.mem.writeInt(u16, w.buf[mark - 2 ..][0..2], @intCast(w.at - mark), .big);
    }
    pub fn putStatus(w: *Writer, s: Status) WriteError!void {
        try w.putInt(code.status, u16, @intFromEnum(s));
    }
    pub fn putItem(w: *Writer, kind: Kind, i: Item) WriteError!void {
        const start = w.at;
        errdefer w.at = start;
        const mark = try w.begin(kind.item());
        if (kind == .address) try w.bytes(&i.address.bytes);
        try w.int(u32, i.preferred);
        try w.int(u32, i.valid);
        if (kind == .prefix) {
            try w.int(u8, i.len);
            try w.bytes(&i.address.bytes);
        }
        w.end(mark);
    }
    /// An IA without its items; close it with `end`.
    pub fn beginAssociation(w: *Writer, kind: Kind, id: [4]u8) WriteError!usize {
        const mark = try w.begin(kind.association());
        try w.bytes(&id);
        // T1 and T2: a client sends 0, a server fills them in with `setTimes`.
        try w.bytes(&@as([8]u8, @splat(0)));
        return mark;
    }
    pub fn setTimes(w: *Writer, mark: usize, t1: u32, t2: u32) void {
        std.mem.writeInt(u32, w.buf[mark + 4 ..][0..4], t1, .big);
        std.mem.writeInt(u32, w.buf[mark + 8 ..][0..4], t2, .big);
    }
    pub fn written(w: *const Writer) []const u8 {
        return w.buf[0..w.at];
    }
};
