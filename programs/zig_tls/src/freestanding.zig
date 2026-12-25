//! Compiled for freestanding targets by `zig build freestanding`, so an operating system call
//! in the core fails the build. Never linked into anything.

const tls = @import("root.zig");

export fn zig_tls_freestanding_connection(c: *tls.Connection, buf: [*]u8, len: usize) usize {
    const n = c.recv(buf[0..len]) catch return 0;
    _ = c.read(buf[0..len]) catch return 0;
    _ = c.write(buf[0..len]) catch return 0;
    c.updateKeys(true) catch return 0;
    c.close();
    c.outputSent(c.pendingOutput().len);
    return n;
}

export fn zig_tls_freestanding_handshake(h: *tls.Handshake, buf: [*]const u8, len: usize) usize {
    h.setTransportParameters(buf[0..len]) catch return 0;
    h.feed(.initial, buf[0..len]) catch return 0;
    while (h.nextEvent()) |_| {}
    return 1;
}

export fn zig_tls_freestanding_client(c: *tls.ClientConnection, buf: [*]u8, len: usize) usize {
    const n = c.recv(buf[0..len]) catch return 0;
    _ = c.read(buf[0..len]) catch return 0;
    _ = c.write(buf[0..len]) catch return 0;
    c.hs.exportKeyingMaterial("x", "", buf[0..len]) catch return 0;
    c.close();
    return n;
}
