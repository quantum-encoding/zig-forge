//! The server web-platform-tests expect behind them, as far as the tests of testdata/wpt ask for it:
//! files with their `.headers`, templates (`.sub.`), pipes (`?pipe=`), and answers of our own under
//! the addresses where the tests' own server would run a Python program. Two origins, by port, on
//! this computer only.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const eql = std.mem.eql;
const eqlIgnoreCase = std.ascii.eqlIgnoreCase;

pub const Server = struct {
    io: Io,
    root: []const u8,
    listeners: [2]Io.net.Server = undefined,
    ports: [2]u16 = undefined,
    lock: Io.Mutex = .init,
    /// What answers keep for later requests, by the token the test chose.
    stash: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// Listens until the program ends.
    pub fn start(gpa: Allocator, io: Io, root: []const u8) !*Server {
        const s = try gpa.create(Server);
        s.* = .{ .io = io, .root = root };
        for (&s.listeners, &s.ports) |*l, *p| {
            const at: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
            l.* = try at.listen(io, .{ .kernel_backlog = 512 });
            p.* = l.socket.address.ip4.port;
        }
        for (0..s.listeners.len) |i| (try std.Thread.spawn(.{}, listen, .{ s, i })).detach();
        return s;
    }

    fn listen(s: *Server, i: usize) void {
        while (true) {
            const stream = s.listeners[i].accept(s.io) catch return;
            const t = std.Thread.spawn(.{}, serve, .{ s, stream, s.ports[i] }) catch {
                stream.close(s.io);
                continue;
            };
            t.detach();
        }
    }

    fn serve(s: *Server, stream: Io.net.Stream, port: u16) void {
        defer stream.close(s.io);
        const gpa = std.heap.smp_allocator;
        const buffers = gpa.alloc(u8, 128 << 10) catch return;
        defer gpa.free(buffers);
        var reader = stream.reader(s.io, buffers[0 .. 64 << 10]);
        var writer = stream.writer(s.io, buffers[64 << 10 ..]);
        while (true) {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var c: Exchange = .{ .s = s, .a = arena.allocator(), .port = port, .out = &writer.interface };
            c.read(&reader.interface) catch return;
            c.answer() catch return;
            writer.interface.flush() catch return;
            if (c.close) return;
        }
    }

    fn take(s: *Server, a: Allocator, key: []const u8) !?[]const u8 {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        const kv = s.stash.fetchRemove(key) orelse return null;
        defer std.heap.smp_allocator.free(kv.key);
        defer std.heap.smp_allocator.free(kv.value);
        return try a.dupe(u8, kv.value);
    }

    fn put(s: *Server, key: []const u8, v: []const u8) !void {
        const gpa = std.heap.smp_allocator;
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        const own = try gpa.dupe(u8, v);
        const e = try s.stash.getOrPut(gpa, key);
        if (e.found_existing) gpa.free(e.value_ptr.*) else e.key_ptr.* = try gpa.dupe(u8, key);
        e.value_ptr.* = own;
    }
};

const Header = struct { name: []const u8, value: []const u8 };

