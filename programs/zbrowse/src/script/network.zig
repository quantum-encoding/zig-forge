//! What becomes of a request a page's script makes: the rules of the Fetch standard that protect
//! others from the page. It runs on the host's side, so that a page never holds an answer it may
//! not read. One hop at a time goes through `Wire`; every hop, a redirect's too, is judged anew.

const std = @import("std");
const Allocator = std.mem.Allocator;
const url_mod = @import("../url.zig");
const host = @import("host.zig");
const policy = @import("policy.zig");
const Url = url_mod.Url;
const Header = host.Header;
const Answer = host.Answer;
const eql = std.ascii.eqlIgnoreCase;

pub const Hop = struct {
    url: []const u8,
    kind: host.Kind,
    method: []const u8,
    headers: []const Header,
    body: ?[]const u8,
    /// The page's own origin, which may be on this computer because the page is.
    own: bool,
};

pub const Raw = struct {
    status: u16 = 0,
    headers: []const Header = &.{},
    body: []const u8 = "",
    /// Why there is no answer; empty when there is one.
    failure: []const u8 = "",
};

/// How one request reaches the network. Redirects are answers like others here.
pub const Wire = struct {
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, a: Allocator, h: Hop) error{OutOfMemory}!Raw,
};

const max_redirects = 20;

fn failed(why: []const u8) Answer {
    return .{ .failure = why };
}

/// The answer to `r`, as the page at `page` may see it. Everything in it is from `a`.
pub fn answer(a: Allocator, w: Wire, page: *const Url, rules: policy.Rules, r: host.Request) error{OutOfMemory}!Answer {
    const method = normalized(r.method) orelse return failed("The method is not allowed");
    if (r.body) |b| {
        if (b.len > policy.limits.sent_bytes) return failed("The request's body is too large");
        if (std.mem.eql(u8, method, "GET") or std.mem.eql(u8, method, "HEAD")) return failed("A request with this method cannot have a body");
    }
    var headers: std.ArrayList(Header) = .empty;
    for (r.headers) |h| {
        if (!isToken(h.name) or !isValue(h.value)) return failed("A header is malformed");
        // The browser says itself who it is.
        if (isForbidden(h.name, h.value) or eql(h.name, "user-agent")) continue;
        if (r.mode == .no_cors and !isSafe(h)) continue;
        try headers.append(a, h);
    }
    if (r.mode == .no_cors and !isSimple(method)) return failed("The method needs CORS");

    var state: State = .{ .a = a, .w = w, .page = page, .origin = try page.originString(a), .r = r, .method = method, .headers = headers, .body = r.body };
    return state.run(rules);
}

