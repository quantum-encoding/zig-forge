//! Compiled for freestanding targets by `zig build freestanding`, so an operating system call in
//! the core fails the build. Never linked into anything.

const std = @import("std");
const pk = @import("zig_passkey");

export fn zig_passkey_register(memory: [*]u8, len: usize, r: *const pk.registration.Response, o: *const pk.registration.Options, out: *pk.registration.Registration) bool {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..len]);
    out.* = pk.registration.verify(fixed.allocator(), r.*, o.*) catch return false;
    return true;
}

export fn zig_passkey_login(memory: [*]u8, len: usize, r: *const pk.authentication.Response, o: *const pk.authentication.Options, out: *pk.authentication.Login) bool {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..len]);
    out.* = pk.authentication.verify(fixed.allocator(), r.*, o.*) catch return false;
    return true;
}

export fn zig_passkey_json(memory: [*]u8, len: usize, text: [*]const u8, text_len: usize) bool {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..len]);
    _ = pk.json.parseRegistration(fixed.allocator(), text[0..text_len]) catch return false;
    _ = pk.json.parseAuthentication(fixed.allocator(), text[0..text_len]) catch return false;
    return true;
}

/// The client for authenticators, every request of it.
export fn zig_passkey_client(a: *pk.Authenticator, transport: *const pk.authenticator.Transport, make: *const pk.ctap.MakeCredential, get: *const pk.ctap.GetAssertion) bool {
    client(a, transport.*, make.*, get.*) catch return false;
    return true;
}

fn client(a: *pk.Authenticator, transport: pk.authenticator.Transport, make: pk.ctap.MakeCredential, get: pk.ctap.GetAssertion) !void {
    try a.open(transport, .{});
    defer a.close();
    try a.setPin("12345");
    try a.changePin("12345", "54321");
    var token = if (a.tokenFromUv(.{ .make_credential = true }, make.rp_id)) |t| t else |_| try a.tokenFromPin("54321", .{ .make_credential = true }, make.rp_id);
    defer token.erase();
    _ = try a.makeCredential(make, &token);
    _ = try a.getAssertion(get, null);
    _ = try a.nextAssertion(get);
    _ = try a.pinRetries();
    _ = try a.uvRetries();
    try a.ping("ping");
    try a.wink();
    try a.select();
    try a.reset();
}

export fn zig_passkey_cbor(out: [*]u8, out_len: usize, bytes: [*]const u8, len: usize) usize {
    const item = pk.cbor.parse(bytes[0..len], .{}) catch return 0;
    var w: std.Io.Writer = .fixed(out[0..out_len]);
    pk.diagnostic.write(&w, item) catch return 0;
    var e: pk.cbor.Encoder = .init(out[0..out_len]);
    e.float(item.float() orelse 0) catch return 0;
    return w.end;
}
