//! NTS key establishment (RFC 8915 section 4) over a TLS 1.3 connection: from a connected
//! transport to the keys and cookies of an `nts.Session`.

const std = @import("std");
const tls = @import("zig_tls");
const nts = @import("nts.zig");

pub const Options = struct {
    /// The name the server's certificate must be for.
    host: []const u8,
    roots: *const tls.trust.Bundle,
    /// Unix seconds, for certificate validity.
    now: i64,
    entropy: tls.Entropy = tls.system.entropy,
};

pub const Established = struct {
    session: nts.Session,
    /// Where to ask for the time when it is not the machine that established the keys.
    host_buf: [253]u8 = undefined,
    host_len: u8 = 0,
    port: ?u16 = null,

    pub fn host(e: *const Established) ?[]const u8 {
        return if (e.host_len == 0) null else e.host_buf[0..e.host_len];
    }

    pub fn wipe(e: *Established) void {
        std.crypto.secureZero(u8, &e.session.c2s);
        std.crypto.secureZero(u8, &e.session.s2c);
    }
};

/// `transport` as for `tls.ClientStream`. It must bound the time all of this may take: nothing
/// here does.
pub fn establish(gpa: std.mem.Allocator, transport: anytype, options: Options) !Established {
    const config: tls.ClientConfig = .{
        .entropy = options.entropy,
        .server_name = options.host,
        .trust = .{ .roots = options.roots },
        .now = options.now,
        .alpn = &.{nts.alpn},
    };
    var conn = try tls.ClientConnection.init(gpa, &config, .{});
    defer conn.deinit();
    const stream = tls.ClientStream(@TypeOf(transport.*)).init(&conn, transport);
    try stream.handshake(null);
    try stream.writeAll(&nts.request);

    const buf = try gpa.alloc(u8, nts.max_response);
    defer gpa.free(buf);
    var len: usize = 0;
    const response = while (true) {
        if (len == buf.len) return error.ResponseTooLong;
        const n = try stream.read(buf[len..]);
        if (n == 0) return error.Incomplete;
        len += n;
        break nts.parseResponse(buf[0..len]) catch |e| if (e == error.Incomplete) continue else return e;
    };

    var c2s: nts.Key = undefined;
    var s2c: nts.Key = undefined;
    defer {
        std.crypto.secureZero(u8, &c2s);
        std.crypto.secureZero(u8, &s2c);
    }
    try conn.hs.exportKeyingMaterial(nts.exporter_label, &nts.exporterContext(.client_to_server), &c2s);
    try conn.hs.exportKeyingMaterial(nts.exporter_label, &nts.exporterContext(.server_to_client), &s2c);
    var out: Established = .{ .session = .init(c2s, s2c, &response), .port = response.port };
    if (response.server) |h| { // points into `buf`; parseResponse bounded it
        @memcpy(out.host_buf[0..h.len], h);
        out.host_len = @intCast(h.len);
    }
    stream.close() catch {}; // everything needed has arrived
    return out;
}
