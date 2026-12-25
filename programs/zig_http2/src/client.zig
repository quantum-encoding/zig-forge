//! A blocking HTTP/2 client over a `std.Io.Reader` and `std.Io.Writer`: `fetch` for one
//! request, `start` and `finish` for several at once on the same connection.
//!
//! The caller connects and, for https, brings the TLS stream on which "h2" was negotiated.
//! There is no redirect, retry, cookie or proxy handling here.

const std = @import("std");
const connection = @import("connection.zig");
const Field = @import("hpack.zig").Field;
const ErrorCode = @import("frame.zig").ErrorCode;
const copyFields = @import("server.zig").copyFields;

const Allocator = std.mem.Allocator;
const Connection = connection.Connection;

pub const Request = struct {
    method: []const u8 = "GET",
    scheme: []const u8 = "http",
    authority: []const u8,
    path: []const u8 = "/",
    /// Regular fields, names in lower case. `content-length` is added when there is a body.
    fields: []const Field = &.{},
    /// Must stay valid until the response is finished.
    body: []const u8 = "",
};

pub const Response = struct {
    arena: std.heap.ArenaAllocator,
    status: u16,
    fields: []const Field,
    body: []const u8,
    trailers: []const Field,

    pub fn deinit(r: *Response) void {
        r.arena.deinit();
        r.* = undefined;
    }

    /// The first field of this (lower-case) name.
    pub fn get(r: *const Response, name: []const u8) ?[]const u8 {
        for (r.fields) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
        return null;
    }
};

pub const Error = connection.OpenError || error{
    ReadFailed,
    WriteFailed,
    /// The peer closed the stream of octets, or broke the protocol, with the answer missing.
    ConnectionLost,
    /// The server reset the stream; `last_reset` has its code. The request may have been acted on.
    StreamReset,
    /// The server did not process the request (GOAWAY, REFUSED_STREAM): safe to send again.
    NotProcessed,
    /// Content over `max_response_body`.
    ResponseTooLarge,
    /// `finish` was given a number that `start` did not return, or the same one twice.
    UnknownRequest,
};

pub const Options = struct {
    connection: connection.Config = .{ .stream_window = 1 << 20, .connection_window = 4 << 20 },
    max_response_body: usize = 16 << 20,
};

const Exchange = struct {
    id: u31,
    arena: std.heap.ArenaAllocator,
    upload: []const u8,
    status: u16 = 0,
    fields: []const Field = &.{},
    body: std.ArrayList(u8) = .empty,
    trailers: []const Field = &.{},
    outcome: ?(Error!void) = null,
};