const State = struct {
    a: Allocator,
    w: Wire,
    page: *const Url,
    /// What `Origin` says; `null` once a redirect has led from one foreign origin to another.
    origin: []const u8,
    r: host.Request,
    method: []const u8,
    headers: std.ArrayList(Header),
    body: ?[]const u8,
    /// An answer from another origin has been on the way, and must say that the page may read it.
    crossed: bool = false,

    fn run(s: *State, rules: policy.Rules) error{OutOfMemory}!Answer {
        const a = s.a;
        var u = parse(a, s.r.url, null) catch |e| return bad(e);
        var hops: usize = 0;
        while (true) : (hops += 1) {
            const own = u.sameOrigin(s.page);
            const ok = if (s.r.kind == .script) policy.mayLoadCode(rules, s.page, &u) else policy.mayFetch(rules, s.page, &u) != .refused;
            if (!ok) return failed("This address is not one the page may ask");
            if (!own) s.crossed = true;
            if (s.crossed and s.r.mode == .same_origin) return failed("The address is of another origin");
            const cors = s.crossed and s.r.mode == .cors;
            if (cors and (u.username.len > 0 or u.password.len > 0) and hops > 0) return failed("The redirect carries a name or password");

            const address = try u.requestString(a);
            if (cors) if (try s.preflight(address, own)) |why| return failed(why);
            var send: std.ArrayList(Header) = .empty;
            try send.appendSlice(a, s.headers.items);
            const reads = std.mem.eql(u8, s.method, "GET") or std.mem.eql(u8, s.method, "HEAD");
            if (cors or !reads) try send.append(a, .{ .name = "Origin", .value = if (s.crossed and s.r.mode == .no_cors) "null" else s.origin });
            const raw = try s.w.send(s.w.ctx, a, .{ .url = address, .kind = s.r.kind, .method = s.method, .headers = send.items, .body = s.body, .own = own });
            if (raw.failure.len > 0) return failed(if (s.crossed) "The request failed" else raw.failure);
            if (cors and !s.allowed(raw.headers)) return failed("The other origin does not let this page read the answer");

            const to = if (isRedirect(raw.status)) valueOf(raw.headers, "location") else null;
            if (to == null) return s.finish(&raw, &u, hops > 0);
            switch (s.r.redirect) {
                .@"error" => return failed("The address redirects"),
                // The page learns that there was a redirect, and nothing of where to.
                .manual => return .{ .kind = .opaque_redirect, .url = s.r.url },
                .follow => {},
            }
            if (hops >= max_redirects) return failed("There were too many redirects");
            var next = parse(a, to.?, &u) catch |e| return bad(e);
            if (!next.isHttp()) return failed("The redirect leads to another scheme");
            if (next.fragment == null) next.fragment = u.fragment;
            const post = std.mem.eql(u8, s.method, "POST");
            if ((raw.status == 301 or raw.status == 302) and post or raw.status == 303 and !reads) {
                s.method = "GET";
                s.body = null;
                s.drop(&.{ "content-encoding", "content-language", "content-location", "content-type" });
            }
            if (!next.sameOrigin(&u)) {
                s.drop(&.{"authorization"});
                // Data meant for one origin does not go on to the next.
                if (s.body != null) return failed("The redirect would send the request's body to another origin");
                if (!own) s.origin = "null";
            }
            u = next;
        }
    }

    fn drop(s: *State, names: []const []const u8) void {
        var n: usize = 0;
        for (s.headers.items) |h| {
            const gone = for (names) |x| {
                if (eql(x, h.name)) break true;
            } else false;
            if (gone) continue;
            s.headers.items[n] = h;
            n += 1;
        }
        s.headers.shrinkRetainingCapacity(n);
    }

    /// Ask before a request that a form could not have made. Null when it may be sent, else why not.
    fn preflight(s: *State, address: []const u8, own: bool) error{OutOfMemory}!?[]const u8 {
        const a = s.a;
        var unsafe: std.ArrayList([]const u8) = .empty;
        var safe_bytes: usize = 0;
        for (s.headers.items) |h| {
            if (isSafe(h)) safe_bytes += h.value.len else try unsafe.append(a, try std.ascii.allocLowerString(a, h.name));
        }
        if (safe_bytes > 1024) for (s.headers.items) |h| if (isSafe(h)) try unsafe.append(a, try std.ascii.allocLowerString(a, h.name));
        if (isSimple(s.method) and unsafe.items.len == 0) return null;
        std.mem.sort([]const u8, unsafe.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        var ask: std.ArrayList(Header) = .empty;
        try ask.append(a, .{ .name = "Origin", .value = s.origin });
        try ask.append(a, .{ .name = "Access-Control-Request-Method", .value = s.method });
        if (unsafe.items.len > 0) try ask.append(a, .{ .name = "Access-Control-Request-Headers", .value = try std.mem.join(a, ",", unsafe.items) });
        const raw = try s.w.send(s.w.ctx, a, .{ .url = address, .kind = s.r.kind, .method = "OPTIONS", .headers = ask.items, .body = null, .own = own });
        if (raw.failure.len > 0) return "The request failed";
        // A redirect is no permission.
        if (raw.status < 200 or raw.status > 299 or !s.allowed(raw.headers)) return "The other origin did not allow the request";
        if (!isSimple(s.method) and !lists(raw.headers, "access-control-allow-methods", s.method, false)) return "The other origin does not allow this method";
        for (unsafe.items) |n| if (!lists(raw.headers, "access-control-allow-headers", n, std.mem.eql(u8, n, "authorization"))) return "The other origin does not allow a header of this request";
        return null;
    }

    fn allowed(s: *const State, headers: []const Header) bool {
        var found: ?[]const u8 = null;
        for (headers) |h| if (eql(h.name, "access-control-allow-origin")) {
            // Two are one list, which names no origin.
            if (found != null) return false;
            found = std.mem.trim(u8, h.value, " \t");
        };
        const v = found orelse return false;
        return std.mem.eql(u8, v, "*") or std.mem.eql(u8, v, s.origin);
    }

    fn finish(s: *State, raw: *const Raw, u: *const Url, redirected: bool) error{OutOfMemory}!Answer {
        if (s.crossed and s.r.mode == .no_cors) return .{ .kind = .@"opaque" };
        var out: std.ArrayList(Header) = .empty;
        for (raw.headers) |h| {
            if (eql(h.name, "set-cookie") or eql(h.name, "set-cookie2")) continue;
            if (s.crossed) {
                const always = for ([_][]const u8{ "cache-control", "content-language", "content-length", "content-type", "expires", "last-modified", "pragma" }) |n| {
                    if (eql(n, h.name)) break true;
                } else false;
                if (!always and !lists(raw.headers, "access-control-expose-headers", h.name, false)) continue;
            }
            try out.append(s.a, .{ .name = try s.a.dupe(u8, h.name), .value = try s.a.dupe(u8, h.value) });
        }
        const empty = raw.status == 204 or raw.status == 205 or raw.status == 304 or std.mem.eql(u8, s.method, "HEAD");
        return .{
            .status = raw.status,
            .status_text = phrase(raw.status),
            .kind = if (s.crossed) .cors else .basic,
            .url = try u.toString(s.a),
            .redirected = redirected,
            .headers = out.items,
            .body = if (empty) "" else raw.body,
        };
    }
};

fn parse(a: Allocator, s: []const u8, base: ?*const Url) !Url {
    return url_mod.parse(a, s, base);
}

fn bad(e: anyerror) error{OutOfMemory}!Answer {
    return if (e == error.OutOfMemory) error.OutOfMemory else failed("The address is malformed");
}

fn phrase(status: u16) []const u8 {
    return @as(std.http.Status, @enumFromInt(@as(u10, @intCast(@min(status, 999))))).phrase() orelse "";
}

fn isRedirect(status: u16) bool {
    return status == 301 or status == 302 or status == 303 or status == 307 or status == 308;
}

fn valueOf(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |h| if (eql(h.name, name)) return h.value;
    return null;
}

/// Whether a list in an answer names `x`. `*` names everything but `Authorization`.
fn lists(headers: []const Header, name: []const u8, x: []const u8, literal: bool) bool {
    for (headers) |h| if (eql(h.name, name)) {
        var it = std.mem.splitScalar(u8, h.value, ',');
        while (it.next()) |part| {
            const p = std.mem.trim(u8, part, " \t");
            if (eql(p, x) or !literal and std.mem.eql(u8, p, "*")) return true;
        }
    };
    return false;
}

pub fn isToken(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    return s.len > 0;
}

pub fn isValue(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "\r\n\x00") == null;
}