/// One request and its answer.
const Exchange = struct {
    s: *Server,
    a: Allocator,
    port: u16,
    out: *Io.Writer,
    close: bool = false,

    method: []const u8 = "",
    target: []const u8 = "",
    path: []const u8 = "",
    query: []const u8 = "",
    asked: std.ArrayList(Header) = .empty,
    body: []const u8 = "",

    status: u16 = 200,
    reason: ?[]const u8 = null,
    headers: std.ArrayList(Header) = .empty,
    content: []const u8 = "",
    /// The answer is written already, or there is none.
    done: bool = false,
    /// Wait so long, in milliseconds, before the answer goes out.
    delay: u64 = 0,
    /// When the last of the waits so far should have ended.
    due: ?std.Io.Timestamp = null,

    fn read(c: *Exchange, r: *Io.Reader) !void {
        const line = trimmed(try r.takeDelimiterInclusive('\n'));
        var it = std.mem.splitScalar(u8, try c.a.dupe(u8, line), ' ');
        c.method = it.next().?;
        c.target = it.next() orelse return error.Malformed;
        const q = std.mem.indexOfScalar(u8, c.target, '?') orelse c.target.len;
        c.path = try decode(c.a, c.target[0..q], false);
        if (q < c.target.len) c.query = c.target[q + 1 ..];
        while (true) {
            const l = trimmed(try r.takeDelimiterInclusive('\n'));
            if (l.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse return error.Malformed;
            try c.asked.append(c.a, .{ .name = try c.a.dupe(u8, l[0..colon]), .value = try c.a.dupe(u8, std.mem.trim(u8, l[colon + 1 ..], " \t")) });
        }
        if (c.sent("content-length")) |n| c.body = try r.readAlloc(c.a, try std.fmt.parseInt(usize, n, 10));
    }

    fn trimmed(l: []const u8) []const u8 {
        return std.mem.trimEnd(u8, l, "\r\n");
    }

    fn sent(c: *const Exchange, name: []const u8) ?[]const u8 {
        for (c.asked.items) |h| if (eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    fn sentOr(c: *const Exchange, name: []const u8, other: []const u8) []const u8 {
        return c.sent(name) orelse other;
    }

    /// The first parameter of the address with this name.
    fn get(c: *const Exchange, name: []const u8) ?[]const u8 {
        return find(c.a, c.query, name);
    }

    fn has(c: *const Exchange, name: []const u8) bool {
        return c.get(name) != null;
    }

    fn number(c: *const Exchange, name: []const u8, other: u32) u32 {
        return std.fmt.parseInt(u32, c.get(name) orelse return other, 10) catch other;
    }

    fn is(c: *const Exchange, method: []const u8) bool {
        return eql(u8, c.method, method);
    }

    fn add(c: *Exchange, name: []const u8, v: []const u8) !void {
        try c.headers.append(c.a, .{ .name = name, .value = v });
    }

    /// In place of what the header said before; without a value it says nothing.
    fn set(c: *Exchange, name: []const u8, v: ?[]const u8) !void {
        var i: usize = 0;
        while (i < c.headers.items.len) {
            if (eqlIgnoreCase(c.headers.items[i].name, name)) _ = c.headers.orderedRemove(i) else i += 1;
        }
        if (v) |x| try c.add(name, x);
    }

    fn kind(c: *Exchange, v: []const u8) !void {
        try c.set("Content-Type", v);
    }

    fn allow(c: *Exchange, comptime what: []const u8, v: ?[]const u8) !void {
        try c.set("Access-Control-Allow-" ++ what, v);
    }

    fn print(c: *Exchange, comptime f: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(c.a, f, args);
    }

    fn fail(c: *Exchange, text: []const u8) void {
        c.status = 400;
        c.content = text;
    }

    /// A tenth of the wait: zbrowse hands a page its answers whole and in the order it asked, so that
    /// a slow one only makes the run longer.
    fn sleep(c: *Exchange, ms: u64) void {
        const now = std.Io.Clock.awake.now(c.s.io);
        // Many short waits in a row take no longer on a busy computer, where each ends late.
        const due = (c.due orelse now).addDuration(.fromMilliseconds(@intCast(@min(ms / 10, 200))));
        c.due = due;
        const left = now.durationTo(due);
        if (left.nanoseconds > 0) c.s.io.sleep(left, .awake) catch {};
    }

    /// The status line and header lines at once, for answers that are written piece by piece.
    fn begin(c: *Exchange, length: ?usize) !void {
        c.done = true;
        const known = std.enums.fromInt(std.http.Status, @as(u10, @intCast(@min(c.status, 999))));
        try c.out.print("HTTP/1.1 {d} {s}\r\n", .{ c.status, c.reason orelse if (known) |k| k.phrase() orelse "" else "" });
        for (c.headers.items) |h| try c.out.print("{s}: {s}\r\n", .{ h.name, h.value });
        if (length) |n| try c.out.print("Content-Length: {d}\r\n", .{n}) else {
            c.close = true;
            try c.out.writeAll("Connection: close\r\n");
        }
        try c.out.writeAll("\r\n");
        try c.out.flush();
    }

    fn piece(c: *Exchange, s: []const u8) !void {
        try c.out.writeAll(s);
        try c.out.flush();
    }

    fn answer(c: *Exchange) !void {
        const path = std.mem.trimStart(u8, c.path, "/");
        const ours = for (handlers) |h| {
            if (eql(u8, h[0], path)) break h[1];
        } else null;
        if (ours) |f| try f(c) else try c.file(path);
        if (c.done) return;
        if (c.has("pipe")) try c.pipes();
        if (c.done) return;
        if (c.delay > 0) c.sleep(c.delay);
        const given = for (c.headers.items) |h| {
            if (eqlIgnoreCase(h.name, "content-length")) break true;
        } else false;
        if (given) {
            const n = c.headers.items.len;
            c.close = true;
            try c.begin(null);
            std.debug.assert(n == c.headers.items.len);
        } else try c.begin(c.content.len);
        if (!c.is("HEAD") and c.status != 304 and c.status != 204) try c.out.writeAll(c.content);
    }

    // ---- files ------------------------------------------------------------------------------------

    fn load(c: *Exchange, path: []const u8) !?[]const u8 {
        if (path.len == 0 or std.mem.indexOf(u8, path, "..") != null) return null;
        const full = try std.fs.path.join(c.a, &.{ c.s.root, path });
        return Io.Dir.cwd().readFileAlloc(c.s.io, full, c.a, .limited(16 << 20)) catch |e| if (e == error.OutOfMemory) e else null;
    }

    fn file(c: *Exchange, path: []const u8) !void {
        c.content = try c.load(path) orelse {
            c.status = 404;
            c.content = "not found";
            return;
        };
        if (!c.is("GET") and !c.is("HEAD") and !c.is("POST")) {
            c.status = 405;
            c.content = "";
            return;
        }
        // Such a file is the whole answer, status line and all.
        if (std.mem.endsWith(u8, path, ".asis")) {
            c.done = true;
            c.close = true;
            // The files end their lines with LF alone, which zbrowse refuses in an answer's head.
            const end = if (std.mem.indexOf(u8, c.content, "\n\n")) |i| i + 2 else c.content.len;
            var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, c.content[0..end], "\n"), '\n');
            while (it.next()) |l| try c.out.print("{s}\r\n", .{std.mem.trimEnd(u8, l, "\r")});
            try c.out.writeAll("\r\n");
            return c.out.writeAll(c.content[end..]);
        }
        try c.kind(typeOf(path));
        const sub = std.mem.indexOf(u8, path, ".sub.") != null;
        for ([_][]const u8{ ".headers", ".sub.headers" }) |end| if (try c.load(try c.print("{s}{s}", .{ path, end }))) |text| {
            var it = std.mem.tokenizeAny(u8, if (eql(u8, end, ".headers")) text else try c.filled(text, false), "\r\n");
            while (it.next()) |l| {
                const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
                const v = std.mem.trim(u8, l[colon + 1 ..], " \t");
                if (eqlIgnoreCase(l[0..colon], "content-type")) try c.kind(v) else try c.add(l[0..colon], v);
            }
        };
        if (sub) c.content = try c.filled(c.content, std.mem.endsWith(u8, path, "html"));
    }

    fn typeOf(path: []const u8) []const u8 {
        const map = .{
            .{ ".html", "text/html" },      .{ ".htm", "text/html" },         .{ ".xhtml", "application/xhtml+xml" }, .{ ".js", "text/javascript" },
            .{ ".mjs", "text/javascript" }, .{ ".css", "text/css" },          .{ ".json", "application/json" },       .{ ".txt", "text/plain" },
            .{ ".xml", "text/xml" },        .{ ".svg", "image/svg+xml" },     .{ ".png", "image/png" },               .{ ".gif", "image/gif" },
            .{ ".jpg", "image/jpeg" },      .{ ".wasm", "application/wasm" }, .{ ".woff", "application/font-woff" },  .{ ".headers", "text/plain" },
        };
        inline for (map) |m| if (std.mem.endsWith(u8, path, m[0])) return m[1];
        return "application/octet-stream";
    }

    // ---- templates and pipes ------------------------------------------------------------------------------

    /// `text` with every `{{…}}` of the server's template language filled in.
    fn filled(c: *Exchange, text: []const u8, html: bool) ![]const u8 {
        var out: Io.Writer.Allocating = .init(c.a);
        var rest = text;
        while (std.mem.indexOf(u8, rest, "{{")) |i| {
            const end = std.mem.indexOfPos(u8, rest, i, "}}") orelse break;
            try out.writer.writeAll(rest[0..i]);
            if (try c.field(std.mem.trim(u8, rest[i + 2 .. end], " "))) |v| {
                for (v) |x| switch (if (html) x else 'a') {
                    '<' => try out.writer.writeAll("&lt;"),
                    '>' => try out.writer.writeAll("&gt;"),
                    '&' => try out.writer.writeAll("&amp;"),
                    '"' => try out.writer.writeAll("&quot;"),
                    '\'' => try out.writer.writeAll("&#x27;"),
                    else => try out.writer.writeByte(x),
                };
            } else try out.writer.writeAll(rest[i .. end + 2]);
            rest = rest[end + 2 ..];
        }
        try out.writer.writeAll(rest);
        return out.written();
    }

    /// Another host than `localhost`, though the same computer.
    const other_host = "127.0.0.1";

    fn field(c: *Exchange, name: []const u8) !?[]const u8 {
        if (eql(u8, name, "host")) return "localhost";
        const open = std.mem.indexOfAny(u8, name, "[(") orelse return null;
        const what = name[0..open];
        const inner = name[open + 1 .. std.mem.indexOfAnyPos(u8, name, open, "])") orelse return null];
        if (eql(u8, what, "GET")) return c.get(inner) orelse "";
        if (eql(u8, what, "headers")) return c.sentOr(inner, "");
        if (eql(u8, what, "header_or_default")) {
            const comma = std.mem.indexOfScalar(u8, inner, ',') orelse return null;
            return c.sentOr(inner[0..comma], std.mem.trim(u8, inner[comma + 1 ..], " "));
        }
        if (eql(u8, what, "ports")) {
            const second = std.mem.endsWith(u8, name, "[1]");
            // Nobody listens there: this server has no certificate and no web sockets.
            if (!eql(u8, inner, "http")) return if (second) "2" else "1";
            return try c.print("{d}", .{c.s.ports[@intFromBool(second)]});
        }
        if (eql(u8, what, "domains")) return if (inner.len == 0) "localhost" else other_host;
        if (eql(u8, what, "hosts")) {
            if (std.mem.endsWith(u8, name, "[nonexistent]")) return "nonexistent.localhost";
            return if (std.mem.endsWith(u8, name, "[][]")) "localhost" else other_host;
        }
        if (eql(u8, what, "location")) {
            if (eql(u8, inner, "scheme")) return "http";
            if (eql(u8, inner, "port")) return try c.print("{d}", .{c.port});
            if (eql(u8, inner, "host")) return c.sentOr("host", "");
            if (eql(u8, inner, "server")) return try c.print("http://{s}", .{c.sentOr("host", "")});
            if (eql(u8, inner, "path") or eql(u8, inner, "pathname")) return c.path;
            if (eql(u8, inner, "query")) return try c.print("?{s}", .{c.query});
        }
        return null;
    }

    fn pipes(c: *Exchange) !void {
        var rest = c.get("pipe").?;
        while (rest.len > 0) {
            // Up to the next bar outside brackets, which may be left out after a closing one.
            var depth: usize = 0;
            const end = for (rest, 0..) |x, i| {
                if (x == '(') depth += 1;
                if (x == ')') depth -|= 1;
                if (x == '|' and depth == 0 or x == ')' and depth == 0) break i + @intFromBool(x == ')');
            } else rest.len;
            const p = rest[0..end];
            rest = std.mem.trimStart(u8, rest[end..], "|");
            const open = std.mem.indexOfScalar(u8, p, '(') orelse p.len;
            const args = if (open < p.len) std.mem.trimEnd(u8, p[open + 1 ..], ")") else "";
            const What = enum { sub, header, status, trickle, gzip };
            switch (std.meta.stringToEnum(What, p[0..open]) orelse continue) {
                .sub => c.content = try c.filled(c.content, false),
                .status => c.status = try std.fmt.parseInt(u16, args, 10),
                .gzip => {
                    c.content = try packed_(c.a, c.content, .gzip);
                    try c.set("Content-Encoding", "gzip");
                },
                .header => {
                    const comma = std.mem.indexOfScalar(u8, args, ',') orelse continue;
                    var v = args[comma + 1 ..];
                    const more = std.mem.endsWith(u8, v, ",True");
                    if (more) v = v[0 .. v.len - 5];
                    v = try std.mem.replaceOwned(u8, c.a, v, "\\", "");
                    if (more) try c.add(args[0..comma], v) else try c.set(args[0..comma], v);
                },
                // The browser takes an answer whole, so only the time it takes in all is told.
                .trickle => {
                    var it = std.mem.splitScalar(u8, args, ':');
                    while (it.next()) |x| if (x.len > 1 and x[0] == 'd') {
                        c.delay += @trunc((std.fmt.parseFloat(f64, x[1..]) catch 0) * 1000);
                    };
                },
            }
        }
    }
};

/// The text of an address: `%41` is "A", and `+` a space where it stands for one.
fn decode(a: Allocator, s: []const u8, plus: bool) ![]const u8 {
    const out = try a.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        out[n] = if (plus and s[i] == '+') ' ' else s[i];
        if (s[i] == '%' and i + 2 < s.len) if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |x| {
            out[n] = x;
            i += 2;
        } else |_| {};
        n += 1;
    }
    return out[0..n];
}

fn find(a: Allocator, form: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, form, '&');
    while (it.next()) |p| {
        const at = std.mem.indexOfScalar(u8, p, '=') orelse p.len;
        const n = decode(a, p[0..at], true) catch return null;
        if (eql(u8, n, name)) return decode(a, p[@min(at + 1, p.len)..], true) catch null;
    }
    return null;
}

/// In blocks that are not compressed, which is a gzip or zlib file like any other.
fn packed_(a: Allocator, s: []const u8, how: enum { gzip, zlib }) ![]const u8 {
    var out: Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll(if (how == .gzip) "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff" else "\x78\x01");
    var rest = s;
    while (true) {
        const n: u16 = @intCast(@min(rest.len, 65535));
        try w.writeByte(@intFromBool(n == rest.len));
        try w.writeInt(u16, n, .little);
        try w.writeInt(u16, ~n, .little);
        try w.writeAll(rest[0..n]);
        rest = rest[n..];
        if (rest.len == 0) break;
    }
    if (how == .gzip) {
        try w.writeInt(u32, std.hash.Crc32.hash(s), .little);
        try w.writeInt(u32, @truncate(s.len), .little);
    } else try w.writeInt(u32, std.hash.Adler32.hash(s), .big);
    return out.written();
}

