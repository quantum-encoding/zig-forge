//! The server: the transport, user authentication (RFC 4252) and channels, without I/O. Bytes
//! move as with `Transport`, through `server.t`.
//!
//! Who may log in is the caller's to say; that a signature is right is checked before the
//! caller is asked. The caller also owns the clock: it should end a connection that is not
//! `open` after some time.

const std = @import("std");
const wire = @import("wire.zig");
const transport = @import("transport.zig");
const channels = @import("channels.zig");
const keys = @import("keys.zig");
const Transport = transport.Transport;
const Error = transport.Error;

const Message = struct {
    const request = 50;
    const failure = 51;
    const success = 52;
    const banner = 53;
    const pk_ok = 60;
};

pub const max_user = 255;

pub const Config = struct {
    transport: transport.Config,
    public_keys: bool = true,
    passwords: bool = false,
    /// Refusals before the connection ends.
    max_failures: u8 = 6,
    /// Sessions at the same time on one connection, at most 10.
    max_sessions: u8 = 10,
};

/// Every request counts, also a key that would do and is never used.
const max_requests = 30;

pub const Login = struct {
    /// Any bytes, as all of this.
    user: []const u8,
    how: union(enum) {
        /// Would this key do? A yes logs nobody in: the client then signs.
        key_offer: keys.PublicKey,
        /// The user holds this key: the signature is right.
        key: keys.PublicKey,
        password: []const u8,
    },
    /// Of a `key`: the user's, over `keys.proofOf`, for a caller that checks it in another process.
    signature: ?[64]u8 = null,
};

pub const Event = union(enum) {
    /// Must be answered with `answer` before the next call of `next`.
    login: Login,
    /// The user of `user()` is logged in.
    open,
    channel: channels.Event,
    disconnect: struct { reason: u32, text: []const u8 },
};

