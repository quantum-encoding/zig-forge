//! Key establishment against a TLS 1.3 server in the same process. chronyd is the outside
//! check: tools/chrony_nts_query.py.

const std = @import("std");
const tls = @import("zig_tls");
const ke = @import("ke.zig");
const nts = @import("nts.zig");
const chains = @import("test_chains");
const keys = @import("test_keys");
const testing = std.testing;

const now = 1_800_000_000;

/// The client's transport: whatever it sends goes straight into a server, whose answers it
/// then receives.
const Loopback = struct {
    server: *tls.Connection,
    answer: []const u8,
    answered: bool = false,
    hang_up: bool = false,
    request: std.ArrayListUnmanaged(u8) = .empty,

    pub fn recv(l: *Loopback, buf: []u8) !usize {
        const out = l.server.pendingOutput();
        const n = @min(buf.len, out.len);
        @memcpy(buf[0..n], out[0..n]);
        l.server.outputSent(n);
        return n;
    }

    pub fn sendAll(l: *Loopback, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len != 0) {
            const n = l.server.recv(rest) catch return; // its alert is in its output
            if (n == 0) return error.Stuck;
            rest = rest[n..];
            var buf: [256]u8 = undefined;
            const got = l.server.read(&buf) catch return;
            try l.request.appendSlice(testing.allocator, buf[0..got]);
        }
        if (l.request.items.len >= nts.request.len and !l.answered) {
            l.answered = true;
            // In two records, so the client has to put them together.
            var left = l.answer;
            while (left.len != 0) left = left[try l.server.write(left[0..@min(left.len, @max(l.answer.len / 2, 1), 16000)])..];
            if (l.hang_up) l.server.close();
        }
    }
};

fn run(answer: []const u8, options: struct { alpn: []const u8 = nts.alpn, host: []const u8 = "good.test", root: []const u8 = chains.root, hang_up: bool = false, now: i64 = now }) !void {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var chain: [2][]const u8 = undefined;
    for (&chain, [_][]const u8{ chains.good_ed25519, chains.intermediate }) |*c, pem| {
        var it = try tls.credentials.PemIterator.init(pem);
        c.* = try (try it.next()).?.decode(a);
    }
    const server_config: tls.Config = .{
        .entropy = tls.system.entropy,
        .credentials = &.{.{ .chain = &chain, .key = try tls.credentials.keyFromPem(a, keys.ed25519) }},
        .alpn = &.{options.alpn},
    };
    var server = try tls.Connection.init(gpa, &server_config, .{});
    defer server.deinit();
    var roots: tls.trust.Bundle = .empty;
    defer roots.deinit(gpa);
    try tls.trust.addRootsFromPem(gpa, &roots, options.root, now);
    var loop: Loopback = .{ .server = &server, .answer = answer, .hang_up = options.hang_up };
    defer loop.request.deinit(gpa);

    var e = try ke.establish(gpa, &loop, .{ .host = options.host, .roots = &roots, .now = options.now });
    defer e.wipe();
    try testing.expectEqualSlices(u8, &nts.request, loop.request.items);
    // The server's end of the exporter must give the same two keys, in these roles.
    var want: nts.Key = undefined;
    try server.hs.exportKeyingMaterial("EXPORTER-network-time-security", &.{ 0, 0, 0, 15, 0 }, &want);
    try testing.expectEqualSlices(u8, &want, &e.session.c2s);
    try server.hs.exportKeyingMaterial("EXPORTER-network-time-security", &.{ 0, 0, 0, 15, 1 }, &want);
    try testing.expectEqualSlices(u8, &want, &e.session.s2c);
    try testing.expectEqual(1, e.session.count);
    try testing.expectEqualStrings("ntp.example", e.host().?);
    try testing.expectEqual(4123, e.port.?);
    try testing.expect(server.peerClosed());
}

const good_answer = "\x80\x01\x00\x02\x00\x00" ++ "\x80\x04\x00\x02\x00\x0f" ++ "\x00\x05\x00\x10sixteen byte cky" ++
    "\x00\x06\x00\x0bntp.example" ++ "\x00\x07\x00\x02\x10\x1b" ++ "\x80\x00\x00\x00";

test "keys, cookies, server and port from a whole exchange" {
    try run(good_answer, .{});
}

test "no keys from a server that is not the right one, or does not speak NTS" {
    try testing.expectError(error.CertificateNameMismatch, run(good_answer, .{ .host = "other.test" }));
    try testing.expectError(error.UnknownCa, run(good_answer, .{ .root = chains.other_root }));
    try testing.expectError(error.CertificateExpired, run(good_answer, .{ .now = 32_000_000_000 }));
    // The server's own no_application_protocol alert.
    try testing.expectError(error.PeerAlert, run(good_answer, .{ .alpn = "h2" }));
}

test "answers that end early or say no" {
    try testing.expectError(error.Incomplete, run(good_answer[0 .. good_answer.len - 4], .{ .hang_up = true }));
    try testing.expectError(error.Truncated, run(good_answer[0 .. good_answer.len - 4], .{}));
    try testing.expectError(error.ServerError, run("\x80\x02\x00\x02\x00\x01\x80\x00\x00\x00", .{}));
}

test "an answer without end is given up" {
    // Records a client does not know and may ignore, for longer than any answer may be.
    var endless: [17][4096]u8 = @splat(@splat(0));
    for (&endless) |*record| record[0..4].* = "\x00\x63\x0f\xfc".*;
    try testing.expectError(error.ResponseTooLong, run(std.mem.sliceAsBytes(&endless), .{}));
}