/// The method as it is sent: the usual ones in capitals, others as written. Null: refused.
pub fn normalized(s: []const u8) ?[]const u8 {
    if (!isToken(s)) return null;
    for ([_][]const u8{ "CONNECT", "TRACE", "TRACK" }) |m| if (eql(m, s)) return null;
    for ([_][]const u8{ "DELETE", "GET", "HEAD", "OPTIONS", "POST", "PUT" }) |m| if (eql(m, s)) return m;
    return s;
}

pub fn isSimple(method: []const u8) bool {
    return std.mem.eql(u8, method, "GET") or std.mem.eql(u8, method, "HEAD") or std.mem.eql(u8, method, "POST");
}

/// Fetch §2.2.2, "forbidden request-header", and those the network code sets.
pub fn isForbidden(name: []const u8, value: []const u8) bool {
    for ([_][]const u8{
        "accept-charset", "accept-encoding", "access-control-request-headers", "access-control-request-method", "connection",        "content-length",
        "cookie",         "cookie2",         "date",                           "dnt",                           "expect",            "host",
        "keep-alive",     "origin",          "referer",                        "set-cookie",                    "te",                "trailer",
        "transfer-encoding", "upgrade",      "via",                            "access-control-request-private-network",
    }) |n| if (eql(n, name)) return true;
    if (std.ascii.startsWithIgnoreCase(name, "proxy-") or std.ascii.startsWithIgnoreCase(name, "sec-")) return true;
    for ([_][]const u8{ "x-http-method", "x-http-method-override", "x-method-override" }) |n| if (eql(n, name)) {
        // A comma inside quotes does not separate.
        var from: usize = 0;
        var quoted = false;
        var i: usize = 0;
        while (i <= value.len) : (i += 1) {
            if (i < value.len and value[i] == '"') quoted = !quoted;
            if (i < value.len and quoted and value[i] == '\\') i += 1;
            if (i < value.len and (quoted or value[i] != ',')) continue;
            const m = std.mem.trim(u8, value[from..@min(i, value.len)], " \t");
            for ([_][]const u8{ "CONNECT", "TRACE", "TRACK" }) |x| if (eql(m, x)) return true;
            from = i + 1;
        }
    };
    return false;
}

