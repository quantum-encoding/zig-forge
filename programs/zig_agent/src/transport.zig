//! The built-in `http` capability: http_sentinel's promoted HttpClient on a
//! single-threaded `std.Io` whose every socket read first polls the socket
//! together with the cancel wake pipe, with a deadline. No read ever blocks
//! without one, and no signal is needed to stop it (Zigix). The response head
//! (status, Retry-After, X-QAI-Request-Id) is visible before the body, which
//! is handed on as it arrives.

const std = @import("std");
const hs = @import("http_sentinel");
const zig_inflate = @import("zig_inflate");
const host = @import("host.zig");
const os = @import("agent_os");
const Allocator = std.mem.Allocator;

const has_net_read = @hasField(std.Io.VTable, "netRead");

/// A `std.Io` that polls before every socket read.
pub const PollIo = struct {
    threaded: std.Io.Threaded,
    vtable: std.Io.VTable,
    base: *const std.Io.VTable,
    clock: host.Clock,
    req: ?*const host.HttpRequest = null,
    sink: ?*const host.HttpSink = null,
    start_ns: u64 = 0,
    last_byte_ns: u64 = 0,
    got_bytes: bool = false,
    tripped: enum { none, cancelled, timeout } = .none,

    pub fn init(self: *PollIo, clock: host.Clock) void {
        self.* = .{
            .threaded = .init_single_threaded,
            .vtable = undefined,
            .base = undefined,
            .clock = clock,
        };
        const b = self.threaded.io();
        self.base = b.vtable;
        self.vtable = b.vtable.*;
        if (has_net_read) {
            self.vtable.netRead = netRead16;
        } else {
            self.vtable.operate = operate17;
        }
    }

    pub fn deinit(self: *PollIo) void {
        self.threaded.deinit();
    }

    pub fn io(self: *PollIo) std.Io {
        return .{ .userdata = &self.threaded, .vtable = &self.vtable };
    }

    fn fromUserdata(ud: ?*anyopaque) *PollIo {
        const t: *std.Io.Threaded = @ptrCast(@alignCast(ud));
        return @fieldParentPtr("threaded", t);
    }

    fn begin(self: *PollIo, req: *const host.HttpRequest, sink: *const host.HttpSink) void {
        self.req = req;
        self.sink = sink;
        self.start_ns = self.clock.mono_ns(self.clock.ctx);
        self.last_byte_ns = self.start_ns;
        self.got_bytes = false;
        self.tripped = .none;
    }

    fn end(self: *PollIo) void {
        self.req = null;
        self.sink = null;
    }

    /// Block until `fd` is readable, the wake pipe fires, or a deadline
    /// passes. False when the exchange must stop.
    fn waitReadable(self: *PollIo, fd: os.fd_t) bool {
        const req = self.req orelse return true;
        while (true) {
            if (req.control.isCancelled()) {
                self.tripped = .cancelled;
                return false;
            }
            const now = self.clock.mono_ns(self.clock.ctx);
            var deadline: ?u64 = null;
            if (!self.got_bytes and req.first_byte_timeout_ms > 0) deadline = self.start_ns + req.first_byte_timeout_ms * std.time.ns_per_ms;
            if (self.got_bytes and req.idle_timeout_ms > 0) deadline = self.last_byte_ns + req.idle_timeout_ms * std.time.ns_per_ms;
            if (req.total_timeout_ms > 0) {
                const t = self.start_ns + req.total_timeout_ms * std.time.ns_per_ms;
                deadline = if (deadline) |d| @min(d, t) else t;
            }
            var wait_ms: i32 = 200;
            if (deadline) |d| {
                if (now >= d) {
                    self.tripped = .timeout;
                    return false;
                }
                wait_ms = @intCast(@min(200, (d - now) / std.time.ns_per_ms + 1));
            }
            var fds = [2]os.pollfd{
                .{ .fd = fd, .events = os.POLL.IN, .revents = 0 },
                .{ .fd = req.control.wake_fd orelse -1, .events = os.POLL.IN, .revents = 0 },
            };
            const nfds: usize = if (req.control.wake_fd != null) 2 else 1;
            const n = os.poll(fds[0..nfds], wait_ms) catch return true;
            if (nfds == 2 and fds[1].revents != 0) {
                self.tripped = .cancelled;
                return false;
            }
            if (n > 0 and fds[0].revents != 0) return true;
            if (self.sink) |s| s.tick(s.ctx);
        }
    }

    fn noteRead(self: *PollIo) void {
        self.got_bytes = true;
        self.last_byte_ns = self.clock.mono_ns(self.clock.ctx);
    }

    const NetRead16 = if (has_net_read) @typeInfo(@typeInfo(@FieldType(std.Io.VTable, "netRead")).pointer.child).@"fn".return_type.? else void;

    fn netRead16(ud: ?*anyopaque, src: std.Io.net.Socket.Handle, data: [][]u8) NetRead16 {
        const self = fromUserdata(ud);
        if (!self.waitReadable(src)) return error.ConnectionResetByPeer;
        const r = self.base.netRead(ud, src, data);
        self.noteRead();
        return r;
    }

    fn operate17(ud: ?*anyopaque, op: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const self = fromUserdata(ud);
        switch (op) {
            .net_read => |r| {
                if (!self.waitReadable(r.socket_handle)) return .{ .net_read = error.ConnectionResetByPeer };
                const res = self.base.operate(ud, op);
                self.noteRead();
                return res;
            },
            else => return self.base.operate(ud, op),
        }
    }
};

