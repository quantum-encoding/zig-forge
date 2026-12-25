//! For the tests and the recorder: randomness that repeats, and two ends without a network.

const std = @import("std");
const ssh = @import("zig_ssh");

/// The ChaCha20 stream of a one-byte key.
pub const Prng = struct {
    seed: u8,
    block: u64 = 0,

    pub fn entropy(p: *Prng) ssh.Entropy {
        return .{ .context = p, .fillFn = fill };
    }

    fn fill(context: ?*anyopaque, out: []u8) void {
        const p: *Prng = @ptrCast(@alignCast(context.?));
        std.crypto.stream.chacha.ChaCha20With64BitNonce.stream(out, p.block, @splat(p.seed), @splat(0));
        p.block += out.len / 64 + 1;
    }
};

/// Moves what one side has to send to the other, `most` bytes at a time.
pub fn move(from: *ssh.Transport, to: *ssh.Transport, most: usize) usize {
    const out = from.pendingOutput();
    const room = to.recvBuffer();
    const n = @min(out.len, room.len, most);
    @memcpy(room[0..n], out[0..n]);
    to.received(n);
    from.sent(n);
    return n;
}

/// What the recorder does with a connection and the replay does again. Everything OpenSSH sends
/// depends on what we send, so the same steps with the same randomness fit the same recording.
pub const Script = struct {
    t: *ssh.Transport,
    host_key: ?ssh.keys.PublicKey = null,
    accepted: bool = false,

    pub fn onEvent(s: *Script, event: ssh.transport.Event) !void {
        switch (event) {
            .host_key => |k| {
                s.host_key = k;
                try s.t.acceptHostKey();
            },
            .ready => if (s.t.role == .client) {
                var w = s.t.writer();
                try w.byte(ssh.transport.Message.service_request);
                try w.string("ssh-userauth");
                try s.t.send(w.written());
            },
            .message => |m| {
                var r: ssh.wire.Reader = .init(m);
                const expected: u8 = if (s.t.role == .client) ssh.transport.Message.service_accept else ssh.transport.Message.service_request;
                if (try r.byte() != expected) return error.Unexpected;
                if (!std.mem.eql(u8, try r.string(), "ssh-userauth")) return error.Unexpected;
                try r.end();
                s.accepted = true;
                s.t.disconnect(.by_application, "recorded");
            },
            .disconnect => return error.Unexpected,
        }
    }
};

pub const recorded_host_seed: [32]u8 = @splat(0x42);

/// Runs `f` with each of its allocations failing in turn. Unlike
/// `std.testing.checkAllAllocationFailures`, which counts wrongly when the system lets a list
/// grow in place one time and not the next, nothing grows in place here.
pub fn everyAllocationFails(comptime f: fn (std.mem.Allocator) anyerror!void) !void {
    for (0..100_000) |i| {
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = i, .resize_fail_index = 0 });
        const result = f(failing.allocator());
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (!failing.has_induced_failure) return result;
        try std.testing.expectError(error.OutOfMemory, result);
    }
    return error.TooManyAllocations;
}

/// A u8 is a byte, another number a uint32, a bool a boolean, text a string.
pub fn put(w: *ssh.wire.Writer, parts: anytype) !void {
    inline for (parts) |part| switch (@TypeOf(part)) {
        u8 => try w.byte(part),
        bool => try w.boolean(part),
        comptime_int, u32 => try w.int(part),
        else => try w.string(part),
    };
}
