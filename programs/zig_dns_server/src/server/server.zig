//! The authoritative server: what is answered to a query, over UDP here and over streams by
//! `transport/dot.zig`.
//!
//! Over UDP the sender's address may be forged, so what goes back is small (`max_udp`), ANY
//! gets one set of records (RFC 8482), and one network gets a limited number of answers.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const posix = std.posix;
const types = @import("../protocol/types.zig");
const parser = @import("../protocol/parser.zig");
const zone_mod = @import("../zones/zone.zig");
const dot = @import("../transport/dot.zig");

pub fn createSocket(sock_type: u32) !posix.fd_t {
    switch (builtin.os.tag) {
        .linux => {
            const result = linux.socket(linux.AF.INET, sock_type, 0);
            if (@as(isize, @bitCast(result)) < 0) return error.SocketCreationFailed;
            return @intCast(result);
        },
        else => {
            // macOS and others use std.c
            const fd = std.c.socket(std.c.AF.INET, sock_type, 0);
            if (fd < 0) return error.SocketCreationFailed;
            return fd;
        },
    }
}

pub fn bindSocket(sock: posix.fd_t, addr: *const posix.sockaddr.in) !void {
    switch (builtin.os.tag) {
        .linux => {
            const result = linux.bind(@intCast(sock), @ptrCast(addr), @sizeOf(posix.sockaddr.in));
            if (@as(isize, @bitCast(result)) < 0) return error.BindFailed;
        },
        else => {
            if (std.c.bind(sock, @ptrCast(addr), @sizeOf(posix.sockaddr.in)) < 0) return error.BindFailed;
        },
    }
}

pub fn listenSocket(sock: posix.fd_t, backlog: u31) !void {
    switch (builtin.os.tag) {
        .linux => {
            const result = linux.listen(@intCast(sock), backlog);
            if (@as(isize, @bitCast(result)) < 0) return error.ListenFailed;
        },
        else => {
            if (std.c.listen(sock, backlog) < 0) return error.ListenFailed;
        },
    }
}

pub fn setsockoptReuseAddr(sock: posix.fd_t) void {
    const enable: c_int = 1;
    switch (builtin.os.tag) {
        .linux => {
            _ = linux.setsockopt(
                @intCast(sock),
                linux.SOL.SOCKET,
                linux.SO.REUSEADDR,
                std.mem.asBytes(&enable),
                @sizeOf(c_int),
            );
        },
        else => {
            _ = std.c.setsockopt(
                sock,
                std.c.SOL.SOCKET,
                std.c.SO.REUSEADDR,
                std.mem.asBytes(&enable),
                @sizeOf(c_int),
            );
        },
    }
}

fn recvFrom(sock: posix.fd_t, buf: []u8, addr: *posix.sockaddr, addr_len: *posix.socklen_t) !usize {
    switch (builtin.os.tag) {
        .linux => {
            const result = linux.recvfrom(@intCast(sock), buf.ptr, buf.len, 0, @ptrCast(@alignCast(addr)), addr_len);
            const n: isize = @bitCast(result);
            if (n < 0) return error.RecvFailed;
            return @intCast(result);
        },
        else => {
            const result = std.c.recvfrom(sock, buf.ptr, buf.len, 0, @ptrCast(addr), addr_len);
            if (result < 0) return error.RecvFailed;
            return @intCast(result);
        },
    }
}

fn sendTo(sock: posix.fd_t, data: []const u8, addr: *const posix.sockaddr, addr_len: posix.socklen_t) !usize {
    switch (builtin.os.tag) {
        .linux => {
            const result = linux.sendto(@intCast(sock), data.ptr, data.len, 0, @ptrCast(@alignCast(addr)), addr_len);
            const n: isize = @bitCast(result);
            if (n < 0) return error.SendFailed;
            return @intCast(result);
        },
        else => {
            const result = std.c.sendto(sock, data.ptr, data.len, 0, @ptrCast(addr), addr_len);
            if (result < 0) return error.SendFailed;
            return @intCast(result);
        },
    }
}