/// RFC 9110 token name; a value without CR, LF or NUL (no header injection).
fn validHeader(name: []const u8, value: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", ch) != null)) return false;
    for (value) |ch| if (ch == '\r' or ch == '\n' or ch == 0) return false;
    return true;
}

pub const Transport = struct {
    gpa: Allocator,
    pio: PollIo,
    client: hs.HttpClient,
    /// For pages of the web; made by the first `page` call.
    web: ?hs.HttpClient = null,
    ca_pem: ?[]const u8 = null,

    /// `self` must not move after init (the Io points into it).
    pub fn init(self: *Transport, gpa: Allocator, clock: host.Clock) void {
        self.gpa = gpa;
        self.web = null;
        self.ca_pem = null;
        self.pio.init(clock);
        self.client = hs.HttpClient.initWithIo(gpa, self.pio.io());
    }

    pub fn deinit(self: *Transport) void {
        if (self.web) |*w| w.deinit();
        if (self.ca_pem) |p| self.gpa.free(p);
        self.client.deinit();
        self.pio.deinit();
    }

    /// Trust exactly these PEM certificates (a CA bundle the host names).
    pub fn setCaBundlePem(self: *Transport, pem: []const u8) !void {
        try self.client.setCaBundlePem(pem);
        const copy = try self.gpa.dupe(u8, pem);
        if (self.ca_pem) |p| self.gpa.free(p);
        self.ca_pem = copy;
    }

    pub const Page = struct {
        status: u16,
        /// The address that answered, after any redirects.
        url: []const u8,
        content_type: ?[]const u8,
        body: []const u8,
    };

    /// GET `url` from the public internet: no address of this computer or its network is asked, at
    /// any redirect either. Nothing of the provider's client is used: no key, no cookie, no connection.
    pub fn page(self: *Transport, arena: Allocator, url: []const u8, max_body: usize, cancelled: *std.atomic.Value(bool)) !Page {
        if (self.web == null) {
            var c = hs.HttpClient.initWithIo(self.gpa, self.pio.io());
            errdefer c.deinit();
            c.address_policy = .public_only;
            if (self.ca_pem) |p| try c.setCaBundlePem(p);
            self.web = c;
        }
        const Got = struct {
            arena: Allocator,
            out: std.Io.Writer.Allocating,
            page: Page = .{ .status = 0, .url = "", .content_type = null, .body = "" },
            failed: bool = false,

            fn head(r: *const hs.HttpClient.ResponseHead, ctx: ?*anyopaque) ?*std.Io.Writer {
                const g: *@This() = @ptrCast(@alignCast(ctx.?));
                g.take(r) catch {
                    g.failed = true;
                    return null;
                };
                return &g.out.writer;
            }
            fn take(g: *@This(), r: *const hs.HttpClient.ResponseHead) !void {
                g.page.status = @intFromEnum(r.status);
                g.page.url = try g.arena.dupe(u8, r.url);
                if (r.header("content-type")) |t| g.page.content_type = try g.arena.dupe(u8, t);
            }
            fn noHead(_: *anyopaque, _: u16, _: []const u8, _: ?u64, _: ?[]const u8) void {}
            fn noData(_: *anyopaque, _: []const u8) bool {
                return true;
            }
            fn noTick(_: *anyopaque) void {}
        };
        var got: Got = .{ .arena = arena, .out = .init(arena) };
        const control: host.Control = .{ .cancelled = cancelled };
        const req: host.HttpRequest = .{ .method = "GET", .url = url, .headers = &.{}, .first_byte_timeout_ms = 20_000, .idle_timeout_ms = 20_000, .total_timeout_ms = 60_000, .control = &control };
        const sink: host.HttpSink = .{ .ctx = &got, .head = Got.noHead, .data = Got.noData, .tick = Got.noTick };
        self.pio.begin(&req, &sink);
        defer self.pio.end();
        _ = self.web.?.requestStream(.GET, url, &.{
            .{ .name = "User-Agent", .value = "Mozilla/5.0 (compatible; zig-agent)" },
            .{ .name = "Accept", .value = "text/html,text/markdown,text/plain,application/json;q=0.9,*/*;q=0.5" },
        }, null, .{ .ctx = &got, .head = Got.head }, .{ .max_stream_size = max_body, .max_redirects = 5 }) catch |e| return switch (self.pio.tripped) {
            .cancelled => error.Cancelled,
            .timeout => error.Timeout,
            .none => e,
        };
        if (got.failed) return error.OutOfMemory;
        got.page.body = got.out.written();
        return got.page;
    }

    pub fn http(self: *Transport) host.Http {
        return .{ .ctx = self, .stream = streamImpl };
    }

    fn setDetail(detail: *[256]u8, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(detail[0..255], fmt, args) catch detail[0..255];
        detail[s.len] = 0;
    }

    fn streamImpl(ctx: *anyopaque, req: *const host.HttpRequest, sink: *const host.HttpSink, detail: *[256]u8) host.HttpError!void {
        const self: *Transport = @ptrCast(@alignCast(ctx));
        detail[0] = 0;
        self.pio.begin(req, sink);
        defer self.pio.end();

        const uri = std.Uri.parse(req.url) catch {
            setDetail(detail, "invalid url", .{});
            return error.SendFailed;
        };
        for (req.headers) |h| {
            if (!validHeader(h.name, h.value)) {
                setDetail(detail, "invalid header {s}", .{h.name});
                return error.SendFailed;
            }
        }
        const extra = self.gpa.alloc(std.http.Header, req.headers.len) catch return error.OutOfMemory;
        defer self.gpa.free(extra);
        for (req.headers, 0..) |h, i| extra[i] = .{ .name = h.name, .value = h.value };
        const method: std.http.Method = if (std.mem.eql(u8, req.method, "GET")) .GET else .POST;

        var hreq = self.client.client.request(method, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = true,
            .headers = .{ .user_agent = .omit, .accept_encoding = .omit, .content_type = .omit, .authorization = .omit },
            .extra_headers = extra,
        }) catch |e| return self.sendFailure(e, detail);
        defer hreq.deinit();

        if (method == .POST) {
            hreq.transfer_encoding = .{ .content_length = req.body.len };
            var bw = hreq.sendBodyUnflushed(&.{}) catch |e| return self.sendFailure(e, detail);
            bw.writer.writeAll(req.body) catch |e| return self.sendFailure(e, detail);
            bw.end() catch |e| return self.sendFailure(e, detail);
            const conn = hreq.connection orelse return self.sendFailure(error.ConnectionLost, detail);
            conn.flush() catch |e| return self.sendFailure(e, detail);
        } else {
            hreq.sendBodiless() catch |e| return self.sendFailure(e, detail);
        }
        var response = hreq.receiveHead(&.{}) catch |e| return self.sendFailure(e, detail);

        var retry_after: ?u64 = null;
        var request_id_buf: [128]u8 = undefined;
        var request_id: ?[]const u8 = null;
        var it = response.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
                retry_after = std.fmt.parseInt(u64, std.mem.trim(u8, h.value, " \t"), 10) catch null;
            } else if (std.ascii.eqlIgnoreCase(h.name, "x-qai-request-id")) {
                const n = @min(h.value.len, request_id_buf.len);
                @memcpy(request_id_buf[0..n], h.value[0..n]);
                request_id = request_id_buf[0..n];
            }
        }
        const status: u16 = @intFromEnum(response.head.status);
        sink.head(sink.ctx, status, response.head.reason, retry_after, request_id);

        var tbuf: [16384]u8 = undefined;
        const reader = response.reader(&tbuf);
        while (true) {
            const avail = reader.peekGreedy(1) catch |e| switch (e) {
                error.EndOfStream => {
                    // std ends a body whose connection closed before its
                    // Content-Length the same way as a whole one.
                    if (zig_inflate.httpBodyComplete(&hreq.reader)) return;
                    setDetail(detail, "connection closed before the end of the reply", .{});
                    return error.Transport;
                },
                error.ReadFailed => {
                    switch (self.pio.tripped) {
                        .cancelled => return error.Cancelled,
                        .timeout => return error.Timeout,
                        .none => {},
                    }
                    const be = response.bodyErr();
                    setDetail(detail, "{s}", .{if (be) |x| @errorName(x) else "read failed"});
                    return error.Transport;
                },
            };
            const n = avail.len;
            const more = sink.data(sink.ctx, avail);
            reader.toss(n);
            if (!more) return;
        }
    }

    fn sendFailure(self: *Transport, e: anyerror, detail: *[256]u8) host.HttpError {
        switch (self.pio.tripped) {
            .cancelled => return error.Cancelled,
            .timeout => return error.Timeout,
            .none => {},
        }
        if (e == error.OutOfMemory) return error.OutOfMemory;
        setDetail(detail, "{s}", .{@errorName(e)});
        return error.SendFailed;
    }
};

