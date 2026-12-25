//! The client: the transport, user authentication (RFC 4252, RFC 4256) and channels, without
//! I/O. Bytes move as with `Transport`, through `client.t`.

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
    /// PK_OK, PASSWD_CHANGEREQ or INFO_REQUEST, by what was asked.
    const answer = 60;
    const info_response = 61;
};

pub const max_user = 255;
const max_prompts = 32;

pub const Event = union(enum) {
    /// As `transport.Event.host_key`: answer with `acceptHostKey`, or give up.
    host_key: keys.PublicKey,
    /// A way to log in is wanted: call `offerKey`, `password` or `interactive`, or give up.
    /// Comes first after the server's answer to a login without any proof, and again each time
    /// something was not enough.
    login: struct {
        /// What the server says can continue: "publickey", "password", "keyboard-interactive".
        methods: wire.NameList,
        /// The last step was right, and the server wants more.
        partial: bool,
    },
    /// The server would take the key that was offered: sign these bytes with it, and call
    /// `signature`.
    sign: []const u8,
    /// Answer with `answer`, even if there are no questions.
    questions: Questions,
    /// The password is right but too old, says the server, and it will not take it.
    password_expired: []const u8,
    /// To be shown before logging in; not to be shown unfiltered.
    banner: []const u8,
    /// Logged in: channels can be opened.
    open,
    channel: channels.Event,
    disconnect: struct { reason: u32, text: []const u8 },
};

pub const Question = struct { text: []const u8, echo: bool };

pub const Questions = struct {
    name: []const u8,
    instruction: []const u8,
    count: u32,
    rest: wire.Reader,

    pub fn next(q: *Questions) ?Question {
        if (q.rest.rest().len == 0) return null;
        // Read once before the event was made.
        const text = q.rest.string() catch return null;
        const echo = q.rest.boolean() catch return null;
        return .{ .text = text, .echo = echo };
    }
};

/// Whose turn it is: up to `answers` ours, from `none` on the server's.
const Waiting = enum {
    nothing,
    signature,
    answers,
    none,
    password,
    offer,
    questions,
    signed,

    fn forServer(w: Waiting) bool {
        return @backingInt(w) >= @backingInt(Waiting.none);
    }
};

