//! DHCPv4 messages: the BOOTP header and the options (RFC 2131 section 2, 2132, 3396).

const std = @import("std");
const ip4 = @import("ip4.zig");
const Address = ip4.Address;

pub const client_port = 68;
pub const server_port = 67;
/// Header, magic cookie; options follow.
pub const header_len = 240;
/// BOOTP's fixed length (RFC 951). Some relays and servers drop anything shorter.
pub const min_len = 300;
/// What fits in one Ethernet frame.
pub const max_len = 1500 - 28;
/// What every host must accept (RFC 2131 section 2): a 576-octet datagram.
pub const min_max_len = 576 - 28;

const cookie = [4]u8{ 99, 130, 83, 99 };

pub const Type = enum(u8) { discover = 1, offer, request, decline, ack, nak, release, inform };

pub const op_request = 1;
pub const op_reply = 2;

pub const code = struct {
    pub const pad = 0;
    pub const mask = 1;
    pub const routers = 3;
    pub const dns = 6;
    pub const host_name = 12;
    pub const domain = 15;
    pub const mtu = 26;
    pub const broadcast = 28;
    pub const ntp = 42;
    pub const requested_ip = 50;
    pub const lease_time = 51;
    pub const overload = 52;
    pub const message_type = 53;
    pub const server_id = 54;
    pub const parameters = 55;
    pub const text = 56;
    pub const max_size = 57;
    pub const t1 = 58;
    pub const t2 = 59;
    pub const vendor_class = 60;
    pub const client_id = 61;
    pub const relay_info = 82;
    pub const domain_search = 119;
    pub const classless_routes = 121;
    pub const end = 255;
};

pub const Header = struct {
    op: u8,
    htype: u8 = 1,
    hlen: u8 = 6,
    hops: u8 = 0,
    xid: u32,
    secs: u16 = 0,
    broadcast: bool = false,
    ciaddr: Address = .zero,
    yiaddr: Address = .zero,
    siaddr: Address = .zero,
    giaddr: Address = .zero,
    chaddr: [16]u8 = @splat(0),

    pub fn mac(h: *const Header) ?ip4.Mac {
        return if (h.htype == 1 and h.hlen == 6) h.chaddr[0..6].* else null;
    }
};

pub const Error = error{Malformed};

/// A received message. It points into the octets it was read from.
pub const Message = struct {
    header: Header,
    type: Type,
    options: Options,

    pub fn parse(bytes: []const u8) Error!Message {
        if (bytes.len < header_len) return error.Malformed;
        const h: Header = .{
            .op = bytes[0],
            .htype = bytes[1],
            .hlen = bytes[2],
            .hops = bytes[3],
            .xid = std.mem.readInt(u32, bytes[4..8], .big),
            .secs = std.mem.readInt(u16, bytes[8..10], .big),
            .broadcast = bytes[10] & 0x80 != 0,
            .ciaddr = .{ .bytes = bytes[12..16].* },
            .yiaddr = .{ .bytes = bytes[16..20].* },
            .siaddr = .{ .bytes = bytes[20..24].* },
            .giaddr = .{ .bytes = bytes[24..28].* },
            .chaddr = bytes[28..44].*,
        };
        if (h.op != op_request and h.op != op_reply) return error.Malformed;
        if (h.hlen > 16) return error.Malformed;
        // A BOOTP message without the cookie is not DHCP.
        if (!std.mem.eql(u8, bytes[236..240], &cookie)) return error.Malformed;

        var o: Options = .{ .areas = .{ try area(bytes[header_len..]), "", "" } };
        // Only the options field says whether 'file' and 'sname' hold options too, and they are
        // read in that order (RFC 2131 section 4.1).
        if (try o.byte(code.overload)) |v| {
            if (v == 0 or v > 3) return error.Malformed;
            if (v & 1 != 0) o.areas[1] = try area(bytes[108..236]);
            if (v & 2 != 0) o.areas[2] = try area(bytes[44..108]);
        }
        const t = try o.byte(code.message_type) orelse return error.Malformed;
        if (t < 1 or t > 8) return error.Malformed;
        return .{ .header = h, .type = @enumFromInt(t), .options = o };
    }
};

/// Check the options in one field and cut it at the 'end' option. A field that just stops at an
/// option boundary is accepted; an option that runs past the field is not.
fn area(bytes: []const u8) Error![]const u8 {
    var at: usize = 0;
    while (at < bytes.len) {
        if (bytes[at] == code.end) break;
        if (bytes[at] == code.pad) {
            at += 1;
            continue;
        }
        if (bytes.len - at < 2 or bytes.len - at - 2 < bytes[at + 1]) return error.Malformed;
        at += 2 + @as(usize, bytes[at + 1]);
    }
    return bytes[0..at];
}