test "a reply cut before its Content-Length is a transport error, a whole one is not" {
    const testing = std.testing;
    const canned = zig_inflate.testing;
    const Clock = struct {
        fn now(_: ?*anyopaque) u64 {
            return @intCast(std.Io.Timestamp.now(testing.io, .awake).nanoseconds);
        }
    };
    const Sink = struct {
        len: usize = 0,
        fn head(_: *anyopaque, _: u16, _: []const u8, _: ?u64, _: ?[]const u8) void {}
        fn data(ctx: *anyopaque, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.len += bytes.len;
            return true;
        }
        fn tick(_: *anyopaque) void {}
    };
    var server: canned.Server = undefined;
    const whole = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
    try server.start(testing.io, &.{ whole, canned.truncated_plain });
    defer server.finish();
    var transport: Transport = undefined;
    transport.init(testing.allocator, .{ .wall_ns = Clock.now, .mono_ns = Clock.now });
    defer transport.deinit();
    var url_buf: [64]u8 = undefined;
    var cancelled: std.atomic.Value(bool) = .init(false);
    const control: host.Control = .{ .cancelled = &cancelled };
    const request: host.HttpRequest = .{
        .url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{server.port}),
        .headers = &.{},
        .body = "{}",
        .control = &control,
    };
    var got: Sink = .{};
    const sink: host.HttpSink = .{ .ctx = &got, .head = Sink.head, .data = Sink.data, .tick = Sink.tick };
    var detail: [256]u8 = undefined;
    const http_ = transport.http();
    try http_.stream(http_.ctx, &request, &sink, &detail);
    try testing.expectEqual(2, got.len);
    try testing.expectError(error.Transport, http_.stream(http_.ctx, &request, &sink, &detail));
}