const Name = types.Name;
const RecordType = types.RecordType;
const Rcode = types.Rcode;
const Builder = parser.Builder;
const Zone = zone_mod.Zone;
const ZoneStore = zone_mod.ZoneStore;

pub fn parseAddr(addr_str: []const u8, port: u16) !std.posix.sockaddr.in {
    return .{
        .family = std.posix.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast(zone_mod.parseIPv4(addr_str) catch return error.InvalidAddress),
        .zero = @splat(0),
    };
}

pub const Config = struct {
    /// An IPv4 address, for UDP and TCP.
    listen_addr: []const u8 = "0.0.0.0",
    port: u16 = 53,
    /// Without TCP, answers that are too long for UDP cannot be had. 0 is off.
    tcp_port: u16 = 53,
    /// UDP answers in a second to one network (/24). Beyond it, half of them only say "ask
    /// over TCP", which a forged sender cannot, and half are not sent. 0 is no limit.
    rate_limit: u32 = 100,
};

/// The most in one UDP answer, whatever the client would take: more may come in fragments
/// (RFC 9715).
pub const max_udp = 1232;
const max_chain = 8;

// ── Answers ──

const Edns = struct { size: u16, dnssec_ok: bool, version: u8 };

const Query = struct {
    id: u16,
    opcode: u4,
    rd: bool,
    cd: bool,
    question: ?types.Question = null,
    edns: ?Edns = null,
};

pub const QueryHandler = struct {
    /// Only read, so any number of threads may ask.
    zones: *const ZoneStore,

    pub fn init(zones: *const ZoneStore) QueryHandler {
        return .{ .zones = zones };
    }

    /// The answer to one message, or nothing if it deserves none: what is itself an answer
    /// gets none, or two servers could go on for ever.
    pub fn answer(self: *const QueryHandler, message: []const u8, out: []u8, over: enum { udp, stream }) []const u8 {
        if (message.len < 12 or message[2] & 0x80 != 0) return "";
        var query: Query = undefined;
        const rcode: ?Rcode = if (read(message, &query)) null else |e| switch (e) {
            error.NotImplemented => .not_implemented,
            else => .format_error,
        };
        const limit: usize = @min(out.len, switch (over) {
            .stream => parser.MAX_MESSAGE_SIZE,
            .udp => if (query.edns) |e| std.math.clamp(e.size, 512, max_udp) else 512,
        });
        var reply: Reply = Reply.init(out[0..limit], &query) catch return "";
        if (rcode) |r| {
            reply.rcode = r;
        } else if (query.edns != null and query.edns.?.version != 0) {
            reply.bad_version = true;
        } else self.look(&query, &reply);
        return reply.finish() catch "";
    }

    /// For streams.
    pub fn handleQuery(self: *const QueryHandler, message: []const u8, out: []u8) !usize {
        return self.answer(message, out, .stream).len;
    }

    /// Leaves in `query` as much as it could read.
    fn read(message: []const u8, query: *Query) !void {
        var p: parser.Parser = .init(message);
        const h = try p.parseHeader();
        query.* = .{ .id = h.id, .opcode = h.flags.opcode, .rd = h.flags.rd, .cd = h.flags.cd };
        if (h.flags.opcode != 0) return error.NotImplemented;
        if (h.qd_count != 1 or h.an_count != 0 or h.ns_count != 0) return error.InvalidQuestion;
        query.question = try p.parseQuestion();
        for (0..h.ar_count) |_| {
            const at = p.pos;
            try p.skipName();
            const rr = p.pos;
            if (message.len - rr < 10) return error.InvalidRecord;
            const len = std.mem.readInt(u16, message[rr + 8 ..][0..2], .big);
            if (message.len - rr - 10 < len) return error.InvalidRecord;
            p.pos = rr + 10 + len;
            if (std.mem.readInt(u16, message[rr..][0..2], .big) != @intFromEnum(RecordType.OPT)) continue;
            if (query.edns != null or message[at] != 0) return error.InvalidRecord;
            query.edns = .{
                .size = std.mem.readInt(u16, message[rr + 2 ..][0..2], .big),
                .version = message[rr + 5],
                .dnssec_ok = message[rr + 6] & 0x80 != 0,
            };
        }
        if (p.pos != message.len) return error.InvalidRecord;
    }

    fn look(self: *const QueryHandler, query: *const Query, reply: *Reply) void {
        const q = &query.question.?;
        // Transfers, and types that are no records (RFC 6895 section 3.1).
        const n = @intFromEnum(q.qtype);
        if (q.qclass != .IN or n == 0 or n == 41 or (n >= 128 and n < 255)) {
            reply.rcode = if (n == 0 or n == 41) .format_error else .refused;
            return;
        }
        const zone = self.zones.findZone(&q.name, q.qtype == .DS) orelse {
            reply.rcode = .refused;
            return;
        };
        var name = q.name;
        for (0..max_chain) |_| {
            const found = zone.find(&name, q.qtype == .DS);
            const node: zone_mod.Node = switch (found) {
                .cut => |cut| {
                    reply.authoritative = reply.answers != 0;
                    return reply.refer(zone, &cut);
                },
                .missing => {
                    reply.authoritative = true;
                    reply.rcode = .name_error;
                    return reply.deny(zone);
                },
                .node, .wildcard => |node| node,
            };
            reply.authoritative = true;
            const wanted: RecordType = if (q.qtype == .ANY and node.len != 0) zone.records.items[node[0]].rtype else q.qtype;
            if (zone.has(node, wanted)) return reply.set(zone, node, wanted, &name, .answer);
            if (!zone.has(node, .CNAME)) return reply.deny(zone);
            reply.set(zone, node, .CNAME, &name, .answer);
            const target = for (node) |i| {
                const r = &zone.records.items[i];
                if (r.rtype == .CNAME) break Name.fromWire(r.data()).?;
            } else unreachable;
            // The rest is another's to say.
            if (reply.truncated or !target.isSubdomainOf(&zone.origin)) return;
            name = target;
        }
    }
};

