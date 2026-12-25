//! An HTTP/2 server for one connection: whole requests to a handler, its responses back,
//! however many at a time the peer asks for.
//!
//! `Server` does no I/O (`receive`, `pendingOutput`, `outputSent`), so it fits an event loop
//! or a TLS connection. `serve` runs it over a `std.Io.Reader` and `std.Io.Writer`.
//!
//! The handler runs inside `receive`, one request at a time. A slow one holds up its own
//! connection, never another. A server that needs more uses `Connection` itself.

const std = @import("std");
const connection = @import("connection.zig");
const fields_mod = @import("fields.zig");
const Field = @import("hpack.zig").Field;
const ErrorCode = @import("frame.zig").ErrorCode;

const Allocator = std.mem.Allocator;
const Connection = connection.Connection;

pub const Request = struct {
    head: fields_mod.Request,
    /// All fields in order, pseudo-header fields too. A client may split `cookie` over several
    /// (RFC 9113 §8.2.3): join them with "; " before handing them to HTTP/1.1.
    fields: []const Field,
    body: []const u8,
    trailers: []const Field,

    /// The first regular field of this (lower-case) name.
    pub fn get(r: *const Request, name: []const u8) ?[]const u8 {
        for (r.fields) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
        return null;
    }
};

/// Content produced as the peer takes it.
pub const Source = struct {
    context: *anyopaque,
    /// Fill some of `buf`; 0 is the end. An error resets the stream.
    readFn: *const fn (context: *anyopaque, buf: []u8) anyerror!usize,
    /// Called once, whether or not everything was read.
    closeFn: ?*const fn (context: *anyopaque) void = null,
};

pub const Body = union(enum) { bytes: []const u8, source: Source };

pub const Response = struct {
    status: u16 = 200,
    /// Regular fields, names in lower case. `content-length` is added for `bytes`.
    fields: []const Field = &.{},
    body: Body = .{ .bytes = "" },
    trailers: []const Field = &.{},
};

pub const Handler = struct {
    context: *anyopaque,
    /// `arena` lives until the response has been sent: what the response points to can come
    /// from it. An error becomes a 500.
    handleFn: *const fn (context: *anyopaque, arena: Allocator, request: *const Request) anyerror!Response,
};

pub const Options = struct {
    connection: connection.Config = .{},
    /// Largest request content; more is answered 413.
    max_request_body: usize = 1 << 20,
    /// Requests not yet answered, all streams together, fields and content; more is 503.
    max_buffered: usize = 8 << 20,
};

const chunk_len = 16384;

const Exchange = struct {
    id: u31,
    arena: std.heap.ArenaAllocator,
    head: fields_mod.Request,
    fields: []const Field,
    /// Not in the arena, which would keep every size it grew through.
    body: std.ArrayList(u8) = .empty,
    trailers: []const Field = &.{},
    /// Counted against `max_buffered`.
    buffered: usize,
    response: ?struct {
        /// Of `bytes`, or of `chunk` for a source.
        rest: []const u8,
        source: ?Source,
        chunk: []u8 = &.{},
        /// Octets a source still owes to its own content-length.
        owed: ?u64,
        trailers: []const Field,
    } = null,

    fn destroy(x: *Exchange, gpa: Allocator) void {
        if (x.response) |r| if (r.source) |s| if (s.closeFn) |close| close(s.context);
        x.body.deinit(gpa);
        x.arena.deinit();
        gpa.destroy(x);
    }
};

