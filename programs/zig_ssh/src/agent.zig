//! The client's side of the agent protocol (draft-ietf-sshm-ssh-agent): which Ed25519 keys an
//! agent has, and signatures from it. Messages are built and read here; the caller carries them
//! over the agent's socket.

const std = @import("std");
const wire = @import("wire.zig");
const keys = @import("keys.zig");

const failure = 5;
const request_identities = 11;
const identities_answer = 12;
const sign_request = 13;
const sign_response = 14;

/// Without the length in front.
pub const max_answer = 256 << 10;

pub const list_request = [5]u8{ 0, 0, 0, 1, request_identities };

pub const Error = error{ Malformed, Refused, TooLong };

/// The length of an answer, from its first four bytes.
pub fn answerLength(head: [4]u8) Error!usize {
    const n = std.mem.readInt(u32, &head, .big);
    if (n == 0) return error.Malformed;
    if (n > max_answer) return error.TooLong;
    return n;
}

pub const Identity = struct {
    key: keys.PublicKey,
    /// The agent's text.
    comment: []const u8,
};

/// The Ed25519 keys among those the agent has.
pub const Identities = struct {
    r: wire.Reader,
    left: u32,

    pub fn init(answer: []const u8) Error!Identities {
        var r: wire.Reader = .init(answer);
        const kind = try r.byte();
        if (kind == failure) return error.Refused;
        if (kind != identities_answer) return error.Malformed;
        return .{ .left = try r.int(), .r = r };
    }

    pub fn next(it: *Identities) Error!?Identity {
        while (it.left != 0) {
            it.left -= 1;
            const blob = try it.r.string();
            const comment = try it.r.string();
            const key = keys.PublicKey.fromBlob(blob) catch continue;
            return .{ .key = key, .comment = comment };
        }
        try it.r.end();
        return null;
    }
};

/// Asks for a signature on `data`, which is at most 1 KiB.
pub fn signRequest(buf: *[1280]u8, key: keys.PublicKey, data: []const u8) wire.Writer.Full![]const u8 {
    var w: wire.Writer = .init(buf);
    try w.int(0);
    try w.byte(sign_request);
    try w.string(&key.blob());
    try w.string(data);
    try w.int(0); // flags
    std.mem.writeInt(u32, buf[0..4], @intCast(w.pos - 4), .big);
    return w.written();
}

/// The signature, if it is one on `data` by `key`.
pub fn readSignature(answer: []const u8, key: keys.PublicKey, data: []const u8) (Error || error{BadSignature})![64]u8 {
    var r: wire.Reader = .init(answer);
    const kind = try r.byte();
    if (kind == failure) return error.Refused;
    if (kind != sign_response) return error.Malformed;
    const blob = try r.string();
    try r.end();
    try key.verify(data, blob);
    return blob[blob.len - 64 ..][0..64].*;
}