/// The options of a message. An option that occurs more than once is one long value in pieces
/// (RFC 3396). So a fixed-size option sent twice has the wrong length, and is `Malformed`.
pub const Options = struct {
    /// Checked by `area`: 'options', then 'file', then 'sname'.
    areas: [3][]const u8,

    pub const Piece = struct { code: u8, data: []const u8 };

    pub const Iterator = struct {
        areas: [3][]const u8,
        index: usize = 0,
        at: usize = 0,

        pub fn next(it: *Iterator) ?Piece {
            while (it.index < it.areas.len) {
                const a = it.areas[it.index];
                if (it.at >= a.len) {
                    it.index += 1;
                    it.at = 0;
                } else if (a[it.at] == code.pad) {
                    it.at += 1;
                } else {
                    const n = a[it.at + 1];
                    const p: Piece = .{ .code = a[it.at], .data = a[it.at + 2 ..][0..n] };
                    it.at += 2 + @as(usize, n);
                    return p;
                }
            }
            return null;
        }
    };

    pub fn iterator(o: *const Options) Iterator {
        return .{ .areas = o.areas };
    }

    pub fn has(o: *const Options, want: u8) bool {
        var it = o.iterator();
        while (it.next()) |p| if (p.code == want) return true;
        return false;
    }

    /// The whole value, copied into `buf`; null when absent, an error when it does not fit.
    pub fn get(o: *const Options, want: u8, buf: []u8) Error!?[]u8 {
        var it = o.iterator();
        var len: usize = 0;
        var found = false;
        while (it.next()) |p| {
            if (p.code != want) continue;
            found = true;
            if (p.data.len > buf.len - len) return error.Malformed;
            @memcpy(buf[len..][0..p.data.len], p.data);
            len += p.data.len;
        }
        return if (found) buf[0..len] else null;
    }

    fn fixed(o: *const Options, want: u8, comptime n: usize) Error!?[n]u8 {
        var buf: [n]u8 = undefined;
        const v = try o.get(want, &buf) orelse return null;
        return if (v.len == n) buf else error.Malformed;
    }
    pub fn byte(o: *const Options, want: u8) Error!?u8 {
        const v = try o.fixed(want, 1) orelse return null;
        return v[0];
    }
    pub fn int16(o: *const Options, want: u8) Error!?u16 {
        const v = try o.fixed(want, 2) orelse return null;
        return std.mem.readInt(u16, &v, .big);
    }
    pub fn int32(o: *const Options, want: u8) Error!?u32 {
        const v = try o.fixed(want, 4) orelse return null;
        return std.mem.readInt(u32, &v, .big);
    }
    pub fn address(o: *const Options, want: u8) Error!?Address {
        const v = try o.fixed(want, 4) orelse return null;
        return .{ .bytes = v };
    }
};

pub const WriteError = error{NoSpace};

/// Builds a message in a buffer.
pub const Writer = struct {
    buf: []u8,
    at: usize = header_len,

    /// `buf` has room for the header and at least one octet more.
    pub fn init(buf: []u8, h: Header) Writer {
        @memset(buf[0..header_len], 0);
        buf[0] = h.op;
        buf[1] = h.htype;
        buf[2] = h.hlen;
        buf[3] = h.hops;
        std.mem.writeInt(u32, buf[4..8], h.xid, .big);
        std.mem.writeInt(u16, buf[8..10], h.secs, .big);
        if (h.broadcast) buf[10] = 0x80;
        buf[12..16].* = h.ciaddr.bytes;
        buf[16..20].* = h.yiaddr.bytes;
        buf[20..24].* = h.siaddr.bytes;
        buf[24..28].* = h.giaddr.bytes;
        buf[28..44].* = h.chaddr;
        buf[236..240].* = cookie;
        return .{ .buf = buf };
    }

    /// Add an option; one longer than 255 octets goes out in pieces (RFC 3396). On `NoSpace`
    /// nothing was added. One octet always stays free for the end.
    pub fn put(w: *Writer, c: u8, data: []const u8) WriteError!void {
        const pieces = @max(1, (data.len + 254) / 255);
        if (w.buf.len - w.at < data.len + 2 * pieces + 1) return error.NoSpace;
        var rest = data;
        for (0..pieces) |_| {
            const n: usize = @min(rest.len, 255);
            w.buf[w.at] = c;
            w.buf[w.at + 1] = @intCast(n);
            @memcpy(w.buf[w.at + 2 ..][0..n], rest[0..n]);
            w.at += 2 + n;
            rest = rest[n..];
        }
    }
    pub fn putInt(w: *Writer, c: u8, comptime T: type, v: T) WriteError!void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .big);
        try w.put(c, &b);
    }

    /// End the options and pad to BOOTP's length.
    pub fn finish(w: *Writer) []u8 {
        w.buf[w.at] = code.end;
        const len = w.at + 1;
        const full = @max(len, @min(min_len, w.buf.len));
        @memset(w.buf[len..full], 0);
        return w.buf[0..full];
    }
};

pub const Route = struct { to: ip4.Net, via: Address };

/// Classless static routes (RFC 3442). Bits after the prefix are cleared, as the RFC wants. The
/// list is taken as a whole: a wrong structure voids it.
pub fn readRoutes(data: []const u8, out: []Route) Error![]Route {
    var at: usize = 0;
    var count: usize = 0;
    if (data.len == 0) return error.Malformed;
    while (at < data.len) {
        const len = data[at];
        if (len > 32) return error.Malformed;
        const octets: usize = (len + 7) / 8;
        if (data.len - at - 1 < octets + 4) return error.Malformed;
        var to: Address = .zero;
        @memcpy(to.bytes[0..octets], data[at + 1 ..][0..octets]);
        if (count == out.len) return error.Malformed;
        out[count] = .{ .to = .of(to, @intCast(len)), .via = .{ .bytes = data[at + 1 + octets ..][0..4].* } };
        count += 1;
        at += 1 + octets + 4;
    }
    return out[0..count];
}

pub fn writeRoute(r: Route, out: *[9]u8) []const u8 {
    const octets: usize = (@as(usize, r.to.len) + 7) / 8;
    out[0] = r.to.len;
    @memcpy(out[1..][0..octets], r.to.base.bytes[0..octets]);
    @memcpy(out[1 + octets ..][0..4], &r.via.bytes);
    return out[0 .. 5 + octets];
}