/// A message being written, whose sets of records are in it whole or not at all.
const Reply = struct {
    query: *const Query,
    builder: Builder,
    rcode: Rcode = .no_error,
    bad_version: bool = false,
    authoritative: bool = false,
    truncated: bool = false,
    answers: u16 = 0,
    authority: u16 = 0,
    additional: u16 = 0,

    const opt_len = 11;
    const Section = enum { answer, authority, additional };

    fn init(out: []u8, query: *const Query) !Reply {
        std.debug.assert(out.len >= 512);
        var self: Reply = .{ .query = query, .builder = .init(out[0 .. out.len - opt_len]) };
        self.builder.pos = 12;
        if (query.question) |q| try self.builder.writeQuestion(q);
        return self;
    }

    fn set(self: *Reply, zone: *const Zone, node: zone_mod.Node, rtype: RecordType, owner: *const Name, section: Section) void {
        if (self.truncated) return;
        const pos = self.builder.pos;
        const names = self.builder.compression.count;
        var n: u16 = 0;
        for (node) |i| {
            const record = &zone.records.items[i];
            if (record.rtype != rtype) continue;
            var rr = record.toResourceRecord();
            rr.name = owner.*;
            self.builder.writeRecord(rr) catch {
                self.builder.pos = pos;
                self.builder.compression.count = names;
                self.truncated = true;
                return;
            };
            n += 1;
        }
        switch (section) {
            .answer => self.answers += n,
            .authority => self.authority += n,
            .additional => self.additional += n,
        }
    }

    /// "No" is kept as long as the SOA says (RFC 2308 section 3).
    fn deny(self: *Reply, zone: *const Zone) void {
        if (self.truncated) return;
        var rr = zone.getSOA() orelse return;
        rr.ttl = @min(rr.ttl, zone.soa.?.minimum);
        self.builder.writeRecord(rr) catch {
            self.truncated = true;
            return;
        };
        self.authority += 1;
    }

    /// The name servers of another zone, and their addresses if only we can tell them. If those
    /// don't fit, the client must know (RFC 9471).
    fn refer(self: *Reply, zone: *const Zone, cut: *const Name) void {
        const node = zone.index.get(cut.*).?.items;
        self.set(zone, node, .NS, cut, .authority);
        for (node) |i| {
            const r = &zone.records.items[i];
            if (r.rtype != .NS) continue;
            const server = Name.fromWire(r.data()).?;
            if (!server.isSubdomainOf(cut)) continue;
            const glue = zone.index.get(server) orelse continue;
            self.set(zone, glue.items, .A, &server, .additional);
            self.set(zone, glue.items, .AAAA, &server, .additional);
        }
    }

    fn finish(self: *Reply) ![]const u8 {
        const q = self.query;
        const buf = self.builder.buf.ptr[0 .. self.builder.buf.len + opt_len];
        var len = self.builder.pos;
        if (q.edns) |e| {
            // The upper bits of the response code are here, and BADVERS is 16.
            buf[len..][0..opt_len].* = .{ 0, 0, 41, max_udp >> 8, max_udp & 0xff, @intFromBool(self.bad_version), 0, if (e.dnssec_ok) 0x80 else 0, 0, 0, 0 };
            len += opt_len;
            self.additional += 1;
        }
        var head: Builder = .init(buf[0..12]);
        try head.writeHeader(.{
            .id = q.id,
            .flags = .{
                .qr = true,
                .opcode = q.opcode,
                .aa = self.authoritative,
                .tc = self.truncated,
                .rd = q.rd,
                .ra = false,
                .z = false,
                .ad = false,
                .cd = q.cd,
                .rcode = @intFromEnum(self.rcode),
            },
            .qd_count = @intFromBool(q.question != null),
            .an_count = self.answers,
            .ns_count = self.authority,
            .ar_count = self.additional,
        });
        return buf[0..len];
    }
};

