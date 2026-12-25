//! QUIC echo peer for interop runs (interop/run.py): raw streams under the ALPN "echo", no
//! HTTP. The server echoes every bidirectional stream; the client sends `streams` streams of
//! `size` bytes, and exits 0 only when each came back unchanged.
//!
//!     echo server <port> [retry] [certs: leaf.pem key.pem]
//!     echo client <ip> <port> <streams> <size> [update]
//!
//! SSLKEYLOGFILE, when set, gets the TLS secrets.
const std = @import("std");
const quic = @import("zig_quic");
const certs = @import("test_certs");
const tls = quic.tls;

const alpn = [_][]const u8{"echo"};

const Log = struct {
    io: std.Io,
    file: std.Io.File,
    pos: u64 = 0,

    fn write(ctx: ?*anyopaque, label: []const u8, random: *const [32]u8, secret: []const u8) void {
        const log: *Log = @ptrCast(@alignCast(ctx.?));
        var buf: [300]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s} {x} {x}\n", .{ label, random, secret }) catch return;
        log.file.writePositionalAll(log.io, line, log.pos) catch return;
        log.pos += line.len;
    }
};

fn usage() noreturn {
    std.debug.print("usage: echo server <port> [retry] | echo client <ip> <port> <streams> <size> [update]\n", .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) usage();

    var reset_key: [32]u8 = undefined;
    tls.system.entropy.fill(&reset_key);
    var config: quic.Config = .{ .entropy = tls.system.entropy, .reset_key = reset_key, .max_datagram = 1400 };
    var log: Log = undefined;
    if (init.environ_map.get("SSLKEYLOGFILE")) |path| {
        log = .{ .io = init.io, .file = try std.Io.Dir.cwd().createFile(init.io, path, .{ .truncate = true }) };
        config.key_log = .{ .ctx = &log, .writeFn = Log.write };
    }
    if (std.mem.eql(u8, args[1], "server")) {
        return server(init.gpa, &config, try std.fmt.parseInt(u16, args[2], 10), args.len > 3);
    }
    if (args.len < 6) usage();
    const to = quic.udp.parseAddress(args[2], try std.fmt.parseInt(u16, args[3], 10)) orelse usage();
    const unix = std.Io.Timestamp.now(init.io, .real).toSeconds();
    try client(init.gpa, &config, args[2], to, unix, try std.fmt.parseInt(usize, args[4], 10), try std.fmt.parseInt(usize, args[5], 10), args.len > 6);
}

fn server(gpa: std.mem.Allocator, config: *const quic.Config, port: u16, retry: bool) !void {
    var credential = [_]tls.Credential{try .fromPem(gpa, certs.leaf, certs.leaf_key)};
    defer credential[0].deinit(gpa);
    const tls_config: tls.Config = .{ .entropy = config.entropy, .credentials = &credential, .alpn = &alpn };
    var token_key: [32]u8 = undefined;
    config.entropy.fill(&token_key);
    var ep: quic.Endpoint = .init(gpa, .{
        .config = config,
        .tls = &tls_config,
        .token_key = token_key,
        .retry_above = if (retry) 0 else 256,
    });
    defer ep.deinit();
    const socket: quic.udp.Socket = try .open(.{ .ip = @splat(0), .port = port });
    defer socket.close();
    std.debug.print("listening\n", .{});

    // Echoed bytes the send buffer had no room for, per connection and stream.
    const Key = struct { conn: *quic.Connection, id: u64 };
    var stalled: std.AutoHashMapUnmanaged(Key, void) = .empty;
    defer stalled.deinit(gpa);
    var buf: [65536]u8 = undefined;
    while (true) {
        while (socket.receive(&buf)) |d| ep.receive(quic.udp.now(), d.from, d.bytes);
        ep.onTimeout(quic.udp.now());
        while (ep.nextEvent()) |e| switch (e.event) {
            .readable, .writable => |id| try echo(e.connection, id),
            .closed => |c| std.debug.print("closed: {t} code {x} {s}\n", .{ c.reason, c.code, c.text() }),
            else => {},
        };
        while (ep.poll(quic.udp.now(), &buf)) |d| socket.send(d.to, d.bytes);
        socket.wait(ep.deadline(quic.udp.now()));
    }
}

