//! What tools/compare_smtpd.py talks to: a receiver on the loopback interface that writes every
//! message, with its envelope as JSON in the first line, to a file in a directory.
//!
//!     zig-mail-smtpd <port> <directory> <chain.pem> <key.pem> <connections>

const std = @import("std");
const mail = @import("zig_mail");
const tls = @import("zig_tls");
const SecureServer = @import("zig_mail_tls").SecureServer;
const smtpd = mail.smtp_server;

const Store = struct {
    io: std.Io,
    dir: std.Io.Dir,
    n: usize = 0,

    fn recipient(_: *anyopaque, _: *const smtpd.Session, address: []const u8) ?smtpd.Refusal {
        return if (std.ascii.endsWithIgnoreCase(address, "@z.example")) null else .{ .code = 550, .text = "5.7.1 not here" };
    }

    fn message(ctx: *anyopaque, s: *const smtpd.Session, e: smtpd.Envelope, bytes: []const u8) ?smtpd.Refusal {
        const st: *Store = @ptrCast(@alignCast(ctx));
        st.write(s, e, bytes) catch return .{ .code = 451, .text = "4.3.0 cannot store it" };
        return null;
    }

    fn write(st: *Store, s: *const smtpd.Session, e: smtpd.Envelope, bytes: []const u8) !void {
        var name: [32]u8 = undefined;
        const file = try st.dir.createFile(st.io, try std.fmt.bufPrint(&name, "{d}", .{st.n}), .{ .exclusive = true });
        defer file.close(st.io);
        st.n += 1;
        var buf: [4096]u8 = undefined;
        var w = file.writerStreaming(st.io, &buf);
        try std.json.Stringify.value(.{ .from = e.from, .to = e.to, .helo = s.helo(), .secure = s.isSecure() }, .{}, &w.interface);
        try w.interface.writeByte('\n');
        try w.interface.writeAll(bytes);
        try w.interface.flush();
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(a);
    _ = args.next();
    const port = try std.fmt.parseInt(u16, args.next().?, 10);
    var store: Store = .{ .io = init.io, .dir = try std.Io.Dir.cwd().openDir(init.io, args.next().?, .{}) };
    const cwd = std.Io.Dir.cwd();
    const chain = try cwd.readFileAlloc(init.io, args.next().?, a, .limited(1 << 20));
    const key = try cwd.readFileAlloc(init.io, args.next().?, a, .limited(1 << 20));
    const connections = try std.fmt.parseInt(usize, args.next().?, 10);
    var credential = try tls.Credential.fromPem(init.gpa, chain, key);
    defer credential.deinit(init.gpa);
    const config: tls.Config = .{ .entropy = tls.system.entropy, .clock = tls.system.clock, .credentials = &.{credential} };

    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", port);
    var server = try address.listen(init.io, .{ .reuse_address = true });
    defer server.deinit(init.io);
    std.debug.print("listening\n", .{});
    for (0..connections) |_| {
        const stream = try server.accept(init.io);
        defer stream.close(init.io);
        const timeout: std.posix.timeval = .{ .sec = 10, .usec = 0 };
        try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
        var socket: tls.system.Socket = .{ .fd = stream.socket.handle };
        const plain: mail.Transport = .{ .ctx = &socket, .recvFn = recv, .sendFn = send };
        var s: smtpd.Session = .init(init.gpa, &.{ .name = "mx.z.example", .starttls = true, .max_message = 1 << 20 }, .{ .ctx = &store, .recipientFn = Store.recipient, .messageFn = Store.message }, plain);
        defer s.deinit();
        if ((s.run() catch continue) != .start_tls) continue;
        var secure: SecureServer = undefined;
        secure.open(init.gpa, plain, &config, null) catch continue;
        defer secure.deinit();
        s.secured(try secure.transport());
        _ = s.run() catch continue;
    }
}

fn recv(ctx: *anyopaque, buf: []u8) error{TransportFailed}!usize {
    const s: *tls.system.Socket = @ptrCast(@alignCast(ctx));
    return s.recv(buf) catch return error.TransportFailed;
}

fn send(ctx: *anyopaque, bytes: []const u8) error{TransportFailed}!void {
    const s: *tls.system.Socket = @ptrCast(@alignCast(ctx));
    return s.sendAll(bytes) catch return error.TransportFailed;
}