// ---- answers -----------------------------------------------------------------------------------------------

const Handler = struct { []const u8, *const fn (c: *Exchange) anyerror!void };

const xhr = "xhr/resources/";
const api = "fetch/api/resources/";
const script = "html/semantics/scripting-1/the-script-element/";

const handlers = [_]Handler{
    .{ api ++ "authentication.py", login },
    .{ api ++ "bad-chunk-encoding.py", badChunks },
    .{ api ++ "cache.py", cache },
    .{ api ++ "clean-stash.py", cleanStash },
    .{ api ++ "dump-authorization-header.py", authorization },
    .{ api ++ "echo-content.py", echoContent },
    .{ api ++ "echo-header-bytes.py", headerBytes },
    .{ api ++ "infinite-slow-response.py", endless },
    .{ api ++ "inspect-headers.py", inspect },
    .{ api ++ "method.py", methodOf },
    .{ api ++ "preflight.py", preflight },
    .{ api ++ "redirect-empty-location.py", emptyLocation },
    .{ api ++ "redirect.py", redirect },
    .{ api ++ "script-with-header.py", scriptWithType },
    .{ api ++ "stash-put.py", stashPut },
    .{ api ++ "stash-take.py", stashTake },
    .{ api ++ "stashed-chunk.py", threeParts },
    .{ api ++ "status.py", statusOf },
    .{ api ++ "trickle.py", trickle },
    .{ xhr ++ "accept.py", accept },
    .{ xhr ++ "accept-language.py", acceptLanguage },
    .{ xhr ++ "access-control-allow-lists.py", allowLists },
    .{ xhr ++ "access-control-allow-with-body.py", allowWithBody },
    .{ xhr ++ "access-control-auth-basic.py", corsLogin },
    .{ xhr ++ "access-control-basic-allow-no-credentials.py", allowOrigin },
    .{ xhr ++ "access-control-basic-allow-star.py", allowStar },
    .{ xhr ++ "access-control-basic-allow.py", allowCredentials },
    .{ xhr ++ "access-control-basic-cors-safelisted-request-headers.py", safeRequest },
    .{ xhr ++ "access-control-basic-cors-safelisted-response-headers.py", safeResponse },
    .{ xhr ++ "access-control-basic-denied.py", denied },
    .{ xhr ++ "access-control-basic-options-not-supported.py", noOptions },
    .{ xhr ++ "access-control-basic-preflight-cache-invalidation.py", cacheInvalid },
    .{ xhr ++ "access-control-basic-preflight-cache-timeout.py", cacheTimeout },
    .{ xhr ++ "access-control-basic-preflight-cache.py", cacheUsed },
    .{ xhr ++ "access-control-basic-put-allow.py", putAllowed },
    .{ xhr ++ "access-control-cookie.py", cookie },
    .{ xhr ++ "access-control-origin-header.py", originHeader },
    .{ xhr ++ "access-control-preflight-denied.py", preflightDenied },
    .{ xhr ++ "access-control-preflight-request-allow-headers-returns-star.py", headersStar },
    .{ xhr ++ "access-control-preflight-request-header-lowercase.py", headerLower },
    .{ xhr ++ "access-control-preflight-request-header-returns-origin.py", headerOrigin },
    .{ xhr ++ "access-control-preflight-request-header-sorted.py", headersSorted },
    .{ xhr ++ "access-control-preflight-request-headers-origin.py", headersNoOrigin },
    .{ xhr ++ "access-control-preflight-request-invalid-status.py", preflightStatus },
    .{ xhr ++ "access-control-preflight-request-must-not-contain-cookie.py", preflightNoCookie },
    .{ xhr ++ "authentication.py", session },
    .{ xhr ++ "auth1/auth.py", session },
    .{ xhr ++ "auth2/auth.py", session },
    .{ xhr ++ "auth2/corsenabled.py", corsSession },
    .{ xhr ++ "auth3/auth.py", session },
    .{ xhr ++ "auth4/auth.py", session },
    .{ xhr ++ "auth5/auth.py", secretLogin },
    .{ xhr ++ "auth6/auth.py", secretLogin },
    .{ xhr ++ "auth7/corsenabled.py", corsSession },
    .{ xhr ++ "auth8/corsenabled-no-authorize.py", corsSessionQuiet },
    .{ xhr ++ "auth9/auth.py", session },
    .{ xhr ++ "auth10/auth.py", session },
    .{ xhr ++ "auth11/auth.py", session },
    .{ xhr ++ "bad-chunk-encoding.py", badChunks },
    .{ xhr ++ "chunked.py", chunked },
    .{ xhr ++ "conditional.py", conditional },
    .{ xhr ++ "content-in-chunks.py", contentInChunks },
    .{ xhr ++ "content.py", contentOf },
    .{ xhr ++ "cors-upload-listener-timing.py", methodsSeen },
    .{ xhr ++ "corsenabled.py", corsEnabled },
    .{ xhr ++ "delay.py", late },
    .{ xhr ++ "echo-content-cors.py", echoCors },
    .{ xhr ++ "echo-content-type.py", echoType },
    .{ xhr ++ "echo-headers.py", echoHeaders },
    .{ xhr ++ "echo-method.py", echoMethod },
    .{ xhr ++ "empty-div-utf8-html.py", page("text/html;charset=utf-8", "<!DOCTYPE html><div></div>") },
    .{ xhr ++ "form.py", formOf },
    .{ xhr ++ "get-set-cookie.py", setCookie },
    .{ xhr ++ "gzip.py", gzipped },
    .{ xhr ++ "header-user-agent.py", userAgent },
    .{ xhr ++ "headers.py", someHeaders },
    .{ xhr ++ "img-utf8-html.py", page("text/html;charset=utf-8", "<img>foo") },
    .{ xhr ++ "infinite-redirects.py", endlessRedirects },
    .{ xhr ++ "inspect-headers.py", inspectRaw },
    .{ xhr ++ "invalid-utf8-html.py", page("text/html;charset=utf-8", "\xff") },
    .{ xhr ++ "invalid-utf8.py", page("application/json", "{\"key\":\"\xff\"}") },
    .{ xhr ++ "json-with-bom.py", page("application/json", "\xef\xbb\xbf{\"key\":\"value\"}") },
    .{ xhr ++ "last-modified.py", lastModified },
    .{ xhr ++ "no-custom-header-on-preflight.py", noCustomHeader },
    .{ xhr ++ "parse-headers.py", parseHeaders },
    .{ xhr ++ "redirect-cors.py", redirectCors },
    .{ xhr ++ "redirect.py", xhrRedirect },
    .{ xhr ++ "requri.py", requestUri },
    .{ xhr ++ "reset-token.py", resetToken },
    .{ xhr ++ "shift-jis-html.py", page("text/html;charset=shift-jis", "\x83\x65\x83\x58\x83\x67") },
    .{ xhr ++ "status.py", statusOf },
    .{ xhr ++ "trickle.py", trickle },
    .{ xhr ++ "upload.py", upload },
    .{ xhr ++ "win-1252-html.py", page("text/html;charset=windows-1252", "\xc3\xbf") },
    .{ xhr ++ "win-1252-xml.py", page("application/xml;charset=windows-1252", "<\xff/>") },
    .{ xhr ++ "zlib.py", deflated },
    .{ "FileAPI/file/resources/echo-content-escaped.py", echoEscaped },
    .{ "common/redirect.py", plainRedirect },
    .{ "common/redirect-opt-in.py", plainRedirect },
    .{ "common/slow-redirect.py", slowRedirect },
    .{ "common/slow.py", slow },
    .{ "common/echo.py", echoParameter },
    .{ "html/infrastructure/urls/terminology-0/resources/echo-referrer-text.py", referrerAs("text/plain", "", "", false) },
    .{ "html/webappapis/scripting/processing-model-2/unhandled-promise-rejections/support/promise-access-control.py", promiseScript },
    .{ script ++ "log.py", logScript },
    .{ script ++ "module-fetch-tester.py", moduleTester },
    .{ script ++ "script-not-found-not-executed.py", missingScript },
    .{ script ++ "script-not-found-not-executed-2.py", page("text/javascript", "test2_token = \"script executed\";") },
    .{ script ++ "serve-custom-response.py", customResponse },
    .{ script ++ "serve-with-content-type.py", withType },
    .{ script ++ "resources/controlled-stylesheet.py", controlledSheet },
    .{ script ++ "resources/cross-origin.py", crossOriginScript },
    .{ script ++ "resources/load-error-events.py", loadErrorEvents },
    .{ script ++ "json-module/load-error-events.py", importEvents("module.json", "json") },
    .{ script ++ "text-module/load-error-events.py", importEvents("file.txt", "text") },
    .{ script ++ "css-module/resources/load-error-events.py", importEvents("basic.css", "css") },
    .{ script ++ "module/dynamic-import/beta/redirect.py", plainRedirect },
    .{ script ++ "module/resources/delayed-modulescript.py", delayedModule },
    .{ script ++ "module/resources/referrer-checker.py", referrerAs("text/javascript", "export const referrer = '", "';", true) },
    .{ script ++ "json-module/referrer-checker.py", referrerAs("application/json", "{\"referrer\": \"", "\"}", true) },
    .{ script ++ "text-module/referrer-checker.py", referrerAs("text/plain", "", "", true) },
    .{ script ++ "css-module/resources/referrer-checker.py", referrerAs("text/css", ".referrer { content: \"", "\" }", true) },
};

