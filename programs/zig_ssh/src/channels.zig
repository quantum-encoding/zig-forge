//! The connection protocol (RFC 4254) for either side: sessions, their requests, and flow
//! control. No forwarding of ports, sockets or agents: a client refuses every channel its
//! server asks for, and a server takes sessions only.

const std = @import("std");
const wire = @import("wire.zig");
const transport = @import("transport.zig");
const Transport = transport.Transport;
const Error = transport.Error;

pub const Message = struct {
    pub const global_request = 80;
    pub const request_success = 81;
    pub const request_failure = 82;
    pub const open = 90;
    pub const open_confirmation = 91;
    pub const open_failure = 92;
    pub const window_adjust = 93;
    pub const data = 94;
    pub const extended_data = 95;
    pub const eof = 96;
    pub const close = 97;
    pub const request = 98;
    pub const success = 99;
    pub const failure = 100;
};

pub const stderr = 1;
/// What a peer may send us in one message, and what we send at most.
pub const max_data = 32768;
pub const window = 2 << 20;
/// `write` takes no more once this much output waits.
const output_high = 256 << 10;
const max_channels = 10;
const max_replies = 16;

pub const Id = u32;

pub const PtyRequest = struct {
    term: []const u8,
    columns: u32,
    rows: u32,
    width: u32 = 0,
    height: u32 = 0,
    /// RFC 4254 section 8: an opcode and a uint32 each, ended by 0.
    modes: []const u8 = "",
};

pub const Size = struct { columns: u32, rows: u32, width: u32 = 0, height: u32 = 0 };

/// A request on a session. The strings are the peer's.
pub const Request = union(enum) {
    pty: PtyRequest,
    env: struct { name: []const u8, value: []const u8 },
    shell,
    exec: []const u8,
    subsystem: []const u8,
    window_change: Size,
    signal: []const u8,
    exit_status: u32,
    exit_signal: struct { name: []const u8, core: bool, text: []const u8 },
};

/// What a reply answers.
pub const Asked = enum { pty, env, shell, exec, subsystem };

pub const Event = union(enum) {
    opened: Id,
    open_failed: struct { id: Id, reason: u32, text: []const u8 },
    /// Say `consumed` when the bytes are dealt with; until then the peer's window stays smaller.
    data: struct { id: Id, bytes: []const u8 },
    /// `kind` 1 is stderr.
    extended_data: struct { id: Id, kind: u32, bytes: []const u8 },
    /// The peer sends no more data. We still may.
    eof: Id,
    /// The channel is gone, its number free.
    closed: Id,
    /// To be answered with `reply` before the next call of `next`; without that it is refused
    /// when the next request comes.
    request: struct { id: Id, request: Request },
    reply: struct { id: Id, asked: Asked, ok: bool },
    /// The peer has answered `keepalive`.
    alive,
};

const Channel = struct {
    state: enum { free, opening, open } = .free,
    remote: u32 = 0,
    receive_window: u32 = 0,
    /// Dealt with, and not yet given back.
    consumed: u32 = 0,
    /// Received, and not yet dealt with.
    held: u32 = 0,
    send_window: u32 = 0,
    max_send: u32 = 0,
    sent_eof: bool = false,
    got_eof: bool = false,
    sent_close: bool = false,
    owes_reply: bool = false,
    asked: [max_replies]Asked = undefined,
    asked_len: u8 = 0,
};

