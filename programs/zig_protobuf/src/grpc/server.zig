//! A gRPC server for one connection: calls go to the handlers of generated methods.
//!
//! Handlers are called one at a time and must not block: while one runs, nothing else on its
//! connection moves. A handler with more to do says when it wants to be called again.

const std = @import("std");
const http2 = @import("http2");
const protobuf = @import("protobuf");
const channel = @import("channel.zig");
const metadata = @import("metadata.zig");
const status_mod = @import("status.zig");
const Stream = @import("stream.zig").Stream;
const Pump = @import("stream.zig").Pump;

const Allocator = std.mem.Allocator;
const Channel = channel.Channel;
const Code = status_mod.Code;
const Entry = metadata.Entry;

pub const Error = error{
    /// The call's status has been set, by `fail`.
    CallFailed,
};

/// What a handler does with its call. `M` is a method that zprotoc generated.
pub fn Call(comptime M: type) type {
    return struct {
        raw: *channel.Call,
        /// Call `ready` again at this time by the connection's clock, if there is room to send.
        /// 0 is as soon as there is.
        ready_at: ?u64 = null,
        scratch: ?Allocator = null,

        const Self = @This();

        pub fn send(c: *Self, response: M.Response) channel.SendError!void {
            return c.raw.send(response);
        }

        /// The end of the call with status OK, after what was sent. For methods that stream.
        pub fn finish(c: *Self, trailer: []const Entry) channel.SendError!void {
            return c.raw.finish(.{}, trailer);
        }

        /// The end of the call with another status: `return call.fail(.not_found, "no such order");`
        pub fn fail(c: *Self, code: Code, message: []const u8) (Error || Allocator.Error) {
            return c.failWith(code, message, &.{});
        }

        pub fn failWith(c: *Self, code: Code, message: []const u8, trailer: []const Entry) (Error || Allocator.Error) {
            c.raw.finish(.{ .code = code, .message = message }, trailer) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidMetadata, error.InvalidMessage => return c.fail(.internal, "invalid metadata"),
                error.CallOver => {},
            };
            return error.CallFailed;
        }

        /// The first value of a name in the client's metadata.
        pub fn metadataValue(c: *const Self, name: []const u8) ?[]const u8 {
            return metadata.get(c.raw.header, name);
        }

        /// Metadata to go before the first message.
        pub fn setHeader(c: *Self, entries: []const Entry) channel.SendError!void {
            return c.raw.setHeader(entries);
        }

        /// For a unary method, whose status goes out by itself: metadata after the message.
        pub fn setTrailer(c: *Self, entries: []const Entry) channel.SendError!void {
            const state: *State = @ptrCast(@alignCast(c.raw.user.?));
            state.trailer = try c.arena().dupe(Entry, entries);
        }

        /// Memory for as long as the call; for a unary method, until its response is encoded.
        pub fn arena(c: *Self) Allocator {
            return c.scratch orelse c.raw.arena();
        }

        pub fn now(c: *const Self) u64 {
            return c.raw.channel.now();
        }
    };
}

/// One method and what answers it.
pub const Route = struct {
    path: []const u8,
    context: *anyopaque,
    vtable: *const VTable,

    const VTable = struct {
        begin: *const fn (route: *const Route, call: *channel.Call, server: *Server) anyerror!void,
        message: *const fn (state: *State, bytes: []const u8) anyerror!void,
        end: *const fn (state: *State) anyerror!void,
        ready: *const fn (state: *State) anyerror!void,
        deinit: *const fn (state: *State) void,
        readyAt: *const fn (state: *const State) ?u64,
        /// Requests stay as they came until the client has sent all.
        waits: bool,
    };
};

const State = struct {
    vtable: *const Route.VTable,
    server: *Server,
    trailer: []const Entry = &.{},
    ended: bool = false,
};

