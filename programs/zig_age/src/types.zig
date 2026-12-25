const std = @import("std");
const Allocator = std.mem.Allocator;

pub const file_key_length = 16;
/// The key of one file. Whoever has it can read the file.
pub const FileKey = [file_key_length]u8;

/// The file key as every recipient type here wraps it: with a ChaCha20-Poly1305 tag.
pub const wrapped_length = file_key_length + 16;

pub const Stanza = struct {
    type: []const u8,
    args: []const []const u8,
    body: []const u8,
};

/// Randomness comes from the caller and has to be fit for making keys.
pub const Entropy = struct {
    context: ?*const anyopaque = null,
    fillFn: *const fn (?*const anyopaque, []u8) Error!void,

    pub const Error = error{EntropyUnavailable};

    pub fn fill(e: Entropy, out: []u8) Error!void {
        return e.fillFn(e.context, out);
    }

    /// The operating system's. `io` has to stay where it is.
    pub fn fromIo(io: *const std.Io) Entropy {
        return .{ .context = io, .fillFn = struct {
            fn f(context: ?*const anyopaque, out: []u8) Error!void {
                const from: *const std.Io = @ptrCast(@alignCast(context.?));
                from.randomSecure(out) catch return error.EntropyUnavailable;
            }
        }.f };
    }
};

pub const WrapError = error{
    OutOfMemory,
    EntropyUnavailable,
    /// A key that nothing can be encrypted to, such as a point of low order.
    InvalidRecipient,
    /// The recipient's own reason, which it has kept.
    RecipientFailed,
    WriteFailed,
};

/// Somebody a file is encrypted to.
pub const Recipient = struct {
    context: *const anyopaque,
    mixing: Mixing,
    /// Writes one or more stanzas (header.writeStanza).
    wrapFn: *const fn (*const anyopaque, Allocator, Entropy, *const FileKey, *std.Io.Writer) WrapError!void,

    /// Recipients of different kinds cannot share a file.
    pub const Mixing = enum {
        classic,
        /// Safe from quantum computers, which it would not be beside a classic one.
        post_quantum,
        /// The only one of its file: whoever knows a passphrase may take it as proof that the
        /// file comes from somebody who knows it too.
        alone,
    };
};

pub const UnwrapError = error{
    OutOfMemory,
    /// A stanza of a type the identity knows is not as the specification has it.
    InvalidStanza,
    /// More work than the identity allows is needed to try a passphrase.
    WorkFactorTooHigh,
    /// The identity's own reason, which it has kept.
    IdentityFailed,
};

/// Somebody who can decrypt.
pub const Identity = struct {
    context: *const anyopaque,
    /// True if one of the stanzas gave the file key. Others' stanzas are to be ignored.
    unwrapFn: *const fn (*const anyopaque, Allocator, []const Stanza, *FileKey) UnwrapError!bool,

    pub fn unwrap(id: Identity, gpa: Allocator, stanzas: []const Stanza, out: *FileKey) UnwrapError!bool {
        return id.unwrapFn(id.context, gpa, stanzas, out);
    }
};