fn page(comptime kind: []const u8, comptime body: []const u8) *const fn (c: *Exchange) anyerror!void {
    return struct {
        fn f(c: *Exchange) anyerror!void {
            try c.kind(kind);
            c.content = body;
        }
    }.f;
}

fn referrerAs(comptime kind: []const u8, comptime before: []const u8, comptime after: []const u8, comptime star: bool) *const fn (c: *Exchange) anyerror!void {
    return struct {
        fn f(c: *Exchange) anyerror!void {
            try c.kind(kind);
            if (star) try c.allow("Origin", "*");
            c.content = try c.print("{s}{s}{s}", .{ before, c.sentOr("referer", ""), after });
        }
    }.f;
}

const Login = struct { user: []const u8, pass: []const u8 };

fn loginOf(c: *Exchange) !?Login {
    const v = c.sent("authorization") orelse return null;
    if (!std.ascii.startsWithIgnoreCase(v, "basic ")) return null;
    const text = std.mem.trim(u8, v[6..], " ");
    const d = std.base64.standard.Decoder;
    const out = try c.a.alloc(u8, try d.calcSizeForSlice(text));
    try d.decode(out, text);
    const colon = std.mem.indexOfScalar(u8, out, ':') orelse return null;
    return .{ .user = out[0..colon], .pass = out[colon + 1 ..] };
}

fn login(c: *Exchange) !void {
    if (try loginOf(c)) |l| if (eql(u8, l.user, "user") and eql(u8, l.pass, "password")) {
        c.content = "Authentication done";
        return;
    };
    c.status = 401;
    try c.add("WWW-Authenticate", try c.print("Basic realm=\"{s}\"", .{c.get("realm") orelse "test"}));
    c.content = "Please login with credentials 'user' and 'password'";
}

fn secretLogin(c: *Exchange) !void {
    const l = try loginOf(c) orelse Login{ .user = "", .pass = "" };
    const good = eql(u8, l.user, "usr") and eql(u8, l.pass, "secret");
    if (good) try c.kind("text/plain") else {
        c.status = 401;
        try c.add("Status", "401 Authorization required");
        try c.add("WWW-Authenticate", "Basic realm=\"test\"");
    }
    c.content = try c.print("{s}{s}\n{s}", .{ if (good) "" else "User name/password wrong or not given: ", l.user, l.pass });
}

fn session(c: *Exchange) !void {
    const token = c.sent("x-user");
    const l = try loginOf(c) orelse {
        if (token) |t| {
            if (try c.s.take(c.a, t) != null) {
                c.content = "FAIL (did not authorize)";
                return;
            }
            try c.s.put(t, "1");
        }
        c.status = 401;
        try c.add("WWW-Authenticate", "Basic realm=\"test\"");
        c.content = "FAIL (should be transparent)";
        return;
    };
    const asked = if (token) |t| try c.s.take(c.a, t) != null else false;
    if (token) |t| try c.add("XHR-USER", t);
    try c.add("SES-USER", l.user);
    try c.add("X-challenge", if (asked) "DID" else "DID-NOT");
    c.content = try c.print("{s}\n{s}", .{ l.user, l.pass });
}

fn corsSessionQuiet(c: *Exchange) !void {
    try c.allow("Origin", c.sent("origin"));
    try c.allow("Credentials", "true");
    try c.allow("Methods", "GET");
    try c.allow("Headers", "x-user, x-pass");
    try c.add("Access-Control-Expose-Headers", "x-challenge, xhr-user, ses-user");
    if (!c.is("OPTIONS")) try session(c);
}

fn corsSession(c: *Exchange) !void {
    try corsSessionQuiet(c);
    try c.allow("Headers", "authorization, x-user, x-pass");
}

fn corsLogin(c: *Exchange) !void {
    try c.add("Cache-Control", "no-store");
    try c.allow("Origin", c.sent("origin"));
    try c.allow("Credentials", "true");
    if (c.is("OPTIONS")) return c.allow("Methods", "PUT");
    if (try loginOf(c)) |l| if (eql(u8, l.user, c.get("uid") orelse "")) {
        c.content = try c.print("User: {s}, Password: {s}", .{ l.user, l.pass });
        return;
    };
    try c.add("WWW-Authenticate", "Basic realm='Test Realm/Cross Origin'");
    c.status = 401;
    c.content = "Authentication cancelled";
}

fn authorization(c: *Exchange) !void {
    try c.kind("text/html");
    try c.add("Cache-Control", "no-cache");
    if (c.has("strip_auth_header") and c.is("OPTIONS") and std.ascii.findIgnoreCase(c.sentOr("access-control-request-headers", ""), "authorization") != null) {
        c.status = 500;
        c.content = "fail";
        return;
    }
    try c.allow("Origin", c.sentOr("origin", "*"));
    if (c.sent("origin") != null) try c.allow("Credentials", "true");
    try c.allow("Headers", "Authorization");
    c.content = c.sentOr("authorization", "none");
}

fn badChunks(c: *Exchange) !void {
    const ms = c.number("ms", 100);
    c.sleep(ms);
    try c.add("Transfer-Encoding", "chunked");
    try c.kind("text/plain");
    try c.begin(null);
    for (0..c.number("count", 5)) |_| {
        c.sleep(ms);
        try c.piece("a\r\nTEST_CHUNK\r\n");
    }
    try c.piece("garbage");
}

fn chunked(c: *Exchange) !void {
    try c.add("Transfer-Encoding", "chunked");
    try c.add("Trailer", "X-Test-Me");
    try c.kind("text/plain");
    try c.begin(null);
    for ([_][]const u8{ "First chunk\r\n", "Second chunk\r\n", "Yet another (third) chunk\r\n", "Yet another (fourth) chunk\r\n" }) |x| try c.out.print("{x}\r\n{s}\r\n", .{ x.len, x });
    try c.piece("0\r\nX-Test-Me: Trailer header value\r\n\r\n");
}

fn contentInChunks(c: *Exchange) !void {
    try c.kind(c.get("type") orelse "text/plain");
    try c.add("Transfer-Encoding", "chunked");
    try c.begin(null);
    var it = std.mem.splitScalar(u8, c.query, '&');
    while (it.next()) |p| if (std.mem.startsWith(u8, p, "chunk=")) {
        const bytes = try c.a.alloc(u8, (p.len - 6) / 2);
        _ = try std.fmt.hexToBytes(bytes, p[6..]);
        c.sleep(c.number("ms", 100));
        try c.out.print("{x}\r\n{s}\r\n", .{ bytes.len, bytes });
        try c.out.flush();
    };
    try c.piece("0\r\n\r\n");
}

fn trickle(c: *Exchange) !void {
    const ms = c.number("ms", 500);
    const count = c.number("count", 50);
    if (!c.has("notype")) try c.kind("text/plain");
    c.sleep(ms);
    try c.begin(if (c.has("specifylength")) count * "TEST_TRICKLE\n".len else null);
    for (0..count) |_| {
        c.sleep(ms);
        try c.piece("TEST_TRICKLE\n");
    }
}

fn threeParts(c: *Exchange) !void {
    try c.kind("application/octet-stream");
    try c.add("Cache-Control", "no-store");
    try c.begin(null);
    inline for ("ABC") |x| {
        try c.piece(&@as([4096]u8, @splat(x)));
        c.sleep(100);
    }
}

fn endless(c: *Exchange) !void {
    const state = c.get("stateKey");
    if (state) |k| try c.s.put(k, "\"open\"");
    defer if (state) |k| c.s.put(k, "\"closed\"") catch {};
    try c.kind("text/plain");
    try c.begin(null);
    try c.piece(&@as([2048]u8, @splat('.')));
    // The page that would break it off waits for its end.
    for (0..100) |_| {
        c.piece(".") catch return;
        if (c.get("abortKey")) |k| if (try c.s.take(c.a, k) != null) return;
        c.sleep(100);
    }
}

fn late(c: *Exchange) !void {
    c.sleep(c.number("ms", 500));
    try c.allow("Origin", "*");
    try c.allow("Methods", "YO");
    try c.kind("text/plain");
    c.content = "TEST_DELAY";
}

fn slow(c: *Exchange) !void {
    c.sleep(c.number("delay", 2000));
}

fn cache(c: *Exchange) !void {
    if (eql(u8, c.sentOr("if-none-match", ""), "\"123abc\"")) {
        c.status = 304;
        return c.add("X-HTTP-STATUS", "304");
    }
    try c.add("ETag", "\"123abc\"");
    try c.kind("text/plain");
    c.content = "lorem ipsum dolor sit amet";
}

fn conditional(c: *Exchange) !void {
    try c.allow("Origin", "*");
    if (c.is("OPTIONS")) return c.allow("Headers", "IF-NONE-MATCH");
    const tag = c.get("tag");
    const date = c.get("date") orelse "";
    if (tag) |t| try c.add("ETag", try c.print("\"{s}\"", .{t})) else if (date.len > 0) try c.add("Last-Modified", date);
    const match = c.sent("if-none-match");
    const modified = c.sent("if-modified-since");
    if (match != null and tag != null and eql(u8, match.?, tag.?) or modified != null and eql(u8, modified.?, date)) {
        if (!c.has("cors")) try c.allow("Origin", null);
        c.status = 304;
        c.reason = "SUPERCOOL";
        return;
    }
    try c.kind("text/plain");
    c.content = "MAYBE NOT";
}