/// `handle(context, call, request)` answers a unary method. The request and what the handler
/// allocates with `call.arena()` live until the response is encoded.
pub fn unary(
    comptime M: type,
    context: anytype,
    comptime handle: fn (@TypeOf(context), *Call(M), M.Request) anyerror!M.Response,
) Route {
    comptime std.debug.assert(M.kind == .unary);
    const Context = @TypeOf(context);
    const H = struct {
        context: Context,
        request: ?M.Request = null,

        const Self = @This();

        pub fn init(c: Context, _: *Call(M)) anyerror!Self {
            return .{ .context = c };
        }
        pub fn message(h: *Self, call: *Call(M), request: M.Request) anyerror!void {
            if (h.request != null) return call.fail(.internal, "more than one request message");
            h.request = request;
        }
        pub fn end(h: *Self, call: *Call(M)) anyerror!void {
            const request = h.request orelse return call.fail(.internal, "no request message");
            try call.send(try handle(h.context, call, request));
            const state: *State = @ptrCast(@alignCast(call.raw.user.?));
            try call.finish(state.trailer);
        }
    };
    return route(M, H, context, true);
}

/// Any method, answered by a value of type `H` for each call. It has these functions, and
/// needs only the first:
///
///     pub fn init(context: C, call: *Call(M)) anyerror!H
///     pub fn message(h: *H, call: *Call(M), request: M.Request) anyerror!void
///     pub fn end(h: *H, call: *Call(M)) anyerror!void      // the client sends no more
///     pub fn ready(h: *H, call: *Call(M)) anyerror!void    // see `Call.ready_at`
///     pub fn deinit(h: *H) void                            // the call is over, however it went
///
/// `request` is valid until `message` returns. No further message comes while more than
/// `max_queued` octets wait to be sent. An error other than that of `call.fail` ends the call
/// with status UNKNOWN.
pub fn streaming(comptime M: type, comptime H: type, context: anytype) Route {
    return route(M, H, context, false);
}

fn route(comptime M: type, comptime H: type, context: anytype, comptime is_unary: bool) Route {
    const C = Call(M);
    const Full = struct {
        state: State,
        call: C,
        handler: H,
        request_arena: std.heap.ArenaAllocator,

        const Self = @This();

        fn begin(r: *const Route, raw: *channel.Call, server: *Server) anyerror!void {
            const x = try raw.arena().create(Self);
            x.* = .{
                .state = .{ .vtable = &vtable, .server = server },
                .call = .{ .raw = raw },
                .handler = undefined,
                .request_arena = .init(server.channel.gpa),
            };
            // Set before `init`, which may use it, and taken back if there is no handler.
            if (is_unary) x.call.scratch = x.request_arena.allocator();
            raw.user = &x.state;
            errdefer raw.user = null;
            x.handler = try H.init(@ptrCast(@alignCast(r.context)), &x.call);
        }
        fn from(state: *State) *Self {
            return @alignCast(@fieldParentPtr("state", state));
        }
        fn message(state: *State, bytes: []const u8) anyerror!void {
            const x = from(state);
            if (!@hasDecl(H, "message")) return;
            const arena = x.request_arena.allocator();
            defer if (!is_unary) {
                _ = x.request_arena.reset(.{ .retain_with_limit = 64 << 10 });
            };
            var o = state.server.options.decode;
            o.strings = .copy; // `bytes` may move
            const request = protobuf.decode(M.Request, arena, bytes, o) catch |err| return switch (err) {
                error.OutOfMemory => err,
                error.MemoryLimit => x.call.fail(.resource_exhausted, "the request takes too much memory"),
                else => x.call.fail(.internal, "the request is not a valid message"),
            };
            try x.handler.message(&x.call, request);
        }
        fn end(state: *State) anyerror!void {
            const x = from(state);
            // The answer may wait long for a client that is slow to read it.
            defer if (is_unary) {
                _ = x.request_arena.reset(.free_all);
            };
            if (@hasDecl(H, "end")) try x.handler.end(&x.call);
        }
        fn ready(state: *State) anyerror!void {
            const x = from(state);
            x.call.ready_at = null;
            if (@hasDecl(H, "ready")) try x.handler.ready(&x.call);
        }
        fn deinit(state: *State) void {
            const x = from(state);
            if (@hasDecl(H, "deinit")) x.handler.deinit();
            x.request_arena.deinit();
        }
        fn readyAt(state: *const State) ?u64 {
            const x: *const Self = @alignCast(@fieldParentPtr("state", state));
            return x.call.ready_at;
        }
        const vtable: Route.VTable = .{ .begin = begin, .message = message, .end = end, .ready = ready, .deinit = deinit, .readyAt = readyAt, .waits = is_unary };
    };
    return .{ .path = M.path, .context = @ptrCast(@constCast(context)), .vtable = &Full.vtable };
}

