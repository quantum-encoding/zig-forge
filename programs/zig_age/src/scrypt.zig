//! Passphrases.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const wrap = @import("wrap.zig");
const secret = @import("secret.zig");
const header = @import("header.zig");

pub const stanza_type = "scrypt";
const label = "age-encryption.org/v1/scrypt";
const salt_length = 16;

/// The base-two logarithm of scrypt's N. It takes 2^(this + 10) bytes of memory: 256 MiB.
pub const default_work_factor = 18;
/// 4 GiB, as in age. Whoever decrypts files of strangers wants less.
pub const default_max_work_factor = 22;

pub const Recipient = struct {
    /// Not empty. It stays with the caller.
    passphrase: []const u8,
    /// From 1 to 30.
    work_factor: u6 = default_work_factor,

    pub fn recipient(r: *const Recipient) types.Recipient {
        return .{ .context = r, .mixing = .alone, .wrapFn = wrapFileKey };
    }

    fn wrapFileKey(context: *const anyopaque, gpa: Allocator, entropy: types.Entropy, file_key: *const types.FileKey, out: *std.Io.Writer) types.WrapError!void {
        const r: *const Recipient = @ptrCast(@alignCast(context));
        if (r.passphrase.len == 0 or r.work_factor == 0 or r.work_factor > 30) return error.InvalidRecipient;
        var salt: [salt_length]u8 = undefined;
        try entropy.fill(&salt);
        var key = try wrappingKey(gpa, r.passphrase, &salt, r.work_factor);
        defer secret.wipe(&key);
        var digits: [2]u8 = undefined;
        const work_factor = std.fmt.bufPrint(&digits, "{d}", .{r.work_factor}) catch return error.InvalidRecipient;
        try header.writeStanza(out, &.{ stanza_type, &wrap.encodeArgument(salt_length, &salt), work_factor }, &wrap.seal(file_key, &key, wrap.zero_nonce));
    }
};

pub const Identity = struct {
    /// It stays with the caller.
    passphrase: []const u8,
    max_work_factor: u6 = default_max_work_factor,

    pub fn identity(id: *const Identity) types.Identity {
        return .{ .context = id, .unwrapFn = unwrap };
    }

    fn unwrap(context: *const anyopaque, gpa: Allocator, stanzas: []const types.Stanza, out: *types.FileKey) types.UnwrapError!bool {
        const id: *const Identity = @ptrCast(@alignCast(context));
        for (stanzas) |s| {
            if (!std.mem.eql(u8, s.type, stanza_type)) continue;
            if (stanzas.len != 1 or s.args.len != 2) return error.InvalidStanza;
            const salt = try wrap.decodeArgument(salt_length, s.args[0]);
            const work_factor = try parseWorkFactor(s.args[1]);
            // Before the work, not after it.
            if (s.body.len != types.wrapped_length) return error.InvalidStanza;
            if (work_factor > @min(id.max_work_factor, 30)) return error.WorkFactorTooHigh;
            var key = try wrappingKey(gpa, id.passphrase, &salt, work_factor);
            defer secret.wipe(&key);
            return wrap.open(out, s.body, &key, wrap.zero_nonce);
        }
        return false;
    }
};

/// Digits without a leading zero.
fn parseWorkFactor(text: []const u8) types.UnwrapError!u6 {
    if (text.len == 0 or text[0] == '0') return error.InvalidStanza;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidStanza;
    return std.fmt.parseInt(u6, text, 10) catch error.WorkFactorTooHigh;
}

fn wrappingKey(gpa: Allocator, passphrase: []const u8, salt: *const [salt_length]u8, work_factor: u6) error{OutOfMemory}![32]u8 {
    var wiping: secret.WipingAllocator = .{ .child = gpa };
    var key: [32]u8 = undefined;
    std.crypto.pwhash.scrypt.kdf(wiping.allocator(), &key, passphrase, label ++ salt, .{ .ln = work_factor, .r = 8, .p = 1 }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // N is too large for this machine's addresses.
        else => return error.OutOfMemory,
    };
    return key;
}