/// Fetch §2.2.2, "CORS-safelisted request-header".
pub fn isSafe(h: Header) bool {
    if (h.value.len > 128) return false;
    const unsafe = "\"():<>?@[\\]{}\x7f";
    if (eql(h.name, "accept") or eql(h.name, "content-type")) {
        for (h.value) |c| if (c < 0x20 and c != '\t' or std.mem.indexOfScalar(u8, unsafe, c) != null) return false;
        if (eql(h.name, "accept")) return true;
        const kind = std.mem.trim(u8, h.value[0 .. std.mem.indexOfScalar(u8, h.value, ';') orelse h.value.len], " \t");
        return eql(kind, "application/x-www-form-urlencoded") or eql(kind, "multipart/form-data") or eql(kind, "text/plain");
    }
    if (eql(h.name, "accept-language") or eql(h.name, "content-language")) {
        for (h.value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, " *,-.;=", c) == null) return false;
        return true;
    }
    return false;
}

// ---- tests ------------------------------------------------------------------------------------------

const testing = std.testing;

/// A network of answers written down beforehand, which keeps what it was asked.
const Fake = struct {
    const Reply = struct { url: []const u8, method: []const u8 = "", raw: Raw };
    replies: []const Reply,
    log: std.ArrayList(u8) = .empty,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),

    fn send(ctx: *anyopaque, _: Allocator, h: Hop) error{OutOfMemory}!Raw {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        const a = f.arena.allocator();
        try f.log.print(a, "{s} {s}", .{ h.method, h.url });
        for (h.headers) |x| try f.log.print(a, " {s}={s}", .{ x.name, x.value });
        if (h.body) |b| try f.log.print(a, " [{s}]", .{b});
        try f.log.append(a, '\n');
        for (f.replies) |r| if (std.mem.eql(u8, r.url, h.url) and (r.method.len == 0 or std.mem.eql(u8, r.method, h.method))) return r.raw;
        return .{ .failure = "nobody there" };
    }

    fn ask(f: *Fake, r: host.Request) !Answer {
        f.log = .empty;
        const page = try url_mod.parse(f.arena.allocator(), "http://localhost:5173/app/", null);
        return answer(f.arena.allocator(), .{ .ctx = f, .send = send }, &page, .{ .code_from_other_origins = false, .fetch_other_local_ports = false }, r);
    }
};

