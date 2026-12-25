//! Passphrase stretching: PBKDF2 and Argon2 from std.crypto, behind cost limits, because the
//! cost parameters come from an untrusted header.
const std = @import("std");
const Hash = @import("hash.zig").Hash;
const secret = @import("secret.zig");

pub const Kdf = union(enum) {
    pbkdf2: struct { hash: Hash, iterations: u32 },
    argon2: Argon2,

    pub const Argon2 = struct {
        variant: Variant = .argon2id,
        time: u32,
        memory_kib: u32,
        lanes: u32,
    };
    pub const Variant = enum { argon2i, argon2id };
};

/// Ceilings on what a header may make this machine do per key slot. A header over a limit is
/// refused with `error.KdfLimitExceeded`, never obeyed.
pub const Limits = struct {
    pbkdf2_iterations: u32 = 200_000_000,
    /// cryptsetup itself never writes more than 4 GiB.
    argon2_memory_kib: u32 = 4 * 1024 * 1024,
    argon2_lanes: u32 = 16,
    /// time cost x memory cost, in KiB.
    argon2_work_kib: u64 = 64 * 1024 * 1024,
};

pub const Error = error{
    KdfLimitExceeded,
    InvalidKdfParameters,
    OutOfMemory,
    Canceled,
};

/// Check costs without doing the work.
pub fn check(kdf: Kdf, limits: Limits) error{ KdfLimitExceeded, InvalidKdfParameters }!void {
    switch (kdf) {
        .pbkdf2 => |p| {
            if (p.iterations == 0) return error.InvalidKdfParameters;
            if (p.iterations > limits.pbkdf2_iterations) return error.KdfLimitExceeded;
        },
        .argon2 => |a| {
            if (a.time == 0 or a.lanes == 0) return error.InvalidKdfParameters;
            if (a.lanes > limits.argon2_lanes or a.memory_kib > limits.argon2_memory_kib) return error.KdfLimitExceeded;
            if (@as(u64, a.time) * a.memory_kib > limits.argon2_work_kib) return error.KdfLimitExceeded;
            // RFC 9106 allows 2^24 - 1 lanes, each of at least 8 blocks.
            if (a.lanes > std.math.maxInt(u24) or a.memory_kib / 8 < a.lanes) return error.InvalidKdfParameters;
        },
    }
}

/// Derive `out.len` bytes. `gpa` provides the Argon2 memory, which is wiped before it is freed.
/// `io` only schedules Argon2's lanes; `std.Io.failing` runs them one after the other, which is
/// what a freestanding caller passes.
pub fn derive(
    gpa: std.mem.Allocator,
    io: std.Io,
    kdf: Kdf,
    limits: Limits,
    password: []const u8,
    salt: []const u8,
    out: []u8,
) Error!void {
    try check(kdf, limits);
    switch (kdf) {
        .pbkdf2 => |p| switch (p.hash) {
            inline else => |t| {
                const H = Hash.Type(t);
                // HMAC replaces a key longer than a block by its hash. std does so again in every
                // iteration, which a key file of megabytes turns into hours.
                var short: [H.digest_length]u8 = undefined;
                defer std.crypto.secureZero(u8, &short);
                const key = if (password.len > H.block_length) blk: {
                    H.hash(password, &short, .{});
                    break :blk @as([]const u8, &short);
                } else password;
                std.crypto.pwhash.pbkdf2(out, key, salt, p.iterations, std.crypto.auth.hmac.Hmac(H)) catch
                    return error.InvalidKdfParameters;
            },
        },
        .argon2 => |a| {
            var wiping: secret.WipingAllocator = .{ .child = gpa };
            std.crypto.pwhash.argon2.kdf(wiping.allocator(), out, password, salt, .{
                .t = a.time,
                .m = a.memory_kib,
                .p = @intCast(a.lanes),
            }, switch (a.variant) {
                .argon2i => .argon2i,
                .argon2id => .argon2id,
            }, io) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => return error.InvalidKdfParameters,
            };
        },
    }
}
