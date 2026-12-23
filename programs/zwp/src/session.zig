//! Per-connection state on each side: the handshake, the negotiated version, and the
//! object table that every message's target and object arguments are checked against.

const std = @import("std");
const p = @import("protocol.zig");
const codec = @import("codec.zig");
const objects = @import("objects.zig");
const ProtocolError = @import("errors.zig").ProtocolError;

/// zcomp's view of one client.
pub const ServerSession = struct {
    objects: objects.ObjectTable,
    /// 0 until `hello`; then the negotiated version.
    version: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, limits: objects.Limits) !ServerSession {
        return .{ .objects = try objects.ObjectTable.init(allocator, limits) };
    }

    pub fn deinit(s: *ServerSession, allocator: std.mem.Allocator) void {
        s.objects.deinit(allocator);
    }

    /// Decode and check one request: everything `codec.decodeRequest` checks, then the
    /// handshake order, the target object's owner and kind, object arguments, and new ids.
    /// A request that passes is applied to the object table (creates and destroys).
    pub fn receive(s: *ServerSession, datagram: []const u8, fds_received: usize, scratch: *codec.Scratch) ProtocolError!codec.Decoded(p.Request) {
        const d = try codec.decodeRequest(datagram, fds_received, scratch);
        const op = std.meta.activeTag(d.body);
        if (s.version == 0) {
            if (op != .hello) return error.HelloRequired;
        } else if (op == .hello) return error.DuplicateHello;
        if (s.version != 0 and p.requestSince(op) > s.version) return error.UnknownOpcode;
        try checkTarget(&s.objects, d.header.object_id, p.requestTarget(op));
        try apply(&s.objects, d.header.object_id, d.body);
        if (d.body == .hello) {
            const asked = d.body.hello.protocol_version;
            if (asked < p.version_min) return error.UnsupportedVersion;
            s.version = @min(asked, p.version_max);
        }
        return d;
    }

    /// The `welcome` answering the client's `hello`.
    pub fn welcome(s: *const ServerSession, scale: u32, keymap_name: []const u8) p.Event {
        return .{ .welcome = .{ .version = s.version, .scale = scale, .keymap_name = keymap_name } };
    }
};

/// The client's view of its connection.
pub const ClientSession = struct {
    objects: objects.ObjectTable,
    /// 0 until `welcome`; then the version zcomp chose.
    version: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, limits: objects.Limits) !ClientSession {
        return .{ .objects = try objects.ObjectTable.init(allocator, limits) };
    }

    pub fn deinit(s: *ClientSession, allocator: std.mem.Allocator) void {
        s.objects.deinit(allocator);
    }

    /// Record a request the client is about to send: creates and destroys change the table.
    pub fn sent(s: *ClientSession, object_id: u32, req: p.Request) ProtocolError!void {
        try checkTarget(&s.objects, object_id, p.requestTarget(req));
        try apply(&s.objects, object_id, req);
    }

    pub const Received = struct {
        header: @import("wire.zig").Header,
        body: p.Event,
        /// The event names an object this client has already destroyed (it crossed the
        /// destroy in flight). Drop it; it is not an error.
        stale: bool,
    };

    pub fn receive(s: *ClientSession, datagram: []const u8, fds_received: usize, scratch: *codec.Scratch) ProtocolError!Received {
        const d = try codec.decodeEvent(datagram, fds_received, scratch);
        const op = std.meta.activeTag(d.body);
        if (s.version == 0) {
            if (op != .welcome and op != .protocol_error) return error.HelloRequired;
        } else if (op == .welcome) return error.DuplicateHello;
        if (s.version != 0 and p.eventSince(op) > s.version) return error.UnknownOpcode;
        const want = p.eventTarget(op);
        var stale = false;
        if (s.objects.kindOf(d.header.object_id)) |kind| {
            if (kind != want) return error.WrongObjectKind;
        } else {
            // Only window and buffer events can outlive their object; anything else naming
            // an unknown id is malformed.
            if (want == .connection) return error.WrongObjectKind;
            stale = true;
        }
        if (d.body == .welcome) {
            const v = d.body.welcome.version;
            if (v < p.version_min or v > p.version_max) return error.UnsupportedVersion;
            s.version = v;
        }
        return .{ .header = d.header, .body = d.body, .stale = stale };
    }
};

/// The message's target exists, is this client's, and is the kind the opcode acts on.
fn checkTarget(t: *const objects.ObjectTable, object_id: u32, want: p.ObjectKind) ProtocolError!void {
    const kind = t.kindOf(object_id) orelse return error.NotOwned;
    if (kind != want) return error.WrongObjectKind;
}

/// A buffer argument: 0 (none) or a buffer this client owns.
fn checkBufferArg(t: *const objects.ObjectTable, id: u32) ProtocolError!void {
    if (id == 0) return;
    const kind = t.kindOf(id) orelse return error.NotOwned;
    if (kind != .buffer) return error.WrongObjectKind;
}

/// Check object arguments and apply creates and destroys. Leaves the table unchanged on error.
fn apply(t: *objects.ObjectTable, object_id: u32, req: p.Request) ProtocolError!void {
    switch (req) {
        .window_create => |m| try t.add(m.new_id, .window),
        .buffer_create => |m| try t.add(m.new_id, .buffer),
        .window_destroy, .buffer_destroy => t.remove(object_id),
        .attach => |m| try checkBufferArg(t, m.buffer),
        .set_cursor => |m| try checkBufferArg(t, m.buffer),
        else => {},
    }
}
