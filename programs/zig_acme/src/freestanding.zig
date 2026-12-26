//! Compiled for freestanding targets by `zig build freestanding`, so that an operating system
//! call in the core fails the build. Never linked into anything.

const std = @import("std");
const acme = @import("zig_acme");

export fn zig_acme_freestanding(env: *const acme.Env, solver: *const acme.Solver, key: *const acme.KeyPair, buf: [*]u8, len: usize) usize {
    var fba: std.heap.FixedBufferAllocator = .init(buf[0..len]);
    var c: acme.Client = .init(fba.allocator(), env.*, key, .{ .directory_url = "https://ca.example/dir" });
    const issued = c.issue(&.{"example.com"}, solver.*, null) catch return 0;
    const info = c.renewalInfo(&issued.chain.leaf) catch return 0;
    const d = acme.renewal.decide(&issued.chain.leaf, 0, info, env.now(), null, env.entropy);
    const der = acme.x509.challengeCertificate(fba.allocator(), key, "example.com", "x", @splat(1), env.now(), @splat(0)) catch return 0;
    return if (d == .renew) der.len else issued.key_pem.len;
}