/// Makes an answer one that only says "ask over TCP". No longer than the question was.
pub fn onlyTruncated(reply: []u8, query: []const u8) []const u8 {
    if (reply.len < 12) return "";
    reply[2] |= 0x02;
    @memset(reply[6..12], 0);
    var p: parser.Parser = .{ .data = reply, .pos = 12 };
    if (std.mem.readInt(u16, reply[4..6], .big) != 0) _ = p.parseQuestion() catch return "";
    return if (p.pos <= query.len) reply[0..p.pos] else "";
}

// ── UDP ──

/// Counts answers by network in a table of one size. Networks that share a place share its
/// limit; which do, nobody outside can tell.
pub const RateLimiter = struct {
    limit: u32,
    key: [16]u8,
    places: [1 << 14]Place = @splat(.{}),

    const Place = struct { second: u32 = 0, count: u32 = 0 };
    pub const Verdict = enum { send, truncate, drop };

    /// `key` is random.
    pub fn init(limit: u32, key: [16]u8) RateLimiter {
        return .{ .limit = limit, .key = key };
    }

    pub fn verdict(self: *RateLimiter, ip: [4]u8, second: u32) Verdict {
        if (self.limit == 0) return .send;
        const hash = std.crypto.auth.siphash.SipHash64(2, 4).toInt(ip[0..3], &self.key);
        const place = &self.places[@intCast(hash % self.places.len)];
        if (place.second != second) place.* = .{ .second = second };
        place.count +|= 1;
        if (place.count <= self.limit) return .send;
        return if (place.count % 2 == 0) .truncate else .drop;
    }
};