pub const Server = struct {
    gpa: Allocator,
    conn: Connection,
    handler: Handler,
    options: Options,
    exchanges: std.ArrayList(*Exchange) = .empty,
    buffered: usize = 0,
    /// Set when the peer broke the protocol. Send what is pending, then close.
    failure: ?@FieldType(connection.Event, "failed") = null,

    pub fn init(gpa: Allocator, options: Options, clock: connection.Clock, handler: Handler) Allocator.Error!Server {
        return .{ .gpa = gpa, .conn = try .init(gpa, .server, options.connection, clock), .handler = handler, .options = options };
    }

    pub fn deinit(s: *Server) void {
        for (s.exchanges.items) |x| x.destroy(s.gpa);
        s.exchanges.deinit(s.gpa);
        s.conn.deinit();
        s.* = undefined;
    }

    pub fn pendingOutput(s: *const Server) []const u8 {
        return s.conn.pendingOutput();
    }

    /// The first `n` octets of `pendingOutput` were sent; the room is filled with more content.
    pub fn outputSent(s: *Server, n: usize) Allocator.Error!void {
        s.conn.outputSent(n);
        try s.pump();
    }

    /// Nothing more will happen: close when the output is sent.
    pub fn isDone(s: *const Server) bool {
        if (s.failure != null) return true;
        return s.conn.goaway_sent != null and s.conn.streamCount() == 0;
    }

    /// Finish the requests at hand and take no more.
    pub fn shutdown(s: *Server) Allocator.Error!void {
        try s.conn.shutdown();
    }

    /// Octets from the peer, all of them used. Send the output before giving it more.
    pub fn receive(s: *Server, bytes: []const u8) Allocator.Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            const got = try s.conn.receive(rest);
            rest = rest[got.consumed..];
            if (got.event) |e| try s.on(e);
        }
        try s.pump();
    }

    fn on(s: *Server, event: connection.Event) Allocator.Error!void {
        switch (event) {
            .request => |r| {
                var size: usize = 0;
                for (r.fields) |f| size += f.name.len + f.value.len + @sizeOf(Field);
                if (s.buffered + size > s.options.max_buffered) return s.refuse(r.stream, "503");
                const x = try s.begin(r.stream, r.fields, size);
                if (r.end_stream) return s.answer(x);
                if (r.head.content_length) |n| if (n > s.options.max_request_body) return s.refuse(r.stream, "413");
                for (r.fields) |f| {
                    if (std.mem.eql(u8, f.name, "expect") and std.ascii.eqlIgnoreCase(f.value, "100-continue")) {
                        s.conn.respond(r.stream, &.{.{ .name = ":status", .value = "100" }}, false) catch |e| try s.sendFailed(x, e);
                        break;
                    }
                }
            },
            .request_too_large => |r| try s.refuse(r.stream, "431"),
            .data => |d| {
                // Memory is bounded by the limits below, so the window need not be.
                try s.conn.release(d.stream, d.bytes.len);
                const x = s.find(d.stream) orelse return;
                if (x.response != null) return;
                if (x.body.items.len + d.bytes.len > s.options.max_request_body) return s.refuse(d.stream, "413");
                if (s.buffered + d.bytes.len > s.options.max_buffered) return s.refuse(d.stream, "503");
                try x.body.appendSlice(s.gpa, d.bytes);
                x.buffered += d.bytes.len;
                s.buffered += d.bytes.len;
                if (d.end_stream) try s.answer(x);
            },
            .trailers => |t| {
                const x = s.find(t.stream) orelse return;
                // One list per stream, itself bounded by max_header_list_size.
                x.trailers = try copyFields(x.arena.allocator(), t.fields);
                try s.answer(x);
            },
            .reset => |r| if (s.find(r.stream)) |x| s.end(x),
            .failed => |f| {
                s.failure = f;
                while (s.exchanges.items.len > 0) s.end(s.exchanges.items[0]);
            },
            // The peer opens no more streams, and closes when it has its answers. Until then it
            // may still ask for PING (§6.8).
            .goaway => {},
            .window, .settings, .pong => {},
            .response, .informational => {},
        }
    }

    fn find(s: *Server, id: u31) ?*Exchange {
        for (s.exchanges.items) |x| if (x.id == id) return x;
        return null;
    }

    fn begin(s: *Server, id: u31, list: []const Field, size: usize) Allocator.Error!*Exchange {
        const x = try s.gpa.create(Exchange);
        x.* = .{ .id = id, .arena = .init(s.gpa), .head = undefined, .fields = &.{}, .buffered = size };
        errdefer x.destroy(s.gpa);
        x.fields = try copyFields(x.arena.allocator(), list);
        // Of the copy, so that its slices live as long.
        x.head = fields_mod.request(x.fields) catch .{ .method = "" };
        try s.exchanges.append(s.gpa, x);
        s.buffered += size;
        return x;
    }

    fn end(s: *Server, x: *Exchange) void {
        for (s.exchanges.items, 0..) |y, i| if (y == x) {
            _ = s.exchanges.orderedRemove(i);
            break;
        };
        s.buffered -= x.buffered;
        x.destroy(s.gpa);
    }

    /// Answer without the handler, and tell the peer to stop sending (§8.1).
    fn refuse(s: *Server, id: u31, status: []const u8) Allocator.Error!void {
        if (s.find(id)) |x| s.end(x);
        s.conn.respond(id, &.{ .{ .name = ":status", .value = status }, .{ .name = "content-length", .value = "0" } }, true) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return s.conn.reset(id, .internal_error),
        };
        try s.conn.reset(id, .no_error);
    }

    fn sendFailed(s: *Server, x: *Exchange, e: connection.SendError) Allocator.Error!void {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        try s.conn.reset(x.id, .internal_error);
        s.end(x);
    }

    fn answer(s: *Server, x: *Exchange) Allocator.Error!void {
        const request: Request = .{ .head = x.head, .fields = x.fields, .body = x.body.items, .trailers = x.trailers };
        const failed: Response = .{ .status = 500 };
        const response = s.handler.handleFn(s.handler.context, x.arena.allocator(), &request) catch failed;
        s.sendHead(x, response) catch |e| {
            closeSource(response);
            // Fields the peer would call malformed, or too many: the handler's mistake.
            if (e != error.InvalidFields and e != error.HeaderListTooLarge) return s.sendFailed(x, e);
            s.sendHead(x, failed) catch |e2| return s.sendFailed(x, e2);
        };
        // Nothing was left to send after the head.
        if (x.response == null) s.end(x);
    }

    fn sendHead(s: *Server, x: *Exchange, r: Response) connection.SendError!void {
        const a = x.arena.allocator();
        if (r.status < 200 or r.status > 999) return error.InvalidFields;
        const list = try a.alloc(Field, r.fields.len + 2);
        var status: [3]u8 = undefined;
        _ = std.fmt.bufPrint(&status, "{d}", .{r.status}) catch return error.InvalidFields;
        list[0] = .{ .name = ":status", .value = &status };
        @memcpy(list[1..][0..r.fields.len], r.fields);
        var n = 1 + r.fields.len;
        const no_content = r.status == 204 or r.status == 304;
        const silent = no_content or x.head.isHead();
        var length = (try given(r.fields)) orelse null;
        var digits: [20]u8 = undefined;
        if (r.body == .bytes) {
            const len = r.body.bytes.len;
            if (length) |l| {
                // A HEAD or 304 may describe content it does not have.
                if (l != len and !silent) return error.InvalidFields;
            } else if (!no_content) {
                list[n] = .{ .name = "content-length", .value = std.fmt.bufPrint(&digits, "{d}", .{len}) catch return error.InvalidFields };
                n += 1;
            }
            length = null;
        }
        const nothing = silent or (r.body == .bytes and r.body.bytes.len == 0);
        // Checked now, while a 500 is still possible.
        fields_mod.trailers(r.trailers) catch return error.InvalidFields;
        const end_now = nothing and (silent or r.trailers.len == 0);
        try s.conn.respond(x.id, list[0..n], end_now);
        if (end_now) {
            closeSource(r);
            return;
        }
        x.response = .{
            .rest = if (r.body == .bytes) r.body.bytes else "",
            .source = if (r.body == .source) r.body.source else null,
            .owed = length,
            .trailers = r.trailers,
        };
    }

    fn closeSource(r: Response) void {
        if (r.body == .source) if (r.body.source.closeFn) |close| close(r.body.source.context);
    }

    /// The handler's own content-length.
    fn given(list: []const Field) error{InvalidFields}!?u64 {
        for (list) |f| if (std.mem.eql(u8, f.name, "content-length")) {
            return std.fmt.parseInt(u64, f.value, 10) catch error.InvalidFields;
        };
        return null;
    }

    /// Queue content, a chunk from each response in turn, until there is no room.
    fn pump(s: *Server) Allocator.Error!void {
        var moved = true;
        while (moved) {
            moved = false;
            var i: usize = 0;
            while (i < s.exchanges.items.len) {
                const x = s.exchanges.items[i];
                if (x.response == null) {
                    i += 1;
                    continue;
                }
                const progress = s.push(x) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        try s.conn.reset(x.id, .internal_error);
                        s.end(x);
                        moved = true;
                        continue;
                    },
                };
                switch (progress) {
                    .none => i += 1,
                    .some => {
                        moved = true;
                        i += 1;
                    },
                    .finished => {
                        moved = true;
                        s.end(x);
                    },
                }
            }
        }
    }

    fn push(s: *Server, x: *Exchange) !enum { none, some, finished } {
        const r = &x.response.?;
        if (r.rest.len == 0 and r.source != null) {
            // Read only what can be sent: a source may be large, or cost something.
            if (s.conn.sendRoom(x.id) == 0) return .none;
            if (r.chunk.len == 0) r.chunk = try x.arena.allocator().alloc(u8, chunk_len);
            const n = try r.source.?.readFn(r.source.?.context, r.chunk);
            if (n > r.chunk.len) return error.BadSource;
            if (r.owed) |*owed| {
                if (n > owed.* or (n == 0 and owed.* != 0)) return error.WrongLength;
                owed.* -= n;
            }
            r.rest = r.chunk[0..n];
            if (n == 0) {
                if (r.source.?.closeFn) |close| close(r.source.?.context);
                r.source = null;
            }
        }
        const more = r.source != null;
        if (r.rest.len == 0 and !more and r.trailers.len > 0) {
            try s.conn.sendTrailers(x.id, r.trailers);
            return .finished;
        }
        const part = r.rest[0..@min(r.rest.len, chunk_len)];
        const last = !more and r.trailers.len == 0 and part.len == r.rest.len;
        const n = try s.conn.sendData(x.id, part, last);
        r.rest = r.rest[n..];
        if (last and n == part.len) return .finished;
        return if (n > 0) .some else .none;
    }
};

