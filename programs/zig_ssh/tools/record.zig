//! zig-ssh-record client|server PORT METHOD CIPHER OUT
//!
//! Connects to an OpenSSH server, or takes one connection from an OpenSSH client, on 127.0.0.1,
//! with keys made from fixed randomness, and writes down what OpenSSH sent.

const std = @import("std");
const ssh = @import("zig_ssh");
const helpers = @import("testing");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 6) return error.Usage;
    const role = std.meta.stringToEnum(ssh.transport.Role, args[1]) orelse return error.Usage;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(try std.fmt.parseInt(u16, args[2], 10)) };
    const method = ssh.kex.Method.fromName(args[3]) orelse return error.Usage;
    const cipher = ssh.cipher.Cipher.fromName(args[4]) orelse return error.Usage;

    var stream = if (role == .client) try address.connect(init.io, .{ .mode = .stream }) else accepted: {
        var listener = try address.listen(init.io, .{ .reuse_address = true });
        defer listener.deinit(init.io);
        break :accepted try listener.accept(init.io);
    };
    defer stream.close(init.io);
    const fd = stream.socket.handle;

    var random: helpers.Prng = .{ .seed = 3 };
    const host: ssh.keys.PrivateKey = try .fromSeed(helpers.recorded_host_seed);
    var t: ssh.Transport = try .init(init.gpa, role, .{
        .entropy = random.entropy(),
        .methods = &.{method},
        .ciphers = &.{cipher},
        .host_key = if (role == .server) host.signer() else null,
    });
    defer t.deinit();
    var script: helpers.Script = .{ .t = &t };
    var recording: std.ArrayList(u8) = .empty;
    defer recording.deinit(init.gpa);
    while (!script.accepted) {
        while (!script.accepted) try script.onEvent(try t.next() orelse break);
        const out = t.pendingOutput();
        try ssh.system.writeAll(fd, out);
        t.sent(out.len);
        if (script.accepted) break;
        const room = t.recvBuffer();
        const n = try ssh.system.read(fd, room);
        if (n == 0) return error.Eof;
        try recording.appendSlice(init.gpa, room[0..n]);
        t.received(n);
    }
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[5], .data = recording.items });
    if (script.host_key) |k| std.debug.print("{s} {s}\n", .{ t.peerVersion(), k.fingerprint() });
}