pub const Options = struct {
    channel: channel.Options = .{},
    /// For requests. `strings` has no effect.
    decode: protobuf.DecodeOptions = .{ .max_memory = 16 << 20 },
    /// After this long without an octet from the client it is asked for a sign of life, and
    /// after as long again the connection is given up.
    keepalive_ms: u64 = 120_000,
    /// A connection without calls is closed after this long.
    idle_ms: u64 = 300_000,
    /// `serve` gives up a client that takes nothing of what is sent for this long.
    write_timeout_ms: u64 = 60_000,
    /// Octets waiting to be sent on the connection, beyond which it is given up. Messages wait
    /// in their calls, so these are the answers of calls that are over, and a client that
    /// begins ever more without reading how the last ones ended gets here.
    max_unsent: usize = 4 << 20,
};

pub const Server = struct {
    channel: Channel,
    routes: []const Route,
    options: Options,
    last_heard: u64,
    last_call: u64,
    pinged: bool = false,

    /// `routes` must stay, and so must the server once octets have come.
    pub fn init(gpa: Allocator, routes: []const Route, options: Options, clock: http2.Clock) Allocator.Error!Server {
        const t = clock.nowMs();
        return .{ .channel = try .init(gpa, .server, options.channel, clock), .routes = routes, .options = options, .last_heard = t, .last_call = t };
    }

    pub fn deinit(s: *Server) void {
        for (s.channel.calls.items) |c| if (stateOf(c)) |state| state.vtable.deinit(state);
        s.channel.deinit();
        s.* = undefined;
    }

    /// Takes octets from the client and runs the handlers.
    pub fn receive(s: *Server, bytes: []const u8) Allocator.Error!void {
        s.last_heard = s.channel.now();
        s.pinged = false;
        try s.channel.receive(bytes);
        try s.run();
    }

    /// No new calls; those that are open go on.
    pub fn shutdown(s: *Server) Allocator.Error!void {
        try s.channel.http.shutdown();
    }

    /// Whether the connection can be closed once the output is sent.
    pub fn isDone(s: *const Server) bool {
        const http = &s.channel.http;
        return s.channel.lost or (s.channel.calls.items.len == 0 and (http.goaway_sent != null or http.goaway_received));
    }

    /// When `run` has something to do though nothing arrives.
    pub fn nextTime(s: *const Server) u64 {
        var t = s.last_heard +| s.options.keepalive_ms *| (@as(u64, 1) + @intFromBool(s.pinged));
        if (s.channel.calls.items.len == 0) t = @min(t, s.last_call +| s.options.idle_ms);
        if (s.channel.nextDeadline()) |d| t = @min(t, d);
        for (s.channel.calls.items) |c| if (c.ready()) if (stateOf(c)) |state| if (state.vtable.readyAt(state)) |r| {
            t = @min(t, r);
        };
        return t;
    }

    fn stateOf(c: *const channel.Call) ?*State {
        return @ptrCast(@alignCast(c.user orelse return null));
    }

    /// Runs what is due. Call it after output was sent, and at `nextTime`.
    pub fn run(s: *Server) Allocator.Error!void {
        const ch = &s.channel;
        const t = ch.now();
        if (t >= s.last_heard +| 2 *| s.options.keepalive_ms) {
            try ch.lose();
        } else if (t >= s.last_heard +| s.options.keepalive_ms and !s.pinged) {
            s.pinged = true;
            ch.http.ping("are you?".*) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
        try ch.expire();
        while (ch.accept()) |c| {
            if (c.status != null) continue;
            const r = for (s.routes) |*r| {
                if (std.mem.eql(u8, r.path, c.path)) break r;
            } else {
                try ch.fail(c, .unimplemented, "unknown method");
                continue;
            };
            r.vtable.begin(r, c, s) catch |err| try failed(c, err);
        }
        var i: usize = 0;
        while (i < ch.calls.items.len) {
            const c = ch.calls.items[i];
            try step(c, t);
            // A handler may answer so much that its call takes no more for long.
            c.tidy();
            if (c.status != null and c.user != null) {
                const state = stateOf(c).?;
                c.user = null;
                state.vtable.deinit(state);
            }
            if (c.status != null and c.out_closed) {
                try ch.close(c);
                s.last_call = t;
            } else i += 1;
        }
        const unsent = ch.http.pendingOutput().len;
        if (unsent > s.options.max_unsent) {
            try ch.lose();
            ch.http.outputSent(unsent);
        }
        if (ch.calls.items.len == 0 and t >= s.last_call +| s.options.idle_ms) try s.shutdown();
    }

    /// Everything one call can do now.
    fn step(c: *channel.Call, t: u64) Allocator.Error!void {
        const state = stateOf(c) orelse return;
        if (state.vtable.waits and !c.in_ended) return;
        while (c.ready()) {
            if (try c.take()) |bytes| {
                state.vtable.message(state, bytes) catch |err| try failed(c, err);
                continue;
            }
            if (c.status != null) return;
            if (c.in_ended and !state.ended) {
                state.ended = true;
                state.vtable.end(state) catch |err| try failed(c, err);
                continue;
            }
            const at = state.vtable.readyAt(state) orelse return;
            if (at > t) return;
            state.vtable.ready(state) catch |err| try failed(c, err);
        }
    }

    fn failed(c: *channel.Call, err: anyerror) Allocator.Error!void {
        // Setting a status needs memory too: the connection is given up when there is none.
        if (err == error.OutOfMemory) return c.channel.fail(c, .resource_exhausted, "out of memory");
        return c.channel.fail(c, .unknown, "the handler failed");
    }

    pub const ServeError = Allocator.Error || @import("stream.zig").ReadError || @import("stream.zig").WriteError;

    /// Serves until the client closes, or `stop` is set and the open calls are over.
    pub fn serve(s: *Server, stream: Stream, stop: ?*const std.atomic.Value(bool)) ServeError!void {
        var buf: [16384]u8 = undefined;
        var pump: Pump = .{};
        while (true) {
            const stopping = if (stop) |flag| flag.load(.acquire) else false;
            if (stopping) try s.shutdown();
            const busy = try pump.push(stream, &s.channel, s.options.write_timeout_ms);
            // Sending makes room, and the handlers may fill it again.
            if (busy == 0) try s.run();
            if (busy == null and s.isDone()) return;
            // Nothing but time tells of `stop`.
            const most = busy orelse if (stop != null) @as(u64, 1000) else std.math.maxInt(u64);
            const wait = @min(most, s.nextTime() -| s.channel.now());
            const n = pump.read(stream, &buf, wait) catch |err| switch (err) {
                error.Timeout => {
                    try s.run();
                    continue;
                },
                else => |e| {
                    try s.channel.lose();
                    try s.run();
                    return e;
                },
            };
            if (n == 0) {
                try s.channel.lose();
                return s.run();
            }
            try s.receive(buf[0..n]);
        }
    }
};