/// Not to be moved between `start` and `deinit`.
pub const Server = struct {
    allocator: std.mem.Allocator,
    config: Config,
    handler: QueryHandler,
    udp_socket: ?std.posix.socket_t = null,
    tcp: ?dot.DoTServer = null,
    tcp_thread: ?std.Thread = null,
    limiter: RateLimiter,
    running: std.atomic.Value(bool) = .init(false),
    stats: Stats = .{},

    pub const Stats = struct {
        queries_received: std.atomic.Value(u64) = .init(0),
        queries_answered: std.atomic.Value(u64) = .init(0),
        /// Over the limit: told to use TCP, or not answered.
        queries_limited: std.atomic.Value(u64) = .init(0),
    };

    /// All zones are in the store by now.
    pub fn init(allocator: std.mem.Allocator, zones: *const ZoneStore, config: Config) Server {
        var key: [16]u8 = undefined;
        dot.tls.system.entropy.fill(&key);
        return .{
            .allocator = allocator,
            .config = config,
            .handler = .init(zones),
            .limiter = .init(config.rate_limit, key),
        };
    }

    pub fn deinit(self: *Server) void {
        self.stop();
        if (self.tcp_thread) |t| t.join();
        if (self.tcp) |*tcp| tcp.deinit();
        if (self.udp_socket) |sock| _ = std.c.close(sock);
    }

    /// Binds, and begins to answer over TCP.
    pub fn start(self: *Server) !void {
        const udp_sock = try createSocket(posix.SOCK.DGRAM);
        errdefer _ = std.c.close(udp_sock);
        const addr = try parseAddr(self.config.listen_addr, self.config.port);
        try bindSocket(udp_sock, &addr);

        if (self.config.tcp_port > 0) {
            self.tcp = .init(self.allocator, .{ .listen_addr = self.config.listen_addr, .port = self.config.tcp_port, .tls = null, .idle_timeout_ms = 10_000 }, &self.handler);
            errdefer {
                self.tcp.?.deinit();
                self.tcp = null;
            }
            try self.tcp.?.start();
            self.tcp_thread = try std.Thread.spawn(.{}, dot.DoTServer.run, .{&self.tcp.?});
        }
        self.udp_socket = udp_sock;
        self.running.store(true, .release);
    }

    /// Safe from a signal handler. `run` returns soon after.
    pub fn stop(self: *Server) void {
        self.running.store(false, .release);
        if (self.tcp) |*tcp| tcp.stop();
    }

    /// Answers over UDP until `stop`.
    pub fn run(self: *Server) !void {
        const sock = self.udp_socket orelse return error.NotStarted;
        var query: [parser.MAX_MESSAGE_SIZE]u8 = undefined;
        var out: [max_udp]u8 = undefined;
        while (self.running.load(.acquire)) {
            if (!dot.waitReadable(sock, 250)) continue;
            var from: posix.sockaddr.in = undefined;
            var from_len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
            const n = recvFrom(sock, &query, @ptrCast(&from), &from_len) catch continue;
            _ = self.stats.queries_received.fetchAdd(1, .monotonic);
            var reply = self.handler.answer(query[0..n], &out, .udp);
            if (reply.len == 0) continue;
            switch (self.limiter.verdict(@bitCast(from.addr), @truncate(dot.tls.system.clock.now() / 1000))) {
                .send => {},
                .truncate, .drop => |v| {
                    _ = self.stats.queries_limited.fetchAdd(1, .monotonic);
                    if (v == .drop) continue;
                    reply = onlyTruncated(out[0..reply.len], query[0..n]);
                    if (reply.len == 0) continue;
                },
            }
            _ = sendTo(sock, reply, @ptrCast(&from), from_len) catch continue;
            _ = self.stats.queries_answered.fetchAdd(1, .monotonic);
        }
    }
};

// ── Tests ──

const testing = std.testing;

const test_zone =
    \\$ORIGIN example.com.
    \\$TTL 3600
    \\@ SOA ns1 admin 1 2 3 4 300
    \\  NS ns1
    \\  MX 10 mx
    \\ns1 A 192.0.2.53
    \\www A 192.0.2.1
    \\www A 192.0.2.2
    \\c CNAME www
    \\out CNAME www.example.net.
    \\gone CNAME nothing
    \\loop CNAME loop2
    \\loop2 CNAME loop
    \\low CNAME a.sub
    \\*.w A 192.0.2.3
    \\deep.ent A 192.0.2.4
    \\sub NS ns.sub
    \\sub NS ns1
    \\sub DS 1 8 2 00
    \\ns.sub A 192.0.2.5
    \\huge TXT "0xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    \\huge TXT "1xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    \\huge TXT "2xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    \\huge TXT "3xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    \\huge TXT "4xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    \\huge TXT "5xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    \\huge TXT "6xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    \\huge TXT "7xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    \\big TXT "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789"
    \\big TXT "1123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789"
    \\big TXT "2123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789"
    \\big TXT "3123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789"
