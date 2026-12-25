//! zwg: runs a WireGuard interface from a wg-quick style file, in the foreground.

const std = @import("std");
const linux = std.os.linux;
const wg = @import("zig_wireguard");
const sys = @import("sys.zig");
const Tunnel = @import("tunnel.zig").Tunnel;
const config = wg.config;

const usage =
    \\zwg — a WireGuard interface in userspace
    \\
    \\  zwg up <file.conf>        create the interface named after the file and run it until
    \\                            SIGINT or SIGTERM; SIGUSR1 prints its state
    \\  zwg check <file.conf>     read the file and say what is wrong with it
    \\  zwg showconf <file.conf>  print it as `wg showconf` would, PRIVATE KEYS INCLUDED
    \\  zwg genkey                a new private key
    \\  zwg pubkey                the public key of the private key on standard input
    \\
    \\Creates the interface, its addresses and its routes in the current network namespace, which
    \\takes CAP_NET_ADMIN there. All of them go when it stops.
    \\
;

const Io = std.Io;

pub fn main(init: std.process.Init) !u8 {
    var out_buffer: [4096]u8 = undefined;
    var out_file = Io.File.stdout().writerStreaming(init.io, &out_buffer);
    const out = &out_file.interface;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const Command = enum { up, check, showconf, genkey, pubkey, help };
    const command: Command = if (args.len < 2) .help else std.meta.stringToEnum(Command, args[1]) orelse .help;
    const wants_file = command == .up or command == .check or command == .showconf;
    if (command == .help or args.len != @as(usize, if (wants_file) 3 else 2)) {
        std.debug.print("{s}", .{usage});
        return if (args.len >= 2 and std.mem.eql(u8, args[1], "help")) 0 else 2;
    }
    switch (command) {
        .help => unreachable,
        .genkey => {
            var key: [32]u8 = undefined;
            defer std.crypto.secureZero(u8, &key);
            try sys.random.fill(&key);
            // The clamping `wg genkey` applies; X25519 would do it anyway.
            key[0] &= 248;
            key[31] = (key[31] & 127) | 64;
            try out.print("{s}\n", .{&config.formatKey(&key)});
        },
        .pubkey => {
            var in_buffer: [128]u8 = undefined;
            var in = Io.File.stdin().reader(init.io, &in_buffer);
            var text: [64]u8 = undefined;
            const n = try in.interface.readSliceShort(&text);
            const key = config.parseKey(std.mem.trim(u8, text[0..n], " \t\r\n")) catch {
                std.debug.print("zwg: that is not a WireGuard key\n", .{});
                return 1;
            };
            try out.print("{s}\n", .{&config.formatKey(&std.crypto.dh.X25519.recoverPublicKey(key))});
        },
        .up, .check, .showconf => return withFile(init, command == .up, command == .showconf, args[2], out),
    }
    try out.flush();
    return 0;
}

fn withFile(init: std.process.Init, up: bool, show: bool, path: []const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const text = Io.Dir.cwd().readFileAlloc(init.io, path, arena.allocator(), .limited(config.max_file + 1)) catch |e| {
        std.debug.print("zwg: cannot read {s}: {t}\n", .{ path, e });
        return 1;
    };
    defer std.crypto.secureZero(u8, text);
    var diagnostic: config.Diagnostic = .{};
    var c = config.parse(arena.allocator(), text, &diagnostic) catch |e| {
        std.debug.print("zwg: {s}:{d}: {s}\n", .{ path, diagnostic.line, explain(e) });
        return 1;
    };
    defer {
        std.crypto.secureZero(u8, &c.private_key);
        // The parser made this array in our arena; only the type says const.
        for (@constCast(c.peers)) |*p| std.crypto.secureZero(u8, &p.preshared_key);
    }
    if (show) try config.write(out, &c);
    try out.flush();
    if (!up) return 0;

    const name = std.mem.cutSuffix(u8, std.fs.path.basename(path), ".conf") orelse {
        std.debug.print("zwg: the file name must be the interface's name followed by .conf\n", .{});
        return 1;
    };
    // Large (two packet buffers), so not on the stack.
    const tunnel = try init.gpa.create(Tunnel);
    defer init.gpa.destroy(tunnel);
    tunnel.init(init.gpa, name, &c) catch |e| {
        std.debug.print("zwg: cannot bring up {s}: {s}\n", .{ name, explain(e) });
        return 1;
    };
    defer tunnel.deinit();
    std.debug.print("zwg: {s} is up, UDP port {d}, public key {s}\n", .{ name, tunnel.port, &config.formatKey(&tunnel.device.publicKey()) });
    tunnel.run(printStatus) catch |e| {
        std.debug.print("zwg: {s} stopped: {s}\n", .{ name, explain(e) });
        return 1;
    };
    return 0;
}

fn explain(e: anyerror) []const u8 {
    return switch (e) {
        error.UnsupportedKey => "wg-quick knows this setting but zwg does not carry it out, and will not pretend to",
        error.UnknownKey => "unknown setting for this section",
        error.InvalidEndpoint => "an endpoint must be a numeric address and a port; names are not looked up",
        error.DefaultRouteNeedsTableOff => "AllowedIPs has a default route, which needs policy routing zwg does not set up; use Table = off and route it yourself",
        error.AccessDenied => "permission denied (creating an interface takes CAP_NET_ADMIN)",
        error.Busy => "the interface name or the UDP port is already in use",
        else => @errorName(e),
    };
}

fn printStatus(t: *Tunnel) void {
    const now = sys.now() catch return;
    for (t.device.peers.items, 0..) |slot, i| {
        if (slot == null) continue;
        const s = t.device.status(@fromBackingInt(@intCast(i)), now) orelse continue;
        var buf: [80]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        if (s.endpoint) |e| config.writeEndpoint(&w, e) catch {} else w.writeAll("(none)") catch {};
        std.debug.print("peer {s} endpoint {s} session {} handshake {d} received {d} sent {d}\n", .{
            &config.formatKey(&s.public_key), w.buffered(), s.has_session, s.last_handshake orelse 0, s.received_bytes, s.sent_bytes,
        });
    }
    for (std.enums.values(wg.device.DropReason)) |r| {
        const n = t.device.drops.get(r);
        if (n > 0) std.debug.print("dropped {t} {d}\n", .{ r, n });
    }
    if (t.lost_sends > 0) std.debug.print("lost_sends {d}\n", .{t.lost_sends});
}
