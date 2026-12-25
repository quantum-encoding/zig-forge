//! For tools/chrony_nts_query.py: zntp's key establishment by itself, and chronyd's view of it.
//!
//!   ke-probe ke <ip> <port> <name> <roots.pem>   prints "<c2s> <s2c> <cookie>"
//!   ke-probe open <server key> <algorithm> <cookie>
//!       opens a cookie with a key from chronyd's ntskeys file and prints the "<c2s> <s2c>"
//!       chronyd derived and sealed in it (NKS_GenerateCookie in chrony's nts_ke_server.c)

const std = @import("std");
const tls = @import("zig_tls");
const ke = @import("ke");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const what = args.next() orelse return error.Usage;
    var out: [2048]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(init.io, &out);
    if (std.mem.eql(u8, what, "ke")) {
        const address = try std.Io.net.IpAddress.parse(args.next().?, try std.fmt.parseInt(u16, args.next().?, 10));
        const name = args.next().?;
        const now = std.Io.Clock.real.now(init.io).toSeconds();
        var roots: tls.trust.Bundle = .empty;
        try tls.trust.addRootsFromPem(a, &roots, try std.Io.Dir.cwd().readFileAlloc(init.io, args.next().?, a, .limited(1 << 20)), now);
        const stream = try address.connect(init.io, .{ .mode = .stream });
        defer stream.close(init.io);
        var socket: tls.system.Socket = .{ .fd = stream.socket.handle };
        const e = try ke.establish(init.gpa, &socket, .{ .host = name, .roots = &roots, .now = now });
        try w.interface.print("{x} {x} {x}\n", .{ &e.session.c2s, &e.session.s2c, e.session.cookies[0].slice() });
    } else {
        var key_buf: [64]u8 = undefined;
        const key = try std.fmt.hexToBytes(&key_buf, args.next().?);
        const algorithm = try std.fmt.parseInt(u16, args.next().?, 10);
        var cookie_buf: [512]u8 = undefined;
        const cookie = try std.fmt.hexToBytes(&cookie_buf, args.next().?);
        var keys: [64]u8 = undefined;
        // Key id (4), nonce, then both keys under the server's AEAD.
        switch (algorithm) {
            15 => {
                const Siv = std.crypto.aead.aes_siv.Aes128Siv;
                const sealed = cookie[4 + 16 ..];
                if (sealed.len != 16 + keys.len) return error.UnexpectedCookie;
                try Siv.decrypt(&keys, sealed[16..], sealed[0..16].*, "", cookie[4..][0..16], key[0..32].*);
            },
            30 => {
                const GcmSiv = std.crypto.aead.aes_gcm_siv.Aes128GcmSiv;
                const sealed = cookie[4 + 12 ..];
                if (sealed.len != 16 + keys.len) return error.UnexpectedCookie;
                try GcmSiv.decrypt(&keys, sealed[0..keys.len], sealed[keys.len..][0..16].*, "", cookie[4..][0..12].*, key[0..16].*);
            },
            else => return error.UnknownAlgorithm,
        }
        try w.interface.print("{x} {x}\n", .{ keys[0..32], keys[32..] });
    }
    try w.interface.flush();
}