;

const Rig = struct {
    zones: ZoneStore,
    out: [parser.MAX_MESSAGE_SIZE]u8 = undefined,

    fn init() !Rig {
        var zones: ZoneStore = .init(testing.allocator);
        errdefer zones.deinit();
        var p: zone_mod.ZoneParser = .init(testing.allocator, .{});
        try zones.addZone(try p.parse(test_zone));
        return .{ .zones = zones };
    }

    fn ask(r: *Rig, message: []const u8, over: anytype) []const u8 {
        return QueryHandler.init(&r.zones).answer(message, &r.out, over);
    }
};

fn makeQuery(buf: []u8, name: []const u8, qtype: RecordType) ![]u8 {
    var b: Builder = .init(buf);
    var flags = std.mem.zeroes(@FieldType(types.Header, "flags"));
    flags.rd = true;
    try b.writeHeader(.{ .id = 0x1234, .flags = flags, .qd_count = 1, .an_count = 0, .ns_count = 0, .ar_count = 0 });
    try b.writeQuestion(.{ .name = try .fromString(name), .qtype = qtype, .qclass = .IN });
    return buf[0..b.pos];
}

test "answers of each kind" {
    var r: Rig = try .init();
    defer r.zones.deinit();
    const Want = struct { []const u8, RecordType, Rcode, bool, [3]u16 };
    for ([_]Want{
        .{ "WWW.example.com", .A, .no_error, true, .{ 2, 0, 0 } },
        .{ "www.example.com", .AAAA, .no_error, true, .{ 0, 1, 0 } },
        .{ "none.example.com", .A, .name_error, true, .{ 0, 1, 0 } },
        .{ "c.example.com", .A, .no_error, true, .{ 3, 0, 0 } },
        .{ "c.example.com", .CNAME, .no_error, true, .{ 1, 0, 0 } },
        .{ "c.example.com", .TXT, .no_error, true, .{ 1, 1, 0 } },
        .{ "out.example.com", .A, .no_error, true, .{ 1, 0, 0 } },
        // The code is that of the chain's end (RFC 6604).
        .{ "gone.example.com", .A, .name_error, true, .{ 1, 1, 0 } },
        .{ "loop.example.com", .A, .no_error, true, .{ max_chain, 0, 0 } },
        .{ "low.example.com", .A, .no_error, true, .{ 1, 2, 1 } },
        .{ "x.y.w.example.com", .A, .no_error, true, .{ 1, 0, 0 } },
        .{ "x.w.example.com", .TXT, .no_error, true, .{ 0, 1, 0 } },
        .{ "ent.example.com", .A, .no_error, true, .{ 0, 1, 0 } },
        .{ "sub.example.com", .A, .no_error, false, .{ 0, 2, 1 } },
        .{ "a.b.sub.example.com", .A, .no_error, false, .{ 0, 2, 1 } },
        .{ "sub.example.com", .DS, .no_error, true, .{ 1, 0, 0 } },
        .{ "example.com", .ANY, .no_error, true, .{ 1, 0, 0 } },
        .{ "example.net", .A, .refused, false, .{ 0, 0, 0 } },
        .{ "badexample.com", .A, .refused, false, .{ 0, 0, 0 } },
        .{ "example.com", .AXFR, .refused, false, .{ 0, 0, 0 } },
        .{ "example.com", .OPT, .format_error, false, .{ 0, 0, 0 } },
    }) |w| {
        errdefer std.debug.print("{s} {t}\n", .{ w[0], w[1] });
        var buf: [300]u8 = undefined;
        const reply = r.ask(try makeQuery(&buf, w[0], w[1]), .stream);
        const m = try parser.Message.parse(reply);
        try testing.expectEqual(0x1234, m.header.id);
        try testing.expect(m.header.flags.qr and !m.header.flags.tc and !m.header.flags.ra);
        try testing.expectEqual(w[2], @as(Rcode, @enumFromInt(m.header.flags.rcode)));
        try testing.expectEqual(w[3], m.header.flags.aa);
        try testing.expectEqual(w[4], [3]u16{ m.header.an_count, m.header.ns_count, m.header.ar_count });
        // "No" is for as long as the SOA's last field says.
        if (w[3] and w[4][1] == 1) try testing.expectEqual(300, m.authority[0].ttl);
    }
}