pub const Server = struct {
    t: Transport,
    channels: channels.Channels,
    config: Config,
    user_buf: [max_user]u8 = undefined,
    user_len: ?usize = null,
    stage: enum { transport, login, open } = .transport,
    asked: enum { nothing, key_offer, proof } = .nothing,
    offered: keys.PublicKey = undefined,
    failures: u8 = 0,
    requests: u8 = 0,
    /// Logged in, and the caller does not know yet.
    announce: bool = false,

    pub fn init(gpa: std.mem.Allocator, config: Config) Error!Server {
        std.debug.assert(config.transport.host_key != null);
        return .{ .t = try .init(gpa, .server, config.transport), .channels = .{ .max_sessions = config.max_sessions }, .config = config };
    }

    pub fn deinit(s: *Server) void {
        s.t.deinit();
    }

    /// Who is logged in, or wants to be.
    pub fn user(s: *const Server) []const u8 {
        return s.user_buf[0 .. s.user_len orelse 0];
    }

    pub fn next(s: *Server) Error!?Event {
        std.debug.assert(s.asked == .nothing);
        if (s.announce) {
            s.announce = false;
            return .open;
        }
        while (true) {
            const event = try s.t.next() orelse return null;
            return (s.handle(event) catch |e| return s.t.fail(e)) orelse continue;
        }
    }

    fn handle(s: *Server, event: transport.Event) Error!?Event {
        const payload = switch (event) {
            .host_key => return error.ProtocolError,
            .ready => return null,
            .disconnect => |d| return .{ .disconnect = .{ .reason = d.reason, .text = d.text } },
            .message => |m| m,
        };
        switch (s.stage) {
            .transport => {
                var r: wire.Reader = .init(payload[1..]);
                if (payload[0] != transport.Message.service_request) return error.ProtocolError;
                if (!std.mem.eql(u8, try r.string(), "ssh-userauth")) return error.ProtocolError;
                try r.end();
                var w = s.t.writer();
                try w.byte(transport.Message.service_accept);
                try w.string("ssh-userauth");
                try s.t.send(w.written());
                s.stage = .login;
                return null;
            },
            .login => {
                if (payload[0] != Message.request) return error.ProtocolError;
                return s.handleRequest(payload);
            },
            .open => {
                // Sent before the client knew that it was in: to be ignored (RFC 4252 section 5.3).
                if (payload[0] == Message.request) return null;
                if (payload[0] < channels.Message.global_request) return error.ProtocolError;
                const e = try s.channels.handle(&s.t, payload) orelse return null;
                return .{ .channel = e };
            },
        }
    }

    fn handleRequest(s: *Server, payload: []const u8) Error!?Event {
        s.requests += 1;
        if (s.requests > max_requests) return error.TooManyAttempts;
        var r: wire.Reader = .init(payload[1..]);
        const name = try r.string();
        if (!std.mem.eql(u8, try r.string(), "ssh-connection")) return error.ProtocolError;
        const method = try r.string();
        if (s.user_len) |_| {
            // What was refused to one user must not help another.
            if (!std.mem.eql(u8, name, s.user())) return error.ProtocolError;
        } else {
            if (name.len > max_user) return error.MessageTooLong;
            @memcpy(s.user_buf[0..name.len], name);
            s.user_len = name.len;
        }

        const Method = enum { none, publickey, password };
        const how = std.meta.stringToEnum(Method, method) orelse return s.refuse();
        switch (how) {
            .none => {
                try r.end();
                // Asks for the list of methods, and is no attempt.
                if (s.requests == 1) {
                    try s.sendFailure();
                    return null;
                }
                return s.refuse();
            },
            .publickey => {
                if (!s.config.public_keys) return s.refuse();
                const signed = try r.boolean();
                const algorithm = try r.string();
                const blob = try r.string();
                const unsigned = payload[0 .. payload.len - r.rest().len];
                const sig = if (signed) try r.string() else "";
                try r.end();
                if (!std.mem.eql(u8, algorithm, keys.algorithm)) return s.refuse();
                const key = keys.PublicKey.fromBlob(blob) catch return s.refuse();
                if (!signed) {
                    s.offered = key;
                    s.asked = .key_offer;
                    return .{ .login = .{ .user = s.user(), .how = .{ .key_offer = key } } };
                }
                var buf: [512]u8 = undefined;
                var w: wire.Writer = .init(&buf);
                try w.string(&(s.t.session_id orelse return error.ProtocolError));
                try w.bytes(unsigned);
                key.verify(w.written(), sig) catch return s.refuse();
                s.asked = .proof;
                return .{ .login = .{ .user = s.user(), .how = .{ .key = key }, .signature = keys.parseSignature(sig) catch unreachable } };
            },
            .password => {
                if (!s.config.passwords) return s.refuse();
                const change = try r.boolean();
                const password = try r.string();
                if (change) _ = try r.string();
                try r.end();
                if (change) return s.refuse();
                s.asked = .proof;
                return .{ .login = .{ .user = s.user(), .how = .{ .password = password } } };
            },
        }
    }

    /// The caller's word on `Event.login`. After a yes to a key or a password comes `open`.
    pub fn answer(s: *Server, yes: bool) Error!void {
        const asked = s.asked;
        s.asked = .nothing;
        if (asked == .nothing) return error.ProtocolError;
        if (!yes) {
            _ = s.refuse() catch |e| return s.t.fail(e);
            return;
        }
        var w = s.t.writer();
        switch (asked) {
            .nothing => unreachable,
            .key_offer => {
                try w.byte(Message.pk_ok);
                try w.string(keys.algorithm);
                try w.string(&s.offered.blob());
                try s.t.send(w.written());
            },
            .proof => {
                try s.t.send(&.{Message.success});
                s.t.setAuthenticated();
                s.stage = .open;
                s.announce = true;
            },
        }
    }

    fn refuse(s: *Server) Error!?Event {
        s.failures += 1;
        if (s.failures >= s.config.max_failures) return error.TooManyAttempts;
        try s.sendFailure();
        return null;
    }

    fn sendFailure(s: *Server) Error!void {
        var w = s.t.writer();
        try w.byte(Message.failure);
        try w.string(if (s.config.public_keys and s.config.passwords)
            "publickey,password"
        else if (s.config.public_keys) "publickey" else if (s.config.passwords) "password" else "");
        try w.boolean(false);
        try s.t.send(w.written());
    }

    /// Shown to the user before logging in.
    pub fn banner(s: *Server, text: []const u8) Error!void {
        if (s.stage != .login) return error.ProtocolError;
        var w = s.t.writer();
        try w.byte(Message.banner);
        try w.string(text);
        try w.string("");
        try s.t.send(w.written());
    }
};