fn lastModified(c: *Exchange) !void {
    try c.add("Last-Modified", "Tue, 15 Nov 1994 12:45:26 GMT");
    try c.kind("application/xml");
    c.content = try c.load(xhr ++ "well-formed.xml") orelse "";
}

fn cleanStash(c: *Exchange) !void {
    c.content = if (try c.s.take(c.a, c.get("token") orelse "") != null) "1" else "0";
}

fn stashPut(c: *Exchange) !void {
    c.content = "done";
    try c.allow("Origin", "*");
    if (c.is("OPTIONS")) {
        try c.allow("Methods", "*");
        return c.allow("Headers", "*");
    }
    if (c.has("disallow_cross_origin")) {
        try c.allow("Origin", null);
        const own = try c.print("http://{s}", .{c.sentOr("host", "")});
        if (!eql(u8, c.get("mode") orelse "", "no-cors") and !eql(u8, c.get("frame_origin") orelse "", own)) {
            c.content = "not stashing for cors request";
            return;
        }
    }
    try c.s.put(c.get("key") orelse "", try std.json.Stringify.valueAlloc(c.a, c.get("value") orelse "", .{}));
}

fn stashTake(c: *Exchange) !void {
    try c.allow("Origin", "*");
    try c.kind("application/json");
    c.content = try c.s.take(c.a, c.get("key") orelse "") orelse "null";
}

fn requestFacts(c: *Exchange, comptime prefix: []const u8) !void {
    try c.add(prefix ++ "Method", c.method);
    try c.add(prefix ++ "Content-Length", c.sentOr("content-length", "NO"));
    try c.add(prefix ++ "Content-Type", c.sentOr("content-type", "NO"));
}

fn echoContent(c: *Exchange) !void {
    try requestFacts(c, "X-Request-");
    try c.kind("text/plain");
    c.content = c.body;
}

fn echoEscaped(c: *Exchange) !void {
    try requestFacts(c, "X-Request-");
    try c.kind("text/plain; charset=UTF-8");
    var out: Io.Writer.Allocating = .init(c.a);
    for (c.body, 0..) |x, i| {
        const broken = x == '\r' and i + 1 < c.body.len and c.body[i + 1] == '\n' or x == '\n' and i > 0 and c.body[i - 1] == '\r';
        if (broken) try out.writer.writeByte(x) else if (x < 0x20 or x >= 0x7f) try out.writer.print("\\x{x:0>2}", .{x}) else if (x == '\\') try out.writer.writeAll("\\\\") else try out.writer.writeByte(x);
    }
    c.content = out.written();
}

fn contentOf(c: *Exchange) !void {
    try requestFacts(c, "X-Request-");
    try c.add("X-Request-Query", if (c.query.len > 0) c.query else "NO");
    try c.kind(if (c.get("response_charset_label")) |l| try c.print("text/plain;charset={s}", .{l}) else "text/plain");
    c.content = c.get("content") orelse c.body;
}

fn squeezed(c: *Exchange, zlib: bool) !void {
    try contentOf(c);
    c.content = try packed_(c.a, c.content, if (zlib) .zlib else .gzip);
    try c.add("Content-Encoding", if (zlib) "deflate" else "gzip");
}

fn gzipped(c: *Exchange) !void {
    try squeezed(c, false);
}

fn deflated(c: *Exchange) !void {
    try squeezed(c, true);
}

fn echoCors(c: *Exchange) !void {
    try requestFacts(c, "X-Request-");
    try c.allow("Credentials", "true");
    try c.kind("text/plain");
    const given = c.get("origin");
    try c.allow("Origin", given orelse c.sent("origin"));
    try c.allow("Headers", given orelse c.sent("access-control-request-headers"));
    if (given orelse c.sent("access-control-request-method")) |m| try c.allow("Methods", try c.print("OPTIONS, {s}", .{m}));
    c.content = c.body;
}

fn echoType(c: *Exchange) !void {
    try c.kind("text/plain");
    c.content = c.sentOr("content-type", "");
}

fn echoMethod(c: *Exchange) !void {
    try c.kind("text/plain");
    c.content = c.method;
}

fn echoParameter(c: *Exchange) !void {
    c.content = c.get("content") orelse "";
}

fn echoHeaders(c: *Exchange) !void {
    try c.kind("text/plain");
    var out: Io.Writer.Allocating = .init(c.a);
    for (c.asked.items) |h| try out.writer.print("{s}: {s}\n", .{ h.name, h.value });
    c.content = out.written();
}

fn headerBytes(c: *Exchange) !void {
    try c.kind("text/plain");
    var out: Io.Writer.Allocating = .init(c.a);
    var it = std.mem.splitScalar(u8, c.get("headers") orelse "", '|');
    var first = true;
    while (it.next()) |n| {
        try out.writer.print("{s}{s}: {x}", .{ if (first) "" else "\n", n, c.sentOr(n, "") });
        first = false;
    }
    c.content = out.written();
}

fn inspect(c: *Exchange) !void {
    var names: std.ArrayList([]const u8) = .empty;
    if (c.get("headers")) |list| {
        var it = std.mem.splitScalar(u8, list, '|');
        while (it.next()) |n| {
            const own = try c.print("x-request-{s}", .{n});
            try names.append(c.a, own);
            if (c.sent(n)) |v| try c.add(own, v);
        }
    }
    try c.kind("text/plain");
    if (!c.has("cors")) return;
    try c.allow("Origin", c.sentOr("origin", "*"));
    try c.allow("Credentials", "true");
    try c.allow("Methods", "GET, POST, HEAD");
    try c.add("Access-Control-Expose-Headers", try std.mem.join(c.a, ", ", names.items));
    if (c.get("allow_headers")) |v| return c.allow("Headers", v);
    names.clearRetainingCapacity();
    for (c.asked.items) |h| try names.append(c.a, h.name);
    try c.allow("Headers", try std.mem.join(c.a, ", ", names.items));
}

fn inspectRaw(c: *Exchange) !void {
    if (c.has("cors")) try corsLists(c, "x-request-method, x-request-content-type, x-request-query, x-request-content-length");
    try c.kind("text/plain");
    const v = c.get("filter_value") orelse "";
    const n = c.get("filter_name") orelse "";
    var out: Io.Writer.Allocating = .init(c.a);
    for (c.asked.items) |h| {
        if (v.len > 0) {
            if (eql(u8, h.value, v)) try out.writer.print("{s},", .{h.name});
        } else if (eqlIgnoreCase(h.name, n)) try out.writer.print("{s}: {s}\n", .{ h.name, h.value });
    }
    c.content = out.written();
}

fn corsLists(c: *Exchange, exposed: []const u8) !void {
    try c.allow("Origin", "*");
    try c.allow("Credentials", "true");
    try c.allow("Methods", "GET, POST, PUT, FOO");
    try c.allow("Headers", "x-test, x-foo");
    try c.add("Access-Control-Expose-Headers", exposed);
}

fn corsEnabled(c: *Exchange) !void {
    try corsLists(c, "x-request-method, x-request-content-type, x-request-query, x-request-content-length, x-request-data");
    c.sleep(1000 * @as(u64, c.number("delay", 0)));
    if (c.has("safelist_content_type")) try c.add("Access-Control-Allow-Headers", "content-type");
    try requestFacts(c, "X-Request-");
    try c.add("X-Request-Query", if (c.query.len > 0) c.query else "NO");
    try c.add("X-Request-Data", c.body);
    c.content = "Test";
}

fn methodOf(c: *Exchange) !void {
    if (c.has("cors")) try corsLists(c, "x-request-method");
    try requestFacts(c, "x-request-");
    inline for (.{ "content-encoding", "content-language", "content-location" }) |n| try c.add("x-request-" ++ n, c.sentOr(n, "NO"));
    c.content = c.body;
}

fn statusOf(c: *Exchange) !void {
    c.status = @intCast(c.number("code", 200));
    c.reason = c.get("text") orelse "OMG";
    try c.kind(c.get("type") orelse "");
    try c.add("X-Request-Method", c.method);
    c.content = c.get("content") orelse "";
}

const Seen = struct { control: ?[]const u8 = "", preflight: bool = false, referrer: []const u8 = "", agent: []const u8 = "", asked: u32 = 0, fail_next: bool = false };