test "what gets no answer, or an error" {
    var r: Rig = try .init();
    defer r.zones.deinit();
    var buf: [600]u8 = undefined;
    const good = try makeQuery(&buf, "www.example.com", .A);
    const Case = struct { at: usize, byte: u8, rcode: ?Rcode };
    for ([_]Case{
        .{ .at = 2, .byte = 0x81, .rcode = null }, // an answer
        .{ .at = 2, .byte = 0x20, .rcode = .not_implemented }, // NOTIFY
        .{ .at = 5, .byte = 2, .rcode = .format_error },
        .{ .at = 5, .byte = 0, .rcode = .format_error },
        .{ .at = 7, .byte = 1, .rcode = .format_error },
        .{ .at = 9, .byte = 1, .rcode = .format_error },
        .{ .at = 11, .byte = 1, .rcode = .format_error },
        .{ .at = 12, .byte = 0xc0, .rcode = .format_error },
        .{ .at = good.len - 1, .byte = 3, .rcode = .refused }, // class CH
    }) |c| {
        const kept = good[c.at];
        defer good[c.at] = kept;
        good[c.at] = c.byte;
        const reply = r.ask(good, .udp);
        const rcode = c.rcode orelse {
            try testing.expectEqual(0, reply.len);
            continue;
        };
        try testing.expectEqual(@intFromEnum(rcode), reply[3] & 15);
        try testing.expectEqualStrings("\x12\x34", reply[0..2]);
        try testing.expect(reply.len <= good.len);
    }
    try testing.expectEqual(0, r.ask(good[0..11], .udp).len);
    try testing.expectEqual(1, r.ask(buf[0 .. good.len + 1], .udp)[3] & 15); // a byte too many
}

/// Adds an OPT record.
fn withEdns(buf: []u8, len: usize, size: u16, version: u8) []u8 {
    buf[11] = 1;
    buf[len..][0..11].* = .{ 0, 0, 41, @intCast(size >> 8), @truncate(size), 0, version, 0x80, 0, 0, 0 };
    return buf[0 .. len + 11];
}