const star: Header = .{ .name = "Access-Control-Allow-Origin", .value = "*" };

test "headers a page may not set are left out, and malformed ones refuse the request" {
    var f: Fake = .{ .replies = &.{.{ .url = "http://localhost:5173/a", .raw = .{ .status = 200, .headers = &.{ .{ .name = "Set-Cookie", .value = "a=b" }, .{ .name = "X-Own", .value = "1" } }, .body = "hi" } }} };
    defer f.arena.deinit();
    const r = try f.ask(.{ .id = 1, .kind = .fetch, .url = "http://localhost:5173/a", .headers = &.{
        .{ .name = "Host", .value = "x" },              .{ .name = "cookie", .value = "a=b" },       .{ .name = "ORIGIN", .value = "http://bank" }, .{ .name = "Referer", .value = "x" },
        .{ .name = "Content-Length", .value = "9" },    .{ .name = "Connection", .value = "close" }, .{ .name = "Sec-Fetch-Mode", .value = "x" },   .{ .name = "Proxy-Authorization", .value = "x" },
        .{ .name = "Transfer-Encoding", .value = "x" }, .{ .name = "X-Fine", .value = "yes" },       .{ .name = "X-HTTP-Method-Override", .value = "GET, trace" },
    } });
    try testing.expectEqualStrings("GET http://localhost:5173/a X-Fine=yes\n", f.log.items);
    try testing.expectEqual(1, r.headers.len);
    try testing.expectEqualStrings("X-Own", r.headers[0].name);
    try testing.expectEqualStrings("hi", r.body);
    for ([_]Header{ .{ .name = "X", .value = "a\r\nHost: b" }, .{ .name = "X", .value = "a\nb" }, .{ .name = "X", .value = "a\x00" }, .{ .name = "X\r\nY", .value = "a" }, .{ .name = "", .value = "a" }, .{ .name = "X Y", .value = "a" }, .{ .name = "X:", .value = "a" } }) |h| {
        try testing.expect((try f.ask(.{ .id = 1, .kind = .fetch, .url = "http://localhost:5173/a", .headers = &.{h} })).failure.len > 0);
        try testing.expectEqualStrings("", f.log.items);
    }
}

test "methods that are refused, and the limit on what is sent" {
    var f: Fake = .{ .replies = &.{.{ .url = "http://localhost:5173/", .raw = .{ .status = 200 } }} };
    defer f.arena.deinit();
    for ([_][]const u8{ "CONNECT", "trace", "Track", "GET /x", "", "A\nB" }) |m| {
        try testing.expect((try f.ask(.{ .id = 1, .kind = .fetch, .url = "http://localhost:5173/", .method = m })).failure.len > 0);
        try testing.expectEqualStrings("", f.log.items);
    }
    _ = try f.ask(.{ .id = 1, .kind = .fetch, .url = "http://localhost:5173/", .method = "delete" });
    try testing.expectEqualStrings("DELETE http://localhost:5173/ Origin=http://localhost:5173\n", f.log.items);
    const large = try testing.allocator.alloc(u8, policy.limits.sent_bytes + 1);
    defer testing.allocator.free(large);
    @memset(large, 'x');
    try testing.expect((try f.ask(.{ .id = 1, .kind = .fetch, .url = "http://localhost:5173/", .method = "POST", .body = large })).failure.len > 0);
    try testing.expectEqualStrings("", f.log.items);
    try testing.expectEqual(200, (try f.ask(.{ .id = 1, .kind = .fetch, .url = "http://localhost:5173/", .method = "POST", .body = large[1..] })).status);
}