fn preflight(c: *Exchange) !void {
    try c.kind("text/plain");
    const token = if (c.get("token")) |t| try c.print("preflight {s}", .{t}) else "";
    var seen: Seen = .{};
    if (token.len > 0) if (try c.s.take(c.a, token)) |s| {
        seen = try std.json.parseFromSliceLeaky(Seen, c.a, s, .{});
    };
    if (!c.is("OPTIONS") and seen.fail_next) seen.fail_next = false else if (c.get("origin")) |list| {
        var it = std.mem.splitSequence(u8, list, ", ");
        while (it.next()) |o| try c.add("Access-Control-Allow-Origin", o);
    } else try c.allow("Origin", "*");
    if (c.has("clear-stash")) {
        c.content = if (seen.preflight) "1" else "0";
        return;
    }
    defer if (token.len > 0) {
        if (std.json.Stringify.valueAlloc(c.a, seen, .{})) |s| c.s.put(token, s) catch {} else |_| {}
    };
    if (c.has("options-count")) {
        c.content = try c.print("{d}", .{seen.asked});
        return;
    }
    if (c.has("fail-next")) {
        seen.fail_next = true;
        c.content = "1";
        return;
    }
    if (c.has("credentials")) try c.allow("Credentials", "true");
    if (c.is("OPTIONS")) {
        if (c.sent("access-control-request-method") == null) return c.fail("ERROR: No access-control-request-method in preflight!");
        if (!eql(u8, c.sentOr("accept", ""), "*/*")) return c.fail("ERROR: Invalid access in preflight!");
        if (c.has("control_request_headers")) seen.control = c.sent("access-control-request-headers");
        if (c.get("max_age")) |v| try c.add("Access-Control-Max-Age", v);
        try c.allow("Headers", c.get("allow_headers"));
        try c.allow("Methods", c.get("allow_methods"));
        c.status = @intCast(c.number("preflight_status", 200));
        seen.preflight = true;
        seen.referrer = c.sentOr("referer", "");
        seen.agent = c.sentOr("user-agent", "");
        seen.asked += 1;
        return;
    }
    if (c.has("checkUserAgentHeaderInPreflight") and !eql(u8, c.sentOr("user-agent", ""), seen.agent)) return c.fail("ERROR: No user-agent header in preflight");
    try c.add("Access-Control-Expose-Headers", "x-did-preflight, x-control-request-headers, x-referrer, x-preflight-referrer, x-origin");
    try c.add("x-did-preflight", if (seen.preflight) "1" else "0");
    if (seen.control) |v| try c.add("x-control-request-headers", v);
    try c.add("x-preflight-referrer", seen.referrer);
    try c.add("x-referrer", c.sentOr("referer", ""));
    try c.add("x-origin", c.sentOr("origin", ""));
}

fn emptyLocation(c: *Exchange) !void {
    c.status = @intCast(c.number("status", 302));
    try c.add("Location", "");
}

const Turns = struct { count: u32 = 0, preflight: bool = false };

fn redirect(c: *Exchange) !void {
    try c.kind("text/plain");
    try c.add("Cache-Control", "no-cache");
    try c.add("Pragma", "no-cache");
    try c.allow("Origin", c.sentOr("origin", "*"));
    if (c.sent("origin") != null) try c.allow("Credentials", "true");
    const token = c.get("token");
    var turns: Turns = .{};
    if (token) |t| if (try c.s.take(c.a, t)) |s| {
        turns = try std.json.parseFromSliceLeaky(Turns, c.a, s, .{});
    };
    defer if (token) |t| {
        if (std.json.Stringify.valueAlloc(c.a, turns, .{})) |s| c.s.put(t, s) catch {} else |_| {}
    };
    if (c.is("OPTIONS")) {
        try c.allow("Headers", c.get("allow_headers"));
        turns.preflight = true;
        if (!c.has("redirect_preflight")) return;
    }
    c.status = @intCast(c.number("redirect_status", 302));
    if (!c.has("redirect_status")) if (find(c.a, c.body, "redirect_status")) |v| {
        c.status = try std.fmt.parseInt(u16, v, 10);
    };
    turns.count += 1;
    if (c.get("location")) |to| {
        const colon = std.mem.indexOfAny(u8, to, ":/?#");
        const other = if (colon) |i| to[i] == ':' and !eqlIgnoreCase(to[0..i], "http") and !eqlIgnoreCase(to[0..i], "https") else false;
        try c.add("Location", if (c.has("simple") or other) to else try c.print("{s}{s}{s}&count={d}", .{ to, if (std.mem.indexOfScalar(u8, to, '?') != null) "&" else "?", c.query, turns.count }));
    }
    if (c.get("redirect_referrerpolicy")) |v| try c.add("Referrer-Policy", v);
    c.sleep(c.number("delay", 0));
    if (token != null) if (c.has("max_count")) if (turns.count > c.number("max_count", 0)) {
        c.status = 200;
        c.headers.clearRetainingCapacity();
        // The last answer is no redirect.
        c.content = try c.print("{d}", .{turns.count - 1});
        try c.allow("Origin", "*");
    };
}

fn plainRedirect(c: *Exchange) !void {
    c.status = @intCast(c.number("status", 302));
    try c.add("Location", c.get("location") orelse "");
    if (c.has("enable-cors")) if (c.sent("origin")) |o| {
        try c.kind("text/plain");
        try c.allow("Origin", o);
        try c.allow("Credentials", "true");
    };
}

fn slowRedirect(c: *Exchange) !void {
    c.sleep(1000 * @as(u64, c.number("delay", 2)));
    try plainRedirect(c);
}

fn redirectCors(c: *Exchange) !void {
    const to = c.get("location") orelse "";
    if (c.is("GET") or c.has("redirect_preflight")) {
        c.status = 302;
        try c.add("Location", to);
    }
    if (c.is("OPTIONS")) try c.allow("Methods", "GET");
    if (c.has("allow_origin")) try c.allow("Origin", c.sent("origin"));
    try c.allow("Headers", c.get("allow_header"));
}

fn xhrRedirect(c: *Exchange) !void {
    const code = c.number("code", 302);
    c.sleep(c.number("delay", 0));
    if (c.has("followed")) {
        c.content = "MAGIC HAPPENED";
        return;
    }
    // What the parameter says is taken apart once more, as a parameter.
    const given = c.get("location") orelse try c.print("{s}?followed", .{c.path});
    const to = try decode(c.a, given[0 .. std.mem.indexOfScalar(u8, given, '&') orelse given.len], true);
    c.status = @intCast(code);
    c.reason = "WEBSRT MARKETING";
    try c.add("Location", if (std.mem.startsWith(u8, to, "redirect.py")) try c.print("{s}&code={d}", .{ to, code }) else to);
    c.content = "TEST";
}

fn endlessRedirects(c: *Exchange) !void {
    const moved = eql(u8, c.get("type") orelse "", "301");
    const mix = eql(u8, c.get("mix") orelse "", "1");
    c.status = 301;
    try c.add("Location", try c.print("http://{s}{s}?page={s}&type={s}&mix={d}", .{
        c.sentOr("host", ""),                                                          c.path,
        if (eql(u8, c.get("page") orelse "", "alternate")) "default" else "alternate", if (moved != mix) "301" else "302",
        @intFromBool(mix),
    }));
}

fn accept(c: *Exchange) !void {
    try c.kind("text/plain");
    c.content = c.sentOr("accept", "NO");
}

fn acceptLanguage(c: *Exchange) !void {
    try c.kind("text/plain");
    c.content = c.sentOr("accept-language", "NO");
}

fn allowLists(c: *Exchange) !void {
    try c.allow("Origin", c.get("origin"));
    try c.allow("Headers", c.get("headers"));
    try c.allow("Methods", c.get("methods"));
    var out: Io.Writer.Allocating = .init(c.a);
    var j: std.json.Stringify = .{ .writer = &out.writer };
    try j.beginObject();
    for (c.asked.items) |h| {
        try j.objectField(try std.ascii.allocLowerString(c.a, h.name));
        try j.write(h.value);
    }
    try j.endObject();
    c.content = out.written();
}

fn allowWithBody(c: *Exchange) !void {
    try c.add("Cache-Control", "no-store");
    try c.allow("Headers", "X-Requested-With");
    try c.allow("Origin", "*");
    try c.allow("Methods", "*");
    try c.kind("text/plain");
    c.content = "PASS";
}

const allowed_text = "PASS: Cross-domain access allowed.";

fn allowOrigin(c: *Exchange) !void {
    try c.kind("text/plain");
    try c.allow("Origin", c.sent("origin"));
    c.content = allowed_text;
}

fn allowStar(c: *Exchange) !void {
    try allowOrigin(c);
    try c.allow("Origin", "*");
}

fn allowCredentials(c: *Exchange) !void {
    try allowOrigin(c);
    try c.allow("Credentials", "true");
}

fn denied(c: *Exchange) !void {
    try c.kind("text/plain");
    c.content = "FAIL: Cross-domain access allowed.";
}

fn originHeader(c: *Exchange) !void {
    try allowStar(c);
    c.content = try c.print(allowed_text ++ "\nHTTP_ORIGIN: {s}", .{c.sentOr("origin", "")});
}

fn safeRequest(c: *Exchange) !void {
    if (!c.is("POST")) return c.fail("");
    try c.allow("Credentials", "true");
    try c.allow("Origin", c.sent("origin"));
    inline for (.{ "Accept", "Accept-Language", "Content-Language", "Content-Type" }) |n| c.content = try c.print("{s}{s}: {s}\n", .{ c.content, n, c.sentOr(n, "<None>") });
}

fn safeResponse(c: *Exchange) !void {
    try allowStar(c);
    try c.add("cache-control", "no cache");
    try c.add("content-language", "en");
    try c.add("expires", "Fri, 30 Oct 1998 14:19:41 GMT");
    try c.add("last-modified", "Tue, 15 Nov 1994 12:45:26 GMT");
    try c.add("pragma", "no-cache");
    try c.add("x-test", "foobar");
}

fn noOptions(c: *Exchange) !void {
    if (c.is("OPTIONS")) return c.fail("");
    if (c.sent("origin") == null) c.status = 500;
    try c.allow("Credentials", "true");
    try c.allow("Origin", c.sent("origin"));
}