pub const Channels = struct {
    list: [max_channels]Channel = @splat(.{}),
    /// For a server: how many sessions a client may have at once.
    max_sessions: u32 = 0,
    keepalives: u8 = 0,

    fn get(c: *Channels, id: Id) error{NoChannel}!*Channel {
        if (id >= c.list.len or c.list[id].state == .free) return error.NoChannel;
        return &c.list[id];
    }

    fn free(c: *Channels) ?Id {
        for (&c.list, 0..) |*ch, i| if (ch.state == .free) return @intCast(i);
        return null;
    }

    pub const CallError = Error || error{ NoChannel, TooMany };

    // ---- what we do ----

    pub fn openSession(c: *Channels, t: *Transport) CallError!Id {
        const id = c.free() orelse return error.TooMany;
        var w = t.writer();
        try w.byte(Message.open);
        try w.string("session");
        try w.int(id);
        try w.int(window);
        try w.int(max_data);
        try t.send(w.written());
        c.list[id] = .{ .state = .opening, .receive_window = window };
        return id;
    }

    /// Takes as much as may be sent now; 0 while the peer's window is full, much output waits,
    /// or keys are being exchanged.
    pub fn write(c: *Channels, t: *Transport, id: Id, bytes: []const u8) CallError!usize {
        return c.writeKind(t, id, null, bytes);
    }

    pub fn writeStderr(c: *Channels, t: *Transport, id: Id, bytes: []const u8) CallError!usize {
        return c.writeKind(t, id, stderr, bytes);
    }

    fn writeKind(c: *Channels, t: *Transport, id: Id, kind: ?u32, bytes: []const u8) CallError!usize {
        const ch = try c.get(id);
        if (ch.state != .open or ch.sent_eof or ch.sent_close) return error.NoChannel;
        var done: usize = 0;
        while (done < bytes.len and t.canSend() and t.pendingOutput().len < output_high) {
            const n = @min(bytes.len - done, ch.send_window, ch.max_send, max_data);
            if (n == 0) break;
            var w = t.writer();
            try w.byte(if (kind == null) Message.data else Message.extended_data);
            try w.int(ch.remote);
            if (kind) |k| try w.int(k);
            try w.string(bytes[done..][0..n]);
            try t.send(w.written());
            ch.send_window -= @intCast(n);
            done += n;
        }
        return done;
    }

    /// `len` bytes of the data events are dealt with: the peer may send as many more. No more
    /// counts than the channel has received: the bytes may be those of a channel that is closed,
    /// whose number the peer has got again.
    pub fn consumed(c: *Channels, t: *Transport, id: Id, len: usize) CallError!void {
        const ch = c.get(id) catch return;
        const n: u32 = @intCast(@min(len, ch.held));
        ch.held -= n;
        ch.consumed += n;
        if (ch.consumed < window / 2 or ch.got_eof or ch.sent_close) return;
        try c.sendInt(t, Message.window_adjust, ch.remote, ch.consumed);
        ch.receive_window += ch.consumed;
        ch.consumed = 0;
    }

    fn sendInt(_: *Channels, t: *Transport, kind: u8, remote: u32, value: ?u32) Error!void {
        var buf: [9]u8 = undefined;
        var w: wire.Writer = .init(&buf);
        try w.byte(kind);
        try w.int(remote);
        if (value) |v| try w.int(v);
        try t.send(w.written());
    }

    pub fn sendEof(c: *Channels, t: *Transport, id: Id) CallError!void {
        const ch = try c.get(id);
        if (ch.state != .open or ch.sent_eof or ch.sent_close) return;
        try c.sendInt(t, Message.eof, ch.remote, null);
        ch.sent_eof = true;
    }

    /// The channel stays until the peer has closed it too: see `Event.closed`.
    pub fn close(c: *Channels, t: *Transport, id: Id) CallError!void {
        const ch = try c.get(id);
        if (ch.state != .open or ch.sent_close) return;
        try c.sendInt(t, Message.close, ch.remote, null);
        ch.sent_close = true;
    }

    /// Asks for a pty, a variable, a shell, a command or a subsystem, and is answered by
    /// `Event.reply`; or tells of a new size, a signal or the end of a command, and is not.
    pub fn send(c: *Channels, t: *Transport, id: Id, request: Request) CallError!void {
        const ch = try c.get(id);
        if (ch.state != .open or ch.sent_close) return error.NoChannel;
        const asked: ?Asked = switch (request) {
            .pty => .pty,
            .env => .env,
            .shell => .shell,
            .exec => .exec,
            .subsystem => .subsystem,
            else => null,
        };
        if (asked != null and ch.asked_len == max_replies) return error.TooMany;
        var w = t.writer();
        try w.byte(Message.request);
        try w.int(ch.remote);
        try w.string(switch (request) {
            .pty => "pty-req",
            .env => "env",
            .shell => "shell",
            .exec => "exec",
            .subsystem => "subsystem",
            .window_change => "window-change",
            .signal => "signal",
            .exit_status => "exit-status",
            .exit_signal => "exit-signal",
        });
        try w.boolean(asked != null);
        switch (request) {
            .pty => |p| {
                try w.string(p.term);
                for ([_]u32{ p.columns, p.rows, p.width, p.height }) |n| try w.int(n);
                try w.string(p.modes);
            },
            .env => |e| {
                try w.string(e.name);
                try w.string(e.value);
            },
            .shell => {},
            .exec, .subsystem, .signal => |s| try w.string(s),
            .window_change => |s| for ([_]u32{ s.columns, s.rows, s.width, s.height }) |n| try w.int(n),
            .exit_status => |n| try w.int(n),
            .exit_signal => |s| {
                try w.string(s.name);
                try w.boolean(s.core);
                try w.string(s.text);
                try w.string("");
            },
        }
        try t.send(w.written());
        if (asked) |a| {
            ch.asked[ch.asked_len] = a;
            ch.asked_len += 1;
        }
    }

    /// Answers `Event.request`. Does nothing if the peer wants no answer.
    pub fn reply(c: *Channels, t: *Transport, id: Id, ok: bool) CallError!void {
        const ch = c.get(id) catch return;
        if (!ch.owes_reply) return;
        ch.owes_reply = false;
        try c.sendInt(t, if (ok) Message.success else Message.failure, ch.remote, null);
    }

    /// Asks for a sign of life: `Event.alive`. False if earlier ones went unanswered.
    pub fn keepalive(c: *Channels, t: *Transport) Error!bool {
        if (c.keepalives == 3) return false;
        var w = t.writer();
        try w.byte(Message.global_request);
        try w.string("keepalive@openssh.com");
        try w.boolean(true);
        try t.send(w.written());
        c.keepalives += 1;
        return true;
    }

    // ---- what the peer does ----

    /// A message with a number from 80 to 127.
    pub fn handle(c: *Channels, t: *Transport, payload: []const u8) Error!?Event {
        var r: wire.Reader = .init(payload[1..]);
        switch (payload[0]) {
            Message.global_request => {
                _ = try r.string();
                if (try r.boolean()) try t.send(&.{Message.request_failure});
                return null;
            },
            Message.request_success, Message.request_failure => {
                if (c.keepalives == 0) return error.ProtocolError;
                c.keepalives -= 1;
                return .alive;
            },
            Message.open => return c.handleOpen(t, &r),
            Message.open_confirmation...Message.failure => {},
            else => {
                try t.unimplemented();
                return null;
            },
        }

        const id = try r.int();
        const ch = c.get(id) catch return error.ProtocolError;
        const opening = payload[0] == Message.open_confirmation or payload[0] == Message.open_failure;
        if (opening != (ch.state == .opening)) return error.ProtocolError;
        switch (payload[0]) {
            Message.open_confirmation => {
                ch.remote = try r.int();
                ch.send_window = try r.int();
                ch.max_send = try r.int();
                if (ch.max_send == 0) return error.ProtocolError;
                ch.state = .open;
                return .{ .opened = id };
            },
            Message.open_failure => {
                const reason = try r.int();
                const text = try r.string();
                ch.* = .{};
                return .{ .open_failed = .{ .id = id, .reason = reason, .text = text } };
            },
            Message.window_adjust => {
                ch.send_window = std.math.add(u32, ch.send_window, try r.int()) catch return error.ProtocolError;
                try r.end();
                return null;
            },
            Message.data, Message.extended_data => {
                const kind: ?u32 = if (payload[0] == Message.extended_data) try r.int() else null;
                const bytes = try r.string();
                try r.end();
                if (ch.got_eof or bytes.len > max_data or bytes.len > ch.receive_window) return error.ProtocolError;
                ch.receive_window -= @intCast(bytes.len);
                // Sent before the peer knew that we closed.
                if (ch.sent_close) return null;
                ch.held += @intCast(bytes.len);
                if (kind) |k| return .{ .extended_data = .{ .id = id, .kind = k, .bytes = bytes } };
                return .{ .data = .{ .id = id, .bytes = bytes } };
            },
            Message.eof => {
                try r.end();
                if (ch.got_eof) return error.ProtocolError;
                ch.got_eof = true;
                return if (ch.sent_close) null else .{ .eof = id };
            },
            Message.close => {
                try r.end();
                if (!ch.sent_close) try c.sendInt(t, Message.close, ch.remote, null);
                ch.* = .{};
                return .{ .closed = id };
            },
            Message.request => return c.handleRequest(t, id, ch, &r),
            Message.success, Message.failure => {
                try r.end();
                if (ch.asked_len == 0) return error.ProtocolError;
                const asked = ch.asked[0];
                ch.asked_len -= 1;
                std.mem.copyForwards(Asked, ch.asked[0..ch.asked_len], ch.asked[1 .. ch.asked_len + 1]);
                return .{ .reply = .{ .id = id, .asked = asked, .ok = payload[0] == Message.success } };
            },
            else => return error.ProtocolError,
        }
    }

    fn handleOpen(c: *Channels, t: *Transport, r: *wire.Reader) Error!?Event {
        const kind = try r.string();
        const remote = try r.int();
        const send_window = try r.int();
        const max_send = try r.int();
        var in_use: u32 = 0;
        for (c.list) |ch| in_use += @intFromBool(ch.state != .free);
        const refusal: u32 = if (t.role == .client)
            1 // administratively prohibited
        else if (!std.mem.eql(u8, kind, "session"))
            3 // unknown channel type
        else if (max_send == 0)
            2 // connect failed
        else if (in_use >= c.max_sessions)
            4 // resource shortage
        else
            0;
        const id = c.free();
        var w = t.writer();
        if (refusal != 0 or id == null) {
            try w.byte(Message.open_failure);
            try w.int(remote);
            try w.int(if (refusal != 0) refusal else 4);
            try w.string("not allowed");
            try w.string("");
            try t.send(w.written());
            return null;
        }
        try w.byte(Message.open_confirmation);
        try w.int(remote);
        try w.int(id.?);
        try w.int(window);
        try w.int(max_data);
        try t.send(w.written());
        c.list[id.?] = .{ .state = .open, .remote = remote, .receive_window = window, .send_window = send_window, .max_send = max_send };
        return .{ .opened = id.? };
    }

    fn handleRequest(c: *Channels, t: *Transport, id: Id, ch: *Channel, r: *wire.Reader) Error!?Event {
        const name = try r.string();
        const wants_reply = try r.boolean();
        // What the caller has not answered is refused: answers have to come in order.
        if (ch.owes_reply and !ch.sent_close) try c.sendInt(t, Message.failure, ch.remote, null);
        ch.owes_reply = false;
        const Kind = enum { @"pty-req", env, shell, exec, subsystem, @"window-change", signal, @"exit-status", @"exit-signal" };
        const kind = std.meta.stringToEnum(Kind, name);
        const from_server = kind == .@"exit-status" or kind == .@"exit-signal";
        if (kind == null or from_server != (t.role == .client) or ch.sent_close) {
            if (wants_reply and !ch.sent_close) try c.sendInt(t, Message.failure, ch.remote, null);
            return null;
        }
        const request: Request = switch (kind.?) {
            .@"pty-req" => .{ .pty = .{
                .term = try r.string(),
                .columns = try r.int(),
                .rows = try r.int(),
                .width = try r.int(),
                .height = try r.int(),
                .modes = try r.string(),
            } },
            .env => .{ .env = .{ .name = try r.string(), .value = try r.string() } },
            .shell => .shell,
            .exec => .{ .exec = try r.string() },
            .subsystem => .{ .subsystem = try r.string() },
            .@"window-change" => .{ .window_change = .{
                .columns = try r.int(),
                .rows = try r.int(),
                .width = try r.int(),
                .height = try r.int(),
            } },
            .signal => .{ .signal = try r.string() },
            .@"exit-status" => .{ .exit_status = try r.int() },
            .@"exit-signal" => signal: {
                const signal = try r.string();
                const core = try r.boolean();
                const text = try r.string();
                _ = try r.string(); // language
                break :signal .{ .exit_signal = .{ .name = signal, .core = core, .text = text } };
            },
        };
        try r.end();
        ch.owes_reply = wants_reply;
        return .{ .request = .{ .id = id, .request = request } };
    }
};
