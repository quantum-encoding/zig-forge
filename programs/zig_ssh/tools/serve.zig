//! A server for tests: OpenSSH and other clients log in to it (tools/interop.py). It starts no
//! programs; its commands are built in. For 127.0.0.1 and throwaway keys only.
//!
//! zig-ssh-serve HOST_KEY AUTHORIZED_KEY.pub PASSWORD: prints its port, then serves one
//! connection after another.

const std = @import("std");
const ssh = @import("zig_ssh");
const system = ssh.system;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    var host = try ssh.key_file.parse(init.gpa, try cwd.readFileAlloc(init.io, args[1], arena, .limited(1 << 16)), null);
    defer host.deinit(init.gpa);
    const authorized: ssh.keys.PublicKey = try .fromLine(try cwd.readFileAlloc(init.io, args[2], arena, .limited(1 << 16)));
    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try address.listen(init.io, .{});
    defer listener.deinit(init.io);
    var buf: [32]u8 = undefined;
    try system.writeAll(1, try std.fmt.bufPrint(&buf, "{d}\n", .{listener.socket.address.getPort()}));
    while (true) {
        const stream = try listener.accept(init.io);
        defer stream.close(init.io);
        serve(init.gpa, stream.socket.handle, host.key.signer(), authorized, args[3]) catch |e| std.debug.print("ended: {t}\n", .{e});
    }
}

/// What a session does with its input.
const Session = struct {
    running: enum { nothing, cat, shell } = .nothing,
    pty: ?ssh.channels.Size = null,
    /// Not yet taken by the channel.
    out: std.ArrayList(u8) = .empty,
    /// Bytes of input whose echo waits in `out`.
    owed: usize = 0,
    ending: ?u32 = null,
};

fn hashed(text: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &out, .{});
    return out;
}

fn serve(gpa: std.mem.Allocator, fd: system.fd_t, host: ssh.keys.Signer, authorized: ssh.keys.PublicKey, password: []const u8) !void {
    var s: ssh.Server = try .init(gpa, .{ .transport = .{ .entropy = system.entropy, .host_key = host, .rekey_bytes = 8 << 20 }, .passwords = true });
    defer s.deinit();
    var sessions: [10]Session = @splat(.{});
    defer for (&sessions) |*x| x.out.deinit(gpa);
    const ch = &s.channels;
    while (true) {
        while (s.next() catch |e| {
            _ = system.sendNow(fd, s.t.pendingOutput()) catch 0;
            return e;
        }) |event| switch (event) {
            .login => |l| try s.answer(switch (l.how) {
                .key, .key_offer => |k| k.eql(authorized),
                .password => |p| std.crypto.timing_safe.eql([32]u8, hashed(p), hashed(password)),
            }),
            .open => std.debug.print("open {f}\n", .{ssh.text.shown(s.user())}),
            .disconnect => return,
            .channel => |c| switch (c) {
                .opened => |id| sessions[id] = .{},
                .request => |r| {
                    const x = &sessions[r.id];
                    var ok = true;
                    switch (r.request) {
                        .pty => |p| x.pty = .{ .columns = p.columns, .rows = p.rows },
                        .window_change => |size| {
                            x.pty = size;
                            try x.out.print(gpa, "size {d} {d}\r\n", .{ size.rows, size.columns });
                        },
                        .shell => {
                            x.running = .shell;
                            if (x.pty) |p| try x.out.print(gpa, "size {d} {d}\r\n", .{ p.rows, p.columns });
                            try x.out.appendSlice(gpa, "> ");
                        },
                        .exec => |command| {
                            if (std.mem.eql(u8, command, "cat")) {
                                x.running = .cat;
                            } else if (std.mem.startsWith(u8, command, "echo ")) {
                                try x.out.print(gpa, "{s}\n", .{command[5..]});
                                x.ending = 0;
                            } else if (std.mem.startsWith(u8, command, "exit ")) {
                                x.ending = std.fmt.parseInt(u32, command[5..], 10) catch 1;
                            } else ok = false;
                        },
                        .subsystem => ok = false,
                        else => {},
                    }
                    try ch.reply(&s.t, r.id, ok);
                },
                .data => |d| {
                    const x = &sessions[d.id];
                    if (x.running == .shell) {
                        for (d.bytes) |b| if (b == 'q') {
                            x.ending = 5;
                        } else try x.out.print(gpa, "<{x}>", .{b});
                        try ch.consumed(&s.t, d.id, d.bytes.len);
                    } else {
                        try x.out.appendSlice(gpa, d.bytes);
                        x.owed += d.bytes.len;
                    }
                },
                .extended_data => |d| try ch.consumed(&s.t, d.id, d.bytes.len),
                .eof => |id| sessions[id].ending = sessions[id].ending orelse 0,
                .closed => |id| {
                    sessions[id].out.deinit(gpa);
                    sessions[id] = .{};
                },
                else => {},
            },
        };
        for (&sessions, 0..) |*x, i| {
            const id: u32 = @intCast(i);
            if (x.out.items.len != 0) {
                const n = ch.write(&s.t, id, x.out.items) catch x.out.items.len;
                x.out.replaceRangeAssumeCapacity(0, n, &.{});
                const paid = @min(n, x.owed);
                x.owed -= paid;
                try ch.consumed(&s.t, id, paid);
            }
            if (x.out.items.len == 0) if (x.ending) |code| {
                x.ending = null;
                ch.send(&s.t, id, .{ .exit_status = code }) catch continue;
                try ch.sendEof(&s.t, id);
                try ch.close(&s.t, id);
            };
        }
        var p: system.Poll = .{};
        const i = p.add(fd, true, s.t.pendingOutput().len != 0);
        try p.wait(10_000);
        if (p.writable(i)) s.t.sent(system.sendNow(fd, s.t.pendingOutput()) catch |e| if (e == error.WouldBlock) 0 else return e);
        if (p.readable(i)) {
            const n = try system.read(fd, s.t.recvBuffer());
            if (n == 0) return;
            s.t.received(n);
        }
    }
}