pub fn copyFields(arena: Allocator, list: []const Field) Allocator.Error![]Field {
    const out = try arena.alloc(Field, list.len);
    for (out, list) |*o, f| o.* = .{ .name = try arena.dupe(u8, f.name), .value = try arena.dupe(u8, f.value), .indexing = f.indexing };
    return out;
}

pub const ServeError = Allocator.Error || error{ ReadFailed, WriteFailed };

/// Serve one connection until it is over. Returns the failure if the peer broke the protocol;
/// GOAWAY has been written by then. Timeouts belong to the stream: a peer that stops talking,
/// or stops reading, holds this call until reading or writing fails.
pub fn serve(s: *Server, reader: *std.Io.Reader, writer: *std.Io.Writer) ServeError!?@FieldType(connection.Event, "failed") {
    while (true) {
        while (s.pendingOutput().len > 0) {
            const n = s.pendingOutput().len;
            try writer.writeAll(s.pendingOutput());
            try s.outputSent(n);
        }
        try writer.flush();
        if (s.isDone()) return s.failure;
        const bytes = reader.peekGreedy(1) catch |e| switch (e) {
            error.EndOfStream => return s.failure,
            error.ReadFailed => return error.ReadFailed,
        };
        // `receive` uses all of it before the buffer is reused.
        defer reader.toss(bytes.len);
        try s.receive(bytes);
    }
}