pub const Client = struct {
    gpa: Allocator,
    conn: Connection,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    options: Options,
    exchanges: std.ArrayList(*Exchange) = .empty,
    last_reset: ErrorCode = .no_error,
    /// Set when the server broke the protocol.
    failure: ?@FieldType(connection.Event, "failed") = null,

    pub fn init(gpa: Allocator, reader: *std.Io.Reader, writer: *std.Io.Writer, options: Options, clock: connection.Clock) Allocator.Error!Client {
        return .{ .gpa = gpa, .conn = try .init(gpa, .client, options.connection, clock), .reader = reader, .writer = writer, .options = options };
    }

    /// Does not write: call `close` first to say goodbye.
    pub fn deinit(c: *Client) void {
        for (c.exchanges.items) |x| c.destroy(x);
        c.exchanges.deinit(c.gpa);
        c.conn.deinit();
        c.* = undefined;
    }

    /// Send GOAWAY. The stream of octets is the caller's to close.
    pub fn close(c: *Client) Error!void {
        try c.conn.shutdown();
        try c.flush();
    }

    pub fn fetch(c: *Client, request: Request) Error!Response {
        return c.finish(try c.start(request));
    }

    /// Queue a request and return its number for `finish`.
    pub fn start(c: *Client, request: Request) Error!u31 {
        const id = try c.begin(request);
        try c.flush();
        return id;
    }

    fn begin(c: *Client, request: Request) Error!u31 {
        const x = try c.gpa.create(Exchange);
        x.* = .{ .id = 0, .arena = .init(c.gpa), .upload = request.body };
        errdefer c.destroy(x);
        const list = try x.arena.allocator().alloc(Field, request.fields.len + 5);
        list[0..4].* = .{
            .{ .name = ":method", .value = request.method },
            .{ .name = ":scheme", .value = request.scheme },
            .{ .name = ":authority", .value = request.authority },
            .{ .name = ":path", .value = request.path },
        };
        @memcpy(list[4..][0..request.fields.len], request.fields);
        var n = 4 + request.fields.len;
        var digits: [20]u8 = undefined;
        if (request.body.len > 0) {
            for (request.fields) |f| if (std.mem.eql(u8, f.name, "content-length")) return error.InvalidFields;
            list[n] = .{ .name = "content-length", .value = std.fmt.bufPrint(&digits, "{d}", .{request.body.len}) catch return error.InvalidFields };
            n += 1;
        }
        try c.exchanges.ensureUnusedCapacity(c.gpa, 1);
        x.id = try c.conn.open(list[0..n], request.body.len == 0);
        try c.exchanges.append(c.gpa, x);
        return x.id;
    }

    /// Wait for the response to a request. The others go on meanwhile.
    pub fn finish(c: *Client, id: u31) Error!Response {
        const x = c.find(id) orelse return error.UnknownRequest;
        while (x.outcome == null) try c.step();
        for (c.exchanges.items, 0..) |y, i| if (y == x) {
            _ = c.exchanges.swapRemove(i);
            break;
        };
        x.outcome.? catch |e| {
            c.destroy(x);
            return e;
        };
        defer c.gpa.destroy(x);
        return .{ .arena = x.arena, .status = x.status, .fields = x.fields, .body = x.body.items, .trailers = x.trailers };
    }

    fn destroy(c: *Client, x: *Exchange) void {
        x.arena.deinit();
        c.gpa.destroy(x);
    }

    fn find(c: *Client, id: u31) ?*Exchange {
        for (c.exchanges.items) |x| if (x.id == id) return x;
        return null;
    }

    /// Send what can be sent, then take in what one read brings.
    fn step(c: *Client) Error!void {
        try c.flush();
        const bytes = c.reader.peekGreedy(1) catch |e| switch (e) {
            error.EndOfStream => return c.lose(),
            error.ReadFailed => return error.ReadFailed,
        };
        defer c.reader.toss(bytes.len);
        var rest: []const u8 = bytes;
        while (rest.len > 0) {
            const got = try c.conn.receive(rest);
            rest = rest[got.consumed..];
            if (got.event) |e| try c.on(e);
        }
    }

    fn flush(c: *Client) Error!void {
        while (true) {
            for (c.exchanges.items) |x| {
                if (x.upload.len == 0) continue;
                const n = c.conn.sendData(x.id, x.upload, true) catch |e| switch (e) {
                    // The server answered, or reset, without wanting the rest.
                    error.StreamClosed, error.ConnectionClosed => x.upload.len,
                    else => return e,
                };
                x.upload = x.upload[n..];
            }
            const out = c.conn.pendingOutput();
            if (out.len == 0) break;
            try c.writer.writeAll(out);
            c.conn.outputSent(out.len);
        }
        try c.writer.flush();
    }

    fn lose(c: *Client) void {
        for (c.exchanges.items) |x| if (x.outcome == null) {
            x.outcome = error.ConnectionLost;
        };
    }

    fn on(c: *Client, event: connection.Event) Error!void {
        switch (event) {
            .response => |r| {
                const x = c.find(r.stream) orelse return;
                x.status = r.head.status;
                x.fields = try copyFields(x.arena.allocator(), r.fields);
                if (r.end_stream) try c.complete(x);
            },
            .data => |d| {
                try c.conn.release(d.stream, d.bytes.len);
                const x = c.find(d.stream) orelse return;
                if (x.outcome != null) return;
                if (x.body.items.len + d.bytes.len > c.options.max_response_body) {
                    x.outcome = error.ResponseTooLarge;
                    return c.conn.reset(d.stream, .cancel);
                }
                try x.body.appendSlice(x.arena.allocator(), d.bytes);
                if (d.end_stream) try c.complete(x);
            },
            .trailers => |t| {
                const x = c.find(t.stream) orelse return;
                x.trailers = try copyFields(x.arena.allocator(), t.fields);
                try c.complete(x);
            },
            .reset => |r| {
                const x = c.find(r.stream) orelse return;
                // §8.1: NO_ERROR after a complete response only stops the upload.
                if (x.outcome != null) return;
                c.last_reset = r.code;
                x.outcome = if (r.code == .refused_stream and r.by_peer) error.NotProcessed else error.StreamReset;
            },
            .goaway => |g| for (c.exchanges.items) |x| {
                if (x.outcome == null and x.id > g.last_stream) x.outcome = error.NotProcessed;
            },
            .failed => |f| {
                c.failure = f;
                c.lose();
            },
            .informational, .window, .settings, .pong => {},
            .request, .request_too_large => {},
        }
    }

    /// The response is whole. If the server did not want all of the request, stop sending it.
    fn complete(c: *Client, x: *Exchange) Error!void {
        x.outcome = {};
        if (x.upload.len > 0) {
            x.upload = "";
            try c.conn.reset(x.id, .cancel);
        }
    }
};
