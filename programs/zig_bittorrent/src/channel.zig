//! An encrypted connection between machines that know each other's keys: Noise XX, then the peer
//! protocol inside. Each message has two bytes of length before it. No sockets.
//!
//! Neither side goes on with a key that is not on its list. The one that connects sees the
//! other's key first and does not show its own to a stranger.

const std = @import("std");
const noise = @import("zig_noise");
const Allocator = std.mem.Allocator;
const P = noise.Protocol(.XX, .blake2s);

pub const Key = [noise.key_length]u8;
pub const KeyPair = noise.KeyPair;
const prologue = "zig_bittorrent peer channel 1";
/// Data in one message.
pub const max_data = 32 << 10;
/// The largest handshake message: two keys and two tags.
const max_handshake = 2 * noise.key_length + 2 * noise.tag_length;

pub const Error = Allocator.Error || error{
    /// Damaged, or not this protocol.
    ChannelFailed,
    UntrustedKey,
};

pub const Channel = struct {
    hs: P.Handshake,
    transport: ?noise.Transport = null,
    trust: []const Key,
    in: std.ArrayList(u8) = .empty,
    /// What goes to the other side.
    out: std.ArrayList(u8) = .empty,

    /// `ephemeral` is 32 random bytes that are used for nothing else.
    pub fn init(gpa: Allocator, role: noise.Role, own: KeyPair, trust: []const Key, ephemeral: Key) Error!Channel {
        var c: Channel = .{
            .hs = P.Handshake.init(.{ .role = role, .prologue = prologue, .ephemeral_secret = ephemeral, .static = own }) catch return error.ChannelFailed,
            .trust = trust,
        };
        errdefer c.deinit(gpa);
        if (role == .initiator) try c.speak(gpa);
        return c;
    }

    pub fn deinit(c: *Channel, gpa: Allocator) void {
        c.hs.wipe();
        if (c.transport) |*t| t.wipe();
        c.in.deinit(gpa);
        c.out.deinit(gpa);
        c.* = undefined;
    }

    /// Both sides have shown that they have a key on the list.
    pub fn open(c: *const Channel) bool {
        return c.transport != null;
    }

    /// Take bytes from the other side and append what they say to `data`.
    pub fn receive(c: *Channel, gpa: Allocator, bytes: []const u8, data: *std.ArrayList(u8)) Error!void {
        try c.in.appendSlice(gpa, bytes);
        var used: usize = 0;
        while (c.in.items.len - used >= 2) {
            const rest = c.in.items[used..];
            const n: usize = std.mem.readInt(u16, rest[0..2], .big);
            const most: usize = if (c.open()) max_data + noise.tag_length else max_handshake;
            if (n > most) return error.ChannelFailed;
            if (rest.len - 2 < n) break;
            const message = rest[2..][0..n];
            used += 2 + n;
            if (c.transport) |*t| {
                const room = try data.addManyAsSlice(gpa, n);
                const got = t.recv.decrypt("", message, room) catch return error.ChannelFailed;
                data.shrinkRetainingCapacity(data.items.len - n + got);
            } else try c.hear(gpa, message);
        }
        const rest = c.in.items[used..];
        std.mem.copyForwards(u8, c.in.items, rest);
        c.in.shrinkRetainingCapacity(rest.len);
    }

    fn hear(c: *Channel, gpa: Allocator, message: []const u8) Error!void {
        var none: [max_handshake]u8 = undefined;
        const n = c.hs.readMessage(message, &none) catch return error.ChannelFailed;
        if (n != 0) return error.ChannelFailed;
        if (c.hs.remoteStatic()) |theirs| {
            for (c.trust) |*known| {
                if (std.crypto.timing_safe.eql(Key, known.*, theirs)) break;
            } else return error.UntrustedKey;
        }
        if (!c.hs.finished()) try c.speak(gpa);
        if (c.hs.finished()) c.transport = c.hs.split() catch return error.ChannelFailed;
    }

    fn speak(c: *Channel, gpa: Allocator) Error!void {
        var message: [max_handshake]u8 = undefined;
        const n = c.hs.writeMessage("", &message) catch return error.ChannelFailed;
        try c.frame(gpa, message[0..n]);
    }

    fn frame(c: *Channel, gpa: Allocator, message: []const u8) Error!void {
        var length: [2]u8 = undefined;
        std.mem.writeInt(u16, &length, @intCast(message.len), .big);
        try c.out.appendSlice(gpa, &length);
        try c.out.appendSlice(gpa, message);
    }

    /// Add `data`, at most `max_data` bytes, to `out`.
    pub fn send(c: *Channel, gpa: Allocator, data: []const u8) Error!void {
        const n = data.len + noise.tag_length;
        const room = try c.out.addManyAsSlice(gpa, 2 + n);
        std.mem.writeInt(u16, room[0..2], @intCast(n), .big);
        _ = c.transport.?.send.encrypt("", data, room[2..]) catch return error.ChannelFailed;
    }
};