/// Copy only what can be sent on, so that flow control pushes back on the sender.
fn echo(c: *quic.Connection, id: u64) !void {
    if (quic.stream.direction(id) != .bidi) return;
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const room = c.writeRoom(id) catch return;
        if (room == 0) return;
        switch (c.read(id, buf[0..@min(room, buf.len)]) catch return) {
            .data => |n| {
                if (n == 0) return;
                std.debug.assert(try c.write(id, buf[0..n]) == n);
            },
            .end => return c.finishStream(id),
            .reset => |code| return c.resetStream(id, code),
        }
    }
}

const Transfer = struct { sent: usize = 0, got: usize = 0, done: bool = false };

/// Byte `i` of stream `id`.
fn pattern(id: u64, i: usize) u8 {
    return @truncate((i *% 31) ^ (i >> 8) ^ id);
}

fn client(gpa: std.mem.Allocator, config: *const quic.Config, name: []const u8, to: quic.Address, unix: i64, count: usize, size: usize, update: bool) !void {
    var roots: std.crypto.Certificate.Bundle = .empty;
    defer roots.deinit(gpa);
    try quic.pem.addRoots(gpa, &roots, certs.root, unix);
    const tls_config: quic.tls_client.Config = .{
        .entropy = config.entropy,
        .server_name = name,
        .alpn = &alpn,
        .roots = &roots,
        .unix_seconds = unix,
    };
    const socket: quic.udp.Socket = try .open(.{ .ip = quic.udp.parseAddress("0.0.0.0", 0).?.ip, .port = 0 });
    defer socket.close();
    const c: *quic.Connection = try .initClient(gpa, .{ .config = config, .tls = &tls_config, .server = to, .now = quic.udp.now() });
    defer c.destroy();

    var transfers: std.AutoArrayHashMapUnmanaged(u64, Transfer) = .empty;
    defer transfers.deinit(gpa);
    var finished: usize = 0;
    var updated = !update;
    var bad = false;
    var buf: [65536]u8 = undefined;
    while (!c.isDone()) {
        while (socket.receive(&buf)) |d| c.receive(quic.udp.now(), d.from, d.bytes);
        c.onTimeout(quic.udp.now());
        while (c.nextEvent()) |e| switch (e) {
            .connected, .streams_available => while (transfers.count() < count) {
                const id = c.open(.bidi) catch break;
                try transfers.put(gpa, id, .{});
                try pump(c, id, transfers.getPtr(id).?, size);
            },
            .writable => |id| try pump(c, id, transfers.getPtr(id).?, size),
            .readable => |id| {
                const t = transfers.getPtr(id).?;
                while (true) switch (try c.read(id, &buf)) {
                    .data => |n| {
                        if (n == 0) break;
                        for (buf[0..n], t.got..) |b, i| if (b != pattern(id, i)) {
                            bad = true;
                        };
                        t.got += n;
                    },
                    .end => {
                        if (t.got != size) bad = true;
                        t.done = true;
                        finished += 1;
                        break;
                    },
                    .reset => {
                        bad = true;
                        finished += 1;
                        break;
                    },
                };
            },
            .stopped => bad = true,
            .closed => |x| if (x.reason != .local or x.code != 0) {
                std.debug.print("closed: {t} code {x} {s}\n", .{ x.reason, x.code, x.text() });
                std.process.exit(1);
            },
        };
        if (!updated) updated = c.updateKeys(quic.udp.now());
        if (finished == count) c.close(quic.udp.now(), 0, "done");
        while (c.poll(quic.udp.now(), &buf)) |d| socket.send(d.to, d.bytes);
        if (finished == count) break;
        socket.wait(c.deadline(quic.udp.now()));
    }
    if (bad or finished != count or !updated) {
        std.debug.print("FAILED: finished {d}/{d} bad {} updated {}\n", .{ finished, count, bad, updated });
        std.process.exit(1);
    }
    std.debug.print("ok: {d} streams of {d} bytes\n", .{ count, size });
}

fn pump(c: *quic.Connection, id: u64, t: *Transfer, size: usize) !void {
    var buf: [16 * 1024]u8 = undefined;
    while (t.sent < size) {
        const n = @min(buf.len, size - t.sent);
        for (buf[0..n], t.sent..) |*b, i| b.* = pattern(id, i);
        const took = try c.write(id, buf[0..n]);
        t.sent += took;
        if (took < n) return;
    }
    try c.finishStream(id);
}