fn putAllowed(c: *Exchange) !void {
    try allowCredentials(c);
    c.content = "";
    if (c.is("OPTIONS")) return c.allow("Methods", "PUT");
    c.content = if (c.is("PUT")) try c.print(allowed_text ++ "\n{s}", .{c.body}) else try c.print("Wrong method: {s}", .{c.method});
}

/// What a page asked so far, for the tests of how long a preflight's answer is remembered.
const Step = enum { nothing, asked, put, asked_again };

fn remembered(c: *Exchange, which: enum { invalidation, timeout, use }) !void {
    try c.allow("Origin", c.sent("origin"));
    try c.allow("Credentials", "true");
    const token = c.get("token") orelse "";
    const text = try c.s.take(c.a, token) orelse "";
    const step = std.meta.stringToEnum(Step, text) orelse .nothing;
    const ask = c.is("OPTIONS");
    const put = c.is("PUT");
    const wrong = try c.print("FAIL {s}: {t}", .{ c.method, step });
    if (which == .use) c.status = 400;
    var next: ?Step = null;
    switch (step) {
        .nothing => if (ask) {
            try c.allow("Methods", "PUT");
            if (which == .timeout) try c.allow("Headers", "x-test");
            try c.add("Access-Control-Max-Age", if (which == .timeout) "1" else "10");
            next = .asked;
        },
        .asked => if (put) {
            c.content = "PASS: First PUT request.";
            next = .put;
        },
        .put => if (which == .use) {
            if (put) {
                c.status = 200;
                c.content = "PASS: Second PUT request. Preflight worked.";
                return;
            }
            if (ask) {
                try c.allow("Methods", "PUT");
                next = .asked_again;
            }
        } else if (ask) {
            try c.allow("Methods", "PUT, XMETHOD");
            try c.allow("Headers", "x-test");
            next = .asked_again;
        } else {
            c.content = try c.print("FAIL {s}: Second PUT request sent without preflight", .{c.method});
            return;
        },
        .asked_again => if (which != .use and !ask) {
            c.content = "PASS: Second OPTIONS request was sent.";
            return;
        },
    }
    if (next) |n| {
        c.status = 200;
        try c.s.put(token, @tagName(n));
    } else c.content = wrong;
}

fn cacheInvalid(c: *Exchange) !void {
    try remembered(c, .invalidation);
}

fn cacheTimeout(c: *Exchange) !void {
    try remembered(c, .timeout);
}

fn cacheUsed(c: *Exchange) !void {
    try remembered(c, .use);
}

fn preflightDenied(c: *Exchange) !void {
    try c.add("Cache-Control", "no-store");
    try c.allow("Origin", c.sent("origin"));
    try c.add("Access-Control-Max-Age", "1");
    const token = c.get("token") orelse "";
    const state = try c.s.take(c.a, token) orelse "";
    const command = c.get("command") orelse "";
    if (eql(u8, command, "reset")) {
        if (!c.is("GET")) return c.fail("FAIL: Invalid Method.");
        c.content = "Server state reset";
    } else if (state.len == 0) {
        if (!c.is("OPTIONS")) return c.fail("FAIL: Uninitialized");
        c.content = "This request should not be displayed.";
        try c.s.put(token, "Denied");
    } else if (eql(u8, state, "Denied")) {
        if (c.is("GET") and eql(u8, command, "complete")) {
            c.content = "Request successfully blocked.";
            return;
        }
        try c.s.put(token, "Deny Ignored");
        c.fail("FAIL: The request was not denied.");
    } else c.fail("FAIL: Deny Ignored");
}

fn passWith(c: *Exchange, name: []const u8) !void {
    if (c.sent(name) == null) return c.fail("FAIL");
    try c.kind("text/plain");
    c.content = "PASS";
}

fn headersStar(c: *Exchange) !void {
    try c.allow("Origin", "*");
    if (c.is("OPTIONS")) return c.allow("Headers", "*");
    try passWith(c, "x-test");
}

fn headerOrigin(c: *Exchange) !void {
    try c.allow("Origin", if (c.is("OPTIONS")) c.sent("origin") else "*");
    if (c.is("OPTIONS")) return c.allow("Headers", "X-Test");
    try passWith(c, "x-test");
}

fn headerLower(c: *Exchange) !void {
    try c.allow("Origin", "*");
    if (!c.is("OPTIONS")) return passWith(c, "x-test");
    var it = std.mem.splitScalar(u8, c.sentOr("access-control-request-headers", ""), ',');
    while (it.next()) |n| if (eql(u8, std.mem.trim(u8, n, " "), "x-test")) return c.allow("Headers", "X-Test");
    c.fail("");
}

fn headersSorted(c: *Exchange) !void {
    const list = "x-custom-s,x-custom-test,x-custom-u,x-custom-ua,x-custom-v";
    try c.allow("Origin", c.sent("origin"));
    if (!c.is("OPTIONS")) return passWith(c, "x-custom-s");
    try c.allow("Headers", list);
    if (!eql(u8, c.sentOr("access-control-request-headers", ""), list)) c.status = 400;
}

fn headersNoOrigin(c: *Exchange) !void {
    try c.allow("Origin", "*");
    if (!c.is("OPTIONS")) {
        c.content = c.sentOr("x-pass", "");
        return;
    }
    if (std.ascii.findIgnoreCase(c.sentOr("access-control-request-headers", ""), "origin") != null) return c.fail("Error: 'origin' included in Access-Control-Request-Headers");
    try c.allow("Headers", "x-pass");
}

fn preflightStatus(c: *Exchange) !void {
    try c.allow("Origin", c.sent("origin"));
    if (!c.is("OPTIONS")) return;
    c.status = @intCast(c.number("code", 200));
    try c.allow("Headers", "x-pass");
}

fn preflightNoCookie(c: *Exchange) !void {
    if (c.is("OPTIONS") and c.sent("cookie") != null) return c.fail("");
    try c.allow("Origin", c.sent("origin"));
    try c.allow("Credentials", "true");
    try c.allow("Headers", "X-Proprietary-Header");
    c.content = c.sentOr("cookie", "");
}

fn cookie(c: *Exchange) !void {
    try c.allow("Origin", c.sent("origin"));
    try c.allow("Credentials", "true");
    if (c.get("cookie_name")) |n| try c.add("Set-Cookie", try c.print("{s}=COOKIE; Path=/", .{n}));
}

fn setCookie(c: *Exchange) !void {
    try c.kind("text/plain");
    try c.add("Set-Cookie", "WK-test=1; Path=/");
    try c.add("Set-Cookie", "WK-test-secure=1; Path=/; Secure");
    c.content = c.sentOr("cookie", "");
}

fn methodsSeen(c: *Exchange) !void {
    const key = c.get("id") orelse "";
    const list = try c.s.take(c.a, key) orelse "";
    if (c.has("read")) {
        try c.allow("Origin", "*");
        try c.kind("application/json");
        c.content = try c.print("[{s}]", .{list});
        return;
    }
    try c.s.put(key, try c.print("{s}{s}{f}", .{ list, if (list.len > 0) "," else "", std.json.fmt(c.method, .{}) }));
    if (eql(u8, c.get("cors") orelse "", "allow")) {
        try c.allow("Origin", "*");
        try c.allow("Methods", "POST");
        try c.add("Access-Control-Max-Age", "0");
    }
    try c.kind("text/plain");
    if (!c.is("OPTIONS")) c.content = c.body;
}

fn userAgent(c: *Exchange) !void {
    try c.allow("Origin", "*");
    try c.allow("Headers", "x-test");
    if (c.sent("user-agent") == null) return c.fail("FAIL: User-Agent header missing");
    if (!c.is("OPTIONS")) c.content = "PASS";
}

fn someHeaders(c: *Exchange) !void {
    try c.kind("text/plain");
    for ([_]Header{
        .{ .name = "Server", .value = "wpt_server" },              .{ .name = "Date", .value = "Thu, 01 Jan 2026 00:00:00 GMT" },
        .{ .name = "X-Custom-Header", .value = "test" },           .{ .name = "Set-Cookie", .value = "test" },         .{ .name = "Set-Cookie2", .value = "test" },
        .{ .name = "X-Custom-Header-Empty", .value = "" },         .{ .name = "X-Custom-Header-Comma", .value = "1" }, .{ .name = "X-Custom-Header-Comma", .value = "2" },
        .{ .name = "X-Custom-Header-Bytes", .value = "\u{2026}" },
    }) |h| try c.add(h.name, h.value);
    c.content = "TEST";
}

fn noCustomHeader(c: *Exchange) !void {
    try c.allow("Origin", "*");
    try c.allow("Headers", "x-test");
    const token = c.get("token") orelse "";
    const there = c.sent("x-test") != null;
    if (c.is("OPTIONS")) return if (there) c.fail("FAIL: Invalid header in preflight request.") else c.s.put(token, "PASS");
    if (!there) return c.fail("FAIL: X-Test header missing in request");
    c.content = try c.s.take(c.a, token) orelse "Uninitialized";
}

fn parseHeaders(c: *Exchange) !void {
    try c.set("My-Custom-Header", c.get("my-custom-header"));
}

fn requestUri(c: *Exchange) !void {
    c.content = if (c.has("full")) try c.print("http://{s}{s}", .{ c.sentOr("host", ""), c.target }) else c.target;
}

fn resetToken(c: *Exchange) !void {
    try c.allow("Origin", c.sent("origin"));
    _ = try c.s.take(c.a, c.get("token") orelse "");
    c.content = "PASS";
}