test "redirects: the method, the body, credentials, and every hop judged anew" {
    const to = struct {
        fn f(comptime status: u16, comptime where: []const u8) Raw {
            return .{ .status = status, .headers = &.{ star, .{ .name = "Location", .value = where } } };
        }
    }.f;
    var f: Fake = .{ .replies = &.{
        .{ .url = "http://localhost:5173/301", .raw = to(301, "/end") },
        .{ .url = "http://localhost:5173/303", .raw = to(303, "/end") },
        .{ .url = "http://localhost:5173/307", .raw = to(307, "/end") },
        .{ .url = "http://localhost:5173/out", .raw = to(307, "https://a.example/x") },
        .{ .url = "http://localhost:5173/router", .raw = to(302, "http://192.168.0.1/") },
        .{ .url = "http://localhost:5173/port", .raw = to(302, "http://localhost:9000/") },
        .{ .url = "http://localhost:5173/file", .raw = to(302, "file:///etc/passwd") },
        .{ .url = "http://localhost:5173/loop", .raw = to(302, "/loop") },
        .{ .url = "http://localhost:5173/end", .raw = .{ .status = 200, .body = "end" } },
        .{ .url = "https://a.example/x", .method = "OPTIONS", .raw = .{ .status = 204, .headers = &.{ star, .{ .name = "Access-Control-Allow-Headers", .value = "x-a, authorization" } } } },
        .{ .url = "https://a.example/x", .raw = to(302, "https://b.example/y") },
        .{ .url = "https://b.example/y", .raw = .{ .status = 200, .headers = &.{.{ .name = "Access-Control-Allow-Origin", .value = "http://localhost:5173" }}, .body = "secret" } },
        .{ .url = "https://a.example/back", .raw = to(302, "http://localhost:5173/end") },
    } };
    defer f.arena.deinit();
    const own = "http://localhost:5173";
    inline for (.{ "301", "303" }) |p| {
        const r = try f.ask(.{ .id = 1, .kind = .fetch, .url = own ++ "/" ++ p, .method = "POST", .body = "data", .headers = &.{ .{ .name = "Content-Type", .value = "text/plain" }, .{ .name = "X-A", .value = "1" } } });
        try testing.expectEqualStrings("POST " ++ own ++ "/" ++ p ++ " Content-Type=text/plain X-A=1 Origin=" ++ own ++ " [data]\nGET " ++ own ++ "/end X-A=1\n", f.log.items);
        try testing.expect(r.redirected and std.mem.eql(u8, r.url, own ++ "/end"));
    }
    _ = try f.ask(.{ .id = 1, .kind = .fetch, .url = own ++ "/307", .method = "POST", .body = "data" });
    try testing.expectEqualStrings("POST " ++ own ++ "/307 Origin=" ++ own ++ " [data]\nPOST " ++ own ++ "/end Origin=" ++ own ++ " [data]\n", f.log.items);
    // A body does not cross, and neither does Authorization. After two foreign origins the page's
    // name is `null`, so a permission for the page by name no longer covers it.
    try testing.expect((try f.ask(.{ .id = 1, .kind = .fetch, .url = own ++ "/out", .method = "POST", .body = "data" })).failure.len > 0);
    try testing.expectEqualStrings("POST " ++ own ++ "/out Origin=" ++ own ++ " [data]\n", f.log.items);
    const r = try f.ask(.{ .id = 1, .kind = .fetch, .url = own ++ "/out", .headers = &.{.{ .name = "Authorization", .value = "me" }} });
    try testing.expectEqualStrings("GET " ++ own ++ "/out Authorization=me\nGET https://a.example/x Origin=" ++ own ++ "\nGET https://b.example/y Origin=null\n", f.log.items);
    try testing.expect(r.failure.len > 0 and r.body.len == 0 and r.status == 0);
    // Addresses the page may not ask itself are not reached by a detour.
    for ([_][]const u8{ "/router", "/port", "/file" }) |p| {
        const x = try f.ask(.{ .id = 1, .kind = .fetch, .url = try std.mem.concat(f.arena.allocator(), u8, &.{ own, p }) });
        try testing.expect(x.failure.len > 0 and x.status == 0);
        try testing.expectEqual(1, std.mem.count(u8, f.log.items, "\n"));
    }
    try testing.expect((try f.ask(.{ .id = 1, .kind = .fetch, .url = own ++ "/loop" })).failure.len > 0);
    try testing.expectEqual(max_redirects + 1, std.mem.count(u8, f.log.items, "\n"));
    // Back home by way of a foreign origin, the answer is still one that needs a permission.
    try testing.expect((try f.ask(.{ .id = 1, .kind = .fetch, .url = "https://a.example/back" })).failure.len > 0);
    try testing.expect((try f.ask(.{ .id = 1, .kind = .fetch, .url = own ++ "/301", .redirect = .@"error" })).failure.len > 0);
    const m = try f.ask(.{ .id = 1, .kind = .fetch, .url = own ++ "/301", .redirect = .manual });
    try testing.expect(m.kind == .opaque_redirect and m.status == 0 and m.headers.len == 0);
}