test "sizes over UDP" {
    var r: Rig = try .init();
    defer r.zones.deinit();
    var buf: [300]u8 = undefined;
    const plain = try makeQuery(&buf, "big.example.com", .TXT);
    var reply = r.ask(plain, .udp);
    var m = try parser.Message.parse(reply);
    try testing.expect(m.header.flags.tc);
    try testing.expectEqual([2]u16{ 0, 0 }, [2]u16{ m.header.an_count, m.header.ar_count });
    try testing.expectEqual(plain.len, reply.len);

    const edns = withEdns(&buf, plain.len, 4096, 0);
    reply = r.ask(edns, .udp);
    m = try parser.Message.parse(reply);
    try testing.expect(!m.header.flags.tc);
    try testing.expectEqual([2]u16{ 4, 1 }, [2]u16{ m.header.an_count, m.header.ar_count });
    // Size 1232, DO as it came.
    try testing.expectEqualStrings("\x00\x00\x29\x04\xd0\x00\x00\x80\x00\x00\x00", reply[reply.len - 11 ..]);

    var small: [300]u8 = undefined;
    const huge = try makeQuery(&small, "huge.example.com", .TXT);
    reply = r.ask(withEdns(&small, huge.len, 4096, 0), .udp);
    try testing.expect(reply[2] & 2 != 0 and reply.len <= max_udp);

    // Less than 512 means 512 (RFC 6891 section 6.2.3), and the OPT has its place in that.
    reply = r.ask(withEdns(&buf, plain.len, 0, 0), .udp);
    try testing.expect(reply[2] & 2 != 0 and reply.len <= 512);
    reply = r.ask(withEdns(&buf, plain.len, 4096, 1), .udp);
    try testing.expectEqualStrings("\x01\x00\x80", reply[reply.len - 6 ..][0..3]); // BADVERS
    try testing.expectEqualStrings("\x00\x00\x00\x00", reply[6..10]);

    // Two of them, and one that is not at the root.
    const two = withEdns(&buf, plain.len, 4096, 0);
    @memcpy(buf[two.len..][0..11], buf[plain.len..][0..11]);
    buf[11] = 2;
    try testing.expectEqual(1, r.ask(buf[0 .. two.len + 11], .udp)[3] & 15);
}

test "two names of the greatest length in an SOA, in a query" {
    var r: Rig = try .init();
    defer r.zones.deinit();
    var buf: [1000]u8 = undefined;
    const q = try makeQuery(&buf, "www.example.com", .A);
    const long = "\x3f" ++ @as([63]u8, @splat('a')) ++ "\x3f" ++ @as([63]u8, @splat('a')) ++ "\x3f" ++ @as([63]u8, @splat('a')) ++ "\x3d" ++ @as([61]u8, @splat('a')) ++ "\x00";
    const pointer = [2]u8{ 0xc0 | @as(u8, @intCast(q.len >> 8)), @truncate(q.len) };
    const tail = long ++ "\x00\x10\x00\x01\x00\x00\x00\x00\x00\x00" ++ "\x00\x00\x06\x00\x01\x00\x00\x00\x00\x00\x18" ++ pointer ++ pointer ++ @as([20]u8, @splat(0));
    @memcpy(buf[q.len..][0..tail.len], tail);
    buf[11] = 2;
    const all = buf[0 .. q.len + tail.len];
    try testing.expectEqual(2, r.ask(all, .udp)[7]);
    const m = try parser.Message.parse(all);
    try testing.expectEqual(530, m.additional[1].rdlength);
    try testing.expectEqual(255, types.SOARecord.fromRdata(m.additional[1].rdataSlice()).?.rname.len);
}

test "RateLimiter" {
    const limiter = try testing.allocator.create(RateLimiter);
    defer testing.allocator.destroy(limiter);
    limiter.* = .init(5, @splat(7));
    for (0..5) |i| try testing.expectEqual(.send, limiter.verdict(.{ 192, 0, 2, @intCast(i) }, 9));
    try testing.expectEqual(.truncate, limiter.verdict(.{ 192, 0, 2, 99 }, 9));
    try testing.expectEqual(.drop, limiter.verdict(.{ 192, 0, 2, 100 }, 9));
    try testing.expectEqual(.send, limiter.verdict(.{ 192, 0, 3, 1 }, 9));
    try testing.expectEqual(.send, limiter.verdict(.{ 192, 0, 2, 1 }, 10));
    limiter.limit = 0;
    for (0..9) |_| try testing.expectEqual(.send, limiter.verdict(.{ 192, 0, 2, 1 }, 10));
}

test "over the limit, an answer is no longer than its question" {
    var r: Rig = try .init();
    defer r.zones.deinit();
    var buf: [300]u8 = undefined;
    const q = try makeQuery(&buf, "www.example.com", .A);
    const len = r.ask(q, .udp).len;
    const short = onlyTruncated(r.out[0..len], q);
    try testing.expectEqual(q.len, short.len);
    try testing.expect(short[2] & 2 != 0);
    try testing.expectEqual(0, (try parser.Message.parse(short)).header.an_count);
}