fn formOf(c: *Exchange) !void {
    c.content = try c.print("id:{s};value:{s};", .{ try field(c, "id"), try field(c, "value") });
}

/// Of a form in either way of writing one.
fn field(c: *Exchange, name: []const u8) ![]const u8 {
    if (find(c.a, c.body, name)) |v| return v;
    const at = std.mem.indexOf(u8, c.body, try c.print("name=\"{s}\"\r\n\r\n", .{name})) orelse return "";
    const from = std.mem.indexOfPos(u8, c.body, at, "\r\n\r\n").? + 4;
    return c.body[from .. std.mem.indexOfPos(u8, c.body, from, "\r\n--") orelse c.body.len];
}

/// The parts of a `multipart/form-data` body: texts, then files with name, type and size.
fn upload(c: *Exchange) !void {
    const at = std.mem.indexOf(u8, c.sentOr("content-type", ""), "boundary=") orelse return c.fail("no boundary");
    const line = try c.print("--{s}", .{c.sent("content-type").?[at + "boundary=".len ..]});
    var texts: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitSequence(u8, c.body, line);
    _ = it.next();
    while (it.next()) |part| {
        if (std.mem.startsWith(u8, part, "--")) break;
        const end = std.mem.indexOf(u8, part, "\r\n\r\n") orelse return c.fail("a part without an end to its header");
        const head = part[0..end];
        const body = part[end + 4 .. part.len - 2];
        const name = quoted(head, " name=\"") orelse return c.fail("a part without a name");
        if (quoted(head, "filename=\"")) |f| {
            const t = std.mem.indexOf(u8, head, "Content-Type: ");
            try files.append(c.a, try c.print("{s}={s}:{s}:{d},", .{ name, f, if (t) |i| head[i + "Content-Type: ".len ..] else "None", body.len }));
        } else try texts.append(c.a, try c.print("{s}={s},", .{ name, body }));
    }
    for ([_][][]const u8{ texts.items, files.items }) |l| std.mem.sort([]const u8, l, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    c.content = try c.print("{s}\n{s}", .{ try std.mem.concat(c.a, u8, texts.items), try std.mem.concat(c.a, u8, files.items) });
}

fn quoted(s: []const u8, before: []const u8) ?[]const u8 {
    const i = (std.mem.indexOf(u8, s, before) orelse return null) + before.len;
    return s[i .. std.mem.indexOfScalarPos(u8, s, i, '"') orelse return null];
}

// ---- scripts --------------------------------------------------------------------------------------------------

const js = "text/javascript";

fn scriptWithType(c: *Exchange) !void {
    try c.kind(c.get("mime") orelse "");
    if (!eql(u8, c.get("content") orelse "", "empty")) c.content = "console.log('Script loaded')";
}

fn promiseScript(c: *Exchange) !void {
    try c.kind("application/javascript");
    if (!eql(u8, c.get("allow") orelse "false", "false")) try c.allow("Origin", "*");
    c.content = "function handleRejectedPromise(promise) { promise.catch(() => {}); } (function() { new Promise(function(resolve, reject) { reject(42); }); })();";
}

fn logScript(c: *Exchange) !void {
    try c.kind(js);
    c.sleep(1000 * @as(u64, c.number("sec", 0)));
    c.content = try c.print("log('{d}')", .{c.number("id", 0)});
}

fn missingScript(c: *Exchange) !void {
    try c.kind(js);
    c.status = 404;
    c.content = "test1_token = \"script executed\";";
}

fn delayedModule(c: *Exchange) !void {
    c.sleep(1000);
    try c.kind(js);
    c.content = "export let delayedLoaded = true;";
}

fn moduleTester(c: *Exchange) !void {
    const key = c.get("key") orelse "";
    var n = try std.fmt.parseInt(u32, try c.s.take(c.a, key) orelse "0", 10);
    const ask = eql(u8, c.get("action") orelse "", "stat");
    if (!ask) n += 1;
    const text = try c.print("{d}", .{n});
    try c.s.put(key, text);
    const mode = c.get("mode") orelse "fail-first";
    try c.kind("text/plain");
    if (ask) {
        c.content = text;
    } else if (eql(u8, mode, "always-fail") or eql(u8, mode, "fail-first") and n == 1) {
        c.status = 404;
        c.content = "not found";
    } else {
        try c.kind("application/javascript");
        c.content = "export default 'hello';";
    }
}

const Custom = struct { broken: bool = false, count: u32 = 0, code: u16 = 200, kind: []const u8 = "application/javascript" };

fn customResponse(c: *Exchange) !void {
    const key = c.get("key") orelse "";
    var x: Custom = if (try c.s.take(c.a, key)) |s| try std.json.parseFromSliceLeaky(Custom, c.a, s, .{}) else .{};
    const action = c.get("action") orelse "";
    if (action.len > 0) {
        try c.kind("text/plain");
        c.content = "OK";
        if (eql(u8, action, "stat")) c.content = try c.print("{d}", .{x.count});
        if (eql(u8, action, "reset-stat")) x.count = 0;
        if (eql(u8, action, "set")) {
            x.code = @intCast(c.number("code", x.code));
            x.kind = c.get("content-type") orelse x.kind;
            if (c.get("network-error")) |v| x.broken = eqlIgnoreCase(v, "true");
        }
    } else {
        x.count += 1;
        if (x.broken) {
            c.done = true;
            c.close = true;
        } else {
            try c.kind(x.kind);
            c.status = x.code;
            c.content = if (eql(u8, x.kind, "application/javascript")) "export default 'hello';" else if (eql(u8, x.kind, "application/json")) "{\"hello\": \"world\"}" else if (eql(u8, x.kind, "text/css")) "#test { background-color: rgb(0, 255, 0); }" else "42";
        }
    }
    try c.s.put(key, try std.json.Stringify.valueAlloc(c.a, x, .{}));
}

fn withType(c: *Exchange) !void {
    c.content = try c.load(try c.print(script ++ "{s}", .{c.get("fn") orelse ""})) orelse return c.fail("Not enough parameters or file not found");
    try c.kind(c.get("ct") orelse return c.fail("Not enough parameters or file not found"));
}

fn controlledSheet(c: *Exchange) !void {
    const token = c.get("token") orelse "";
    if (c.is("POST")) return c.s.put(token, "1");
    try c.kind("text/css");
    try c.begin(null);
    while (try c.s.take(c.a, token) == null) {
        c.piece("\n") catch return;
        c.sleep(10);
    }
}

fn crossOriginScript(c: *Exchange) !void {
    if (c.sent("origin")) |o| {
        try c.allow("Origin", o);
        try c.allow("Methods", "GET");
        try c.allow("Credentials", "true");
    }
    if (c.is("OPTIONS")) return;
    try c.kind(js);
    c.content = if (std.mem.indexOf(u8, c.sentOr("cookie", ""), "milk=1") != null) "var included = true;" else "var included = false;";
}

fn loadErrorEvents(c: *Exchange) !void {
    try c.kind(js);
    const t = c.get("test") orelse "";
    for (t) |x| if (!std.ascii.isAlphanumeric(x) and x != '_') return c.fail("");
    if (std.mem.indexOf(u8, t, "_load") != null) {
        c.content = try c.print("\"use strict\"; {s}.executed = true;", .{t});
    } else {
        c.status = 404;
        c.content = try c.print("\"use strict\"; {s}.test.step(function() {{ assert_unreached(\"404 script should not be executed\"); }});", .{t});
    }
}

fn importEvents(comptime file: []const u8, comptime kind: []const u8) *const fn (c: *Exchange) anyerror!void {
    return struct {
        fn answer(c: *Exchange) anyerror!void {
            try c.kind(js);
            const t = c.get("test") orelse "";
            for (t) |x| if (!std.ascii.isAlphanumeric(x) and x != '_') return c.fail("");
            c.content = if (std.mem.indexOf(u8, t, "_load") != null)
                try c.print("import \"./" ++ file ++ "\" with {{ type: \"" ++ kind ++ "\"}}; {s}.executed = true;", .{t})
            else
                try c.print("import \"./not_found." ++ kind ++ "\" with {{ type: \"" ++ kind ++ "\"}}; {s}.test.step(function() {{ assert_unreached(\"404 script should not be executed\"); }});", .{t});
        }
    }.answer;
}

test "parameters and templates" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("a b&c", find(a, "x=1&y=a+b%26c&y=2", "y").?);
    try t.expectEqualStrings("", find(a, "x&y=", "x").?);
    try t.expectEqual(null, find(a, "x&y=", "z"));
    try t.expectEqualStrings("%zz%4", try decode(a, "%zz%4", false));
    var s: Server = .{ .io = undefined, .root = "", .ports = .{ 81, 82 } };
    var c: Exchange = .{ .s = &s, .a = a, .port = 81, .out = undefined, .query = "q=<x>" };
    try t.expectEqualStrings("localhost:82 127.0.0.1 &lt;x&gt; {{other}} none", try c.filled("{{host}}:{{ports[http][1]}} {{domains[www1]}} {{GET[q]}} {{other}} {{header_or_default(referer, none)}}", true));
}

test "what is packed can be unpacked" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    inline for (.{ .gzip, .zlib }) |how| {
        var in: Io.Reader = .fixed(try packed_(arena.allocator(), "hello", how));
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var d: std.compress.flate.Decompress = .init(&in, how, &window);
        try t.expectEqualStrings("hello", try d.reader.allocRemaining(arena.allocator(), .unlimited));
    }
}