test "other origins: a preflight for what a form could not send, and its answer counts" {
    const url = "https://api.example/x";
    const T = struct {
        fn ask(pre: Raw, r_in: host.Request, want: []const u8) !Answer {
            var f: Fake = .{ .replies = &.{ .{ .url = url, .method = "OPTIONS", .raw = pre }, .{ .url = url, .raw = .{ .status = 200, .headers = &.{star}, .body = "x" } } } };
            defer f.arena.deinit();
            var r = r_in;
            r.url = url;
            const x = try f.ask(r);
            try testing.expectEqualStrings(want, f.log.items);
            return .{ .status = x.status, .failure = if (x.failure.len > 0) "failed" else "" };
        }
    };
    const o = " Origin=http://localhost:5173";
    const none: Raw = .{ .status = 404 };
    const base: host.Request = .{ .id = 1, .kind = .fetch, .url = url };
    // What a form could send goes out as it is.
    try testing.expectEqual(200, (try T.ask(none, base, "GET " ++ url ++ o ++ "\n")).status);
    var r = base;
    r.method = "POST";
    r.body = "a=b";
    r.headers = &.{.{ .name = "Content-Type", .value = "text/plain;charset=UTF-8" }};
    try testing.expectEqual(200, (try T.ask(none, r, "POST " ++ url ++ " Content-Type=text/plain;charset=UTF-8" ++ o ++ " [a=b]\n")).status);
    // JSON could not.
    r.headers = &.{ .{ .name = "X-B", .value = "1" }, .{ .name = "Content-Type", .value = "application/json" } };
    const asked = "OPTIONS " ++ url ++ o ++ " Access-Control-Request-Method=POST Access-Control-Request-Headers=content-type,x-b\n";
    const sent = "POST " ++ url ++ " X-B=1 Content-Type=application/json" ++ o ++ " [a=b]\n";
    const yes: Header = .{ .name = "access-control-allow-headers", .value = "X-B, Content-Type" };
    try testing.expectEqual(200, (try T.ask(.{ .status = 204, .headers = &.{ star, yes } }, r, asked ++ sent)).status);
    try testing.expectEqual(200, (try T.ask(.{ .status = 200, .headers = &.{ star, .{ .name = "Access-Control-Allow-Headers", .value = "*" } } }, r, asked ++ sent)).status);
    for ([_]Raw{
        none,                                                                                           .{ .failure = "x" },
        .{ .status = 204, .headers = &.{star} },                                                        .{ .status = 204, .headers = &.{yes} },
        .{ .status = 302, .headers = &.{ star, yes, .{ .name = "Location", .value = "/" } } },          .{ .status = 500, .headers = &.{ star, yes } },
        .{ .status = 204, .headers = &.{ star, .{ .name = "Access-Control-Allow-Headers", .value = "x-b" } } },
        .{ .status = 204, .headers = &.{ .{ .name = "Access-Control-Allow-Origin", .value = "http://localhost:5174" }, yes } },
        .{ .status = 204, .headers = &.{ star, star, yes } },
    }) |p| try testing.expectEqualStrings("failed", (try T.ask(p, r, asked)).failure);
    // Methods, and Authorization, which `*` does not cover.
    var d = base;
    d.method = "PUT";
    const put = "OPTIONS " ++ url ++ o ++ " Access-Control-Request-Method=PUT\n";
    try testing.expectEqualStrings("failed", (try T.ask(.{ .status = 204, .headers = &.{star} }, d, put)).failure);
    try testing.expectEqual(200, (try T.ask(.{ .status = 204, .headers = &.{ star, .{ .name = "Access-Control-Allow-Methods", .value = "GET, PUT" } } }, d, put ++ "PUT " ++ url ++ o ++ "\n")).status);
    var x = base;
    x.headers = &.{.{ .name = "Authorization", .value = "me" }};
    try testing.expectEqualStrings("failed", (try T.ask(.{ .status = 204, .headers = &.{ star, .{ .name = "Access-Control-Allow-Headers", .value = "*" } } }, x, "OPTIONS " ++ url ++ o ++ " Access-Control-Request-Method=GET Access-Control-Request-Headers=authorization\n")).failure);
}