pub const Client = struct {
    t: Transport,
    channels: channels.Channels = .{},
    user_buf: [max_user]u8 = undefined,
    user_len: usize,
    stage: enum { transport, service, login, open } = .transport,
    waiting: Waiting = .nothing,
    offered: keys.PublicKey = undefined,
    questions: u32 = 0,
    /// The session id and the request that is signed.
    sign_buf: [512 + keys.signature_blob_length]u8 = undefined,
    sign_len: usize = 0,

    pub fn init(gpa: std.mem.Allocator, config: transport.Config, user: []const u8) Error!Client {
        if (user.len > max_user) return error.MessageTooLong;
        var c: Client = .{ .t = try .init(gpa, .client, config), .user_len = user.len };
        @memcpy(c.user_buf[0..user.len], user);
        return c;
    }

    pub fn deinit(c: *Client) void {
        c.t.deinit();
    }

    pub fn acceptHostKey(c: *Client) Error!void {
        try c.t.acceptHostKey();
    }

    pub fn next(c: *Client) Error!?Event {
        while (true) {
            const event = try c.t.next() orelse return null;
            return (c.handle(event) catch |e| return c.t.fail(e)) orelse continue;
        }
    }

    fn handle(c: *Client, event: transport.Event) Error!?Event {
        const payload = switch (event) {
            .host_key => |k| return .{ .host_key = k },
            .disconnect => |d| return .{ .disconnect = .{ .reason = d.reason, .text = d.text } },
            .ready => {
                var w = c.t.writer();
                try w.byte(transport.Message.service_request);
                try w.string("ssh-userauth");
                try c.t.send(w.written());
                c.stage = .service;
                return null;
            },
            .message => |m| m,
        };
        switch (c.stage) {
            .transport => return error.ProtocolError,
            .service => {
                var r: wire.Reader = .init(payload[1..]);
                if (payload[0] != transport.Message.service_accept) return error.ProtocolError;
                if (!std.mem.eql(u8, try r.string(), "ssh-userauth")) return error.ProtocolError;
                try r.end();
                c.stage = .login;
                // Asks which ways there are.
                var w = try c.request("none");
                try c.sendRequest(&w, .none);
                return null;
            },
            .login => return c.handleLogin(payload),
            .open => {
                if (payload[0] < channels.Message.global_request) return error.ProtocolError;
                const e = try c.channels.handle(&c.t, payload) orelse return null;
                return .{ .channel = e };
            },
        }
    }

    fn handleLogin(c: *Client, payload: []const u8) Error!?Event {
        var r: wire.Reader = .init(payload[1..]);
        if (payload[0] == Message.banner) {
            const text = try r.string();
            _ = try r.string(); // language
            try r.end();
            return .{ .banner = text };
        }
        const waited = c.waiting;
        if (!waited.forServer()) return error.ProtocolError;
        c.waiting = .nothing;
        switch (payload[0]) {
            Message.success => {
                try r.end();
                c.stage = .open;
                c.t.setAuthenticated();
                return .open;
            },
            Message.failure => {
                const methods = try r.nameList();
                const partial = try r.boolean();
                try r.end();
                return .{ .login = .{ .methods = methods, .partial = partial } };
            },
            Message.answer => switch (waited) {
                .offer => {
                    const algorithm = try r.string();
                    const key = try keys.PublicKey.fromBlob(try r.string());
                    try r.end();
                    if (!std.mem.eql(u8, algorithm, keys.algorithm) or !key.eql(c.offered)) return error.ProtocolError;
                    c.waiting = .signature;
                    c.sign_len = (try c.signedPart()).len;
                    return .{ .sign = c.sign_buf[0..c.sign_len] };
                },
                .password => {
                    const text = try r.string();
                    _ = try r.string();
                    try r.end();
                    return .{ .password_expired = text };
                },
                .questions => {
                    const name = try r.string();
                    const instruction = try r.string();
                    _ = try r.string();
                    const count = try r.int();
                    if (count > max_prompts) return error.ProtocolError;
                    const rest = r;
                    for (0..count) |_| {
                        _ = try r.string();
                        _ = try r.boolean();
                    }
                    try r.end();
                    c.questions = count;
                    c.waiting = .answers;
                    return .{ .questions = .{ .name = name, .instruction = instruction, .count = count, .rest = rest } };
                },
                else => return error.ProtocolError,
            },
            else => return error.ProtocolError,
        }
    }

    /// `string session id`, then the request as it will be sent, up to the signature (RFC 4252
    /// section 7).
    fn signedPart(c: *Client) Error![]const u8 {
        var w: wire.Writer = .init(&c.sign_buf);
        try w.string(&(c.t.session_id orelse return error.ProtocolError));
        try c.writeRequest(&w, "publickey");
        try w.boolean(true);
        try w.string(keys.algorithm);
        try w.string(&c.offered.blob());
        return w.written();
    }

    fn writeRequest(c: *const Client, w: *wire.Writer, method: []const u8) Error!void {
        try w.byte(Message.request);
        try w.string(c.user_buf[0..c.user_len]);
        try w.string("ssh-connection");
        try w.string(method);
    }

    fn request(c: *Client, method: []const u8) Error!wire.Writer {
        if (c.stage != .login or c.waiting != .nothing) return error.ProtocolError;
        var w = c.t.writer();
        try c.writeRequest(&w, method);
        return w;
    }

    fn sendRequest(c: *Client, w: *wire.Writer, waiting: Waiting) Error!void {
        defer std.crypto.secureZero(u8, w.written());
        try c.t.send(w.written());
        c.waiting = waiting;
    }

    /// Asks whether this key would do: then comes `sign`, or `login` again.
    pub fn offerKey(c: *Client, key: keys.PublicKey) Error!void {
        var w = try c.request("publickey");
        try w.boolean(false);
        try w.string(keys.algorithm);
        try w.string(&key.blob());
        c.offered = key;
        try c.sendRequest(&w, .offer);
    }

    /// The signature `sign` asked for.
    pub fn signature(c: *Client, sig: [64]u8) Error!void {
        if (c.stage != .login or c.waiting != .signature) return error.ProtocolError;
        var w: wire.Writer = .{ .buf = &c.sign_buf, .pos = c.sign_len };
        try w.string(&keys.signatureBlob(sig));
        // All but the session id.
        try c.t.send(w.written()[4 + 32 ..]);
        c.waiting = .signed;
    }

    /// Instead of `signature`: the key cannot sign after all. The next `login` does not come by
    /// itself.
    pub fn withdrawKey(c: *Client) void {
        if (c.waiting == .signature) c.waiting = .nothing;
    }

    pub fn password(c: *Client, text: []const u8) Error!void {
        var w = try c.request("password");
        try w.boolean(false);
        try w.string(text);
        try c.sendRequest(&w, .password);
    }

    pub fn interactive(c: *Client) Error!void {
        var w = try c.request("keyboard-interactive");
        try w.string("");
        try w.string("");
        try c.sendRequest(&w, .questions);
    }

    /// One answer for each of the `questions`.
    pub fn answer(c: *Client, answers: []const []const u8) Error!void {
        if (c.stage != .login or c.waiting != .answers or answers.len != c.questions) return error.ProtocolError;
        var w = c.t.writer();
        try w.byte(Message.info_response);
        try w.int(c.questions);
        for (answers) |a| try w.string(a);
        try c.sendRequest(&w, .questions);
    }
};