test "what a page sees of another origin's answer" {
    const given = [_]Header{ .{ .name = "Content-Type", .value = "text/plain" }, .{ .name = "X-Secret", .value = "1" }, .{ .name = "X-Shown", .value = "2" }, .{ .name = "Set-Cookie", .value = "3" } };
    var f: Fake = .{ .replies = &.{
        .{ .url = "https://open.example/", .raw = .{ .status = 201, .headers = &(given ++ [_]Header{ star, .{ .name = "Access-Control-Expose-Headers", .value = "x-shown, set-cookie" } }), .body = "body" } },
        .{ .url = "https://closed.example/", .raw = .{ .status = 201, .headers = &given, .body = "body" } },
    } };
    defer f.arena.deinit();
    const r = try f.ask(.{ .id = 1, .kind = .fetch, .url = "https://open.example/" });
    try testing.expect(r.kind == .cors and r.status == 201 and std.mem.eql(u8, r.body, "body"));
    try testing.expectEqual(2, r.headers.len);
    try testing.expectEqualStrings("X-Shown", r.headers[1].name);
    for ([_][]const u8{ "https://closed.example/", "https://gone.example/" }) |u| {
        const x = try f.ask(.{ .id = 1, .kind = .fetch, .url = u });
        try testing.expect(x.failure.len > 0 and x.status == 0 and x.headers.len == 0 and x.body.len == 0 and x.url.len == 0);
    }
    const o = try f.ask(.{ .id = 1, .kind = .fetch, .url = "https://closed.example/", .mode = .no_cors, .headers = &.{.{ .name = "X-A", .value = "1" }} });
    try testing.expect(o.kind == .@"opaque" and o.status == 0 and o.headers.len == 0 and o.body.len == 0 and o.url.len == 0);
    try testing.expectEqualStrings("GET https://closed.example/\n", f.log.items);
    try testing.expect((try f.ask(.{ .id = 1, .kind = .fetch, .url = "https://closed.example/", .mode = .no_cors, .method = "PUT" })).failure.len > 0);
    try testing.expect((try f.ask(.{ .id = 1, .kind = .fetch, .url = "https://open.example/", .mode = .same_origin })).failure.len > 0);
    // Code comes from the page's own origin alone.
    try testing.expect((try f.ask(.{ .id = 1, .kind = .script, .url = "https://open.example/" })).failure.len > 0);
    try testing.expectEqualStrings("", f.log.items);
}
