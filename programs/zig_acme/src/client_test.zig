//! The client against a server written for the tests, which checks what it is sent as a real
//! one would and misbehaves on request. (The real server is Pebble: tools/pebble.py.)

const std = @import("std");
const acme = @import("zig_acme");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const url64 = std.base64.url_safe_no_pad;
const Value = std.json.Value;

const chain_text = @embedFile("chain.txt");
const base = "https://ca.example";
const token = "evaGxfADs6pSRb2LAv9IZf17Dt3juxGJ-PCt92wr-oA";

const Fault = enum {
    none,
    bad_nonce_once,
    bad_nonce_always,
    drop_once,
    drop_finalize,
    drop_always,
    nonce_missing,
    nonce_malformed,
    rate_limited,
    rate_limited_bare,
    terms_unagreed,
    account_revoked,
    challenge_fails,
    no_challenge,
    token_path,
    token_long,
    foreign_name,
    extra_authorizations,
    never_validates,
    never_issues,
    order_invalid,
    http_order_url,
    http_finalize,
    no_location,
    html_certificate,
    wrong_key,
    replaces_refused,
    huge_body,
    padded,
    slow,
    not_json,
};

const Server = struct {
    a: Allocator,
    fault: Fault = .none,
    /// Signs the certificate: the fixed chain is for the RFC 9500 key, so the client is given
    /// randomness that makes this key where it asks for one.
    nonce: u64 = 0,
    issued_nonce: ?u64 = null,
    account: bool = false,
    account_key: ?acme.jws.Ecdsa.PublicKey = null,
    presented: bool = false,
    challenged: bool = false,
    authorized: bool = false,
    polls: usize = 0,
    finalized: bool = false,
    dropped: bool = false,
    requests: usize = 0,
    posts: usize = 0,
    waited_ms: u64 = 0,
    sent_s: i64 = 0,
    received: usize = 0,
    retry_after: ?u64 = null,
    saw_replaces: ?[]const u8 = null,
    names: []const []const u8 = &.{},
    solver_calls: [2]usize = .{ 0, 0 },

    fn env(s: *Server) acme.Env {
        return .{ .ctx = s, .sendFn = send, .nowFn = now, .waitFn = wait, .entropy = .{ .ctx = s, .fillFn = fill } };
    }
    fn solver(s: *Server) acme.Solver {
        return .{ .ctx = s, .type = .@"http-01", .presentFn = present, .removeFn = remove };
    }
    fn now(ctx: ?*anyopaque) i64 {
        const s: *Server = @ptrCast(@alignCast(ctx.?));
        return 1_798_200_000 + s.sent_s;
    }
    fn wait(ctx: ?*anyopaque, ms: u64) error{Canceled}!void {
        const s: *Server = @ptrCast(@alignCast(ctx.?));
        s.waited_ms += ms;
    }
    fn fill(_: ?*anyopaque, out: []u8) void {
        @memset(out, 0x5a);
    }
    fn present(ctx: ?*anyopaque, ch: acme.Challenge) error{PresentFailed}!void {
        const s: *Server = @ptrCast(@alignCast(ctx.?));
        s.solver_calls[0] += 1;
        const want = std.mem.concat(s.a, u8, &.{ token, ".", &acme.jws.thumbprint(s.account_key.?) }) catch return error.PresentFailed;
        if (!std.mem.eql(u8, ch.key_authorization, want) or !std.mem.eql(u8, ch.token, token)) return error.PresentFailed;
        s.presented = true;
    }
    fn remove(ctx: ?*anyopaque, _: acme.Challenge) void {
        const s: *Server = @ptrCast(@alignCast(ctx.?));
        s.solver_calls[1] += 1;
        s.presented = false;
    }

    fn send(ctx: ?*anyopaque, arena: Allocator, r: acme.Request) acme.TransportError!acme.Response {
        const s: *Server = @ptrCast(@alignCast(ctx.?));
        s.requests += 1;
        var res = s.answer(arena, r) catch |e| switch (e) {
            error.ConnectionFailed => return error.ConnectionFailed,
            error.OutOfMemory => return error.OutOfMemory,
            else => std.debug.panic("the client sent something wrong to {s}: {s}", .{ r.url, @errorName(e) }),
        };
        if (s.fault == .slow) s.sent_s += 59;
        if (s.fault == .padded) {
            const body = try arena.alloc(u8, 200_000);
            @memset(body, ' ');
            @memcpy(body[0..res.body.len], res.body);
            res.body = body;
        }
        s.received += res.body.len;
        if (s.fault == .nonce_missing) return res;
        s.nonce += 1;
        s.issued_nonce = s.nonce;
        res.replay_nonce = if (s.fault == .nonce_malformed) "not base64url!" else try std.fmt.allocPrint(arena, "nonce{d}", .{s.nonce});
        return res;
    }

    fn problem(a: Allocator, status: u16, kind: []const u8) !acme.Response {
        return .{
            .status = status,
            .content_type = "application/problem+json; charset=utf-8",
            .body = try acme.jws.json(a, .{ .type = try std.mem.concat(a, u8, &.{ "urn:ietf:params:acme:error:", kind }), .detail = "because", .status = status }),
        };
    }

    /// RFC 8555 section 6.2 to 6.4, as a server checks them.
    fn open(s: *Server, a: Allocator, r: acme.Request) !struct { header: std.json.ObjectMap, payload: []const u8 } {
        const outer = try std.json.parseFromSliceLeaky(struct { protected: []const u8, payload: []const u8, signature: []const u8 }, a, r.body, .{});
        const header = (try std.json.parseFromSliceLeaky(Value, a, try unbase64(a, outer.protected), .{})).object;
        try testing.expectEqualStrings("ES256", header.get("alg").?.string);
        try testing.expectEqualStrings(r.url, header.get("url").?.string);
        try testing.expect((header.get("jwk") == null) != (header.get("kid") == null));
        if (header.get("jwk")) |j| {
            try testing.expect(std.mem.endsWith(u8, r.url, "/new-account"));
            try testing.expectEqualStrings("EC", j.object.get("kty").?.string);
            try testing.expectEqualStrings("P-256", j.object.get("crv").?.string);
            s.account_key = try keyOf(a, j.object);
        } else try testing.expectEqualStrings(base ++ "/acct/1", header.get("kid").?.string);
        const sig = try unbase64(a, outer.signature);
        try testing.expectEqual(64, sig.len);
        try acme.jws.Ecdsa.Signature.fromBytes(sig[0..64].*).verify(try std.mem.concat(a, u8, &.{ outer.protected, ".", outer.payload }), s.account_key.?);
        return .{ .header = header, .payload = try unbase64(a, outer.payload) };
    }

    fn keyOf(a: Allocator, j: std.json.ObjectMap) !acme.jws.Ecdsa.PublicKey {
        return .fromSec1(try std.mem.concat(a, u8, &.{ "\x04", try unbase64(a, j.get("x").?.string), try unbase64(a, j.get("y").?.string) }));
    }

    fn answer(s: *Server, a: Allocator, r: acme.Request) !acme.Response {
        const path = r.url[base.len..];
        if (r.method == .GET) {
            try testing.expectEqualStrings("/dir", path);
            if (s.fault == .not_json) return .{ .status = 200, .body = "<html>" };
            if (s.fault == .huge_body) return .{ .status = 200, .body = try a.alloc(u8, r.max_body + 1) };
            return .{ .status = 200, .body =
            \\{"newNonce":"https://ca.example/nonce","newAccount":"https://ca.example/new-account","newOrder":"https://ca.example/new-order",
            \\"renewalInfo":"https://ca.example/ri","keyChange":"https://ca.example/kc","x":{"y":[1,2,{}]},"meta":{"termsOfService":"https://ca.example/tos"}}
            };
        }
        if (r.method == .HEAD) {
            try testing.expectEqualStrings("/nonce", path);
            return .{ .status = 200 };
        }
        s.posts += 1;
        const m = try s.open(a, r);
        const used = m.header.get("nonce").?.string;
        const want = try std.fmt.allocPrint(a, "nonce{d}", .{s.issued_nonce orelse return error.NoNonceIssued});
        s.issued_nonce = null;
        try testing.expectEqualStrings(want, used);

        switch (s.fault) {
            .bad_nonce_once => if (s.posts == 3) return problem(a, 400, "badNonce"),
            .bad_nonce_always => return problem(a, 400, "badNonce"),
            .drop_always => return error.ConnectionFailed,
            .drop_once => if (s.posts == 3) return error.ConnectionFailed,
            else => {},
        }
        if (std.mem.eql(u8, path, "/new-account")) return s.newAccount(a, m.payload);
        if (std.mem.eql(u8, path, "/new-order")) return s.newOrder(a, m.payload);
        if (std.mem.eql(u8, path, "/authz/1")) return s.authz(a, m.payload);
        if (std.mem.eql(u8, path, "/chall/1")) {
            try testing.expectEqualStrings("{}", m.payload);
            try testing.expect(s.presented);
            s.challenged = true;
            return .{ .status = 200, .body = "{}" };
        }
        if (std.mem.eql(u8, path, "/order/1")) {
            try testing.expectEqualStrings("", m.payload);
            return s.order(a, 200);
        }
        if (std.mem.eql(u8, path, "/order/1/finalize")) return s.finalize(a, m.payload);
        if (std.mem.eql(u8, path, "/cert/1")) {
            try testing.expectEqualStrings("", m.payload);
            return .{ .status = 200, .body = chain_text, .content_type = if (s.fault == .html_certificate) "text/html" else "application/pem-certificate-chain" };
        }
        return error.UnknownUrl;
    }

    fn newAccount(s: *Server, a: Allocator, payload: []const u8) !acme.Response {
        const p = (try std.json.parseFromSliceLeaky(Value, a, payload, .{})).object;
        if (!s.account) {
            if (p.get("onlyReturnExisting")) |v| if (v.bool) return problem(a, 400, "accountDoesNotExist");
            if (p.get("termsOfServiceAgreed") == null) return error.TermsNotAgreedByClient;
            try testing.expectEqualStrings("mailto:a@example.com", p.get("contact").?.array.items[0].string);
            s.account = true;
        }
        return .{
            .status = 201,
            .location = if (s.fault == .no_location) null else base ++ "/acct/1",
            .body = if (s.fault == .account_revoked) "{\"status\":\"revoked\"}" else "{\"status\":\"valid\",\"orders\":\"x\"}",
        };
    }

    fn newOrder(s: *Server, a: Allocator, payload: []const u8) !acme.Response {
        if (s.fault == .rate_limited) {
            // The type decides, not the status, of which RFC 8555 says nothing.
            var r = try problem(a, 403, "rateLimited");
            r.retry_after = 7200;
            return r;
        }
        if (s.fault == .rate_limited_bare) return .{ .status = 503, .body = "busy", .retry_after = 5 };
        const p = try std.json.parseFromSliceLeaky(struct { identifiers: []const acme.client.Identifier, replaces: ?[]const u8 = null }, a, payload, .{});
        try testing.expectEqual(s.names.len, p.identifiers.len);
        for (s.names, p.identifiers) |n, i| {
            try testing.expectEqualStrings("dns", i.type);
            try testing.expectEqualStrings(n, i.value);
        }
        if (p.replaces != null and s.fault == .replaces_refused) return problem(a, 409, "alreadyReplaced");
        s.saw_replaces = p.replaces;
        var r = try s.order(a, 201);
        r.location = if (s.fault == .http_order_url) "http://ca.example/order/1" else base ++ "/order/1";
        return r;
    }

    fn order(s: *Server, a: Allocator, status: u16) !acme.Response {
        const state: []const u8 = if (s.fault == .order_invalid and s.authorized) "invalid" else if (s.finalized)
            (if (s.fault == .never_issues) "processing" else blk: {
                s.polls += 1;
                break :blk if (s.polls > 2) "valid" else "processing";
            })
        else if (s.authorized) "ready" else "pending";
        const one: []const []const u8 = &.{base ++ "/authz/1"};
        const three: []const []const u8 = &.{ base ++ "/authz/1", base ++ "/authz/1", base ++ "/authz/1" };
        return .{ .status = status, .retry_after = s.retry_after, .body = try acme.jws.json(a, .{
            .status = state,
            .authorizations = if (s.fault == .extra_authorizations) three else one,
            .finalize = if (s.fault == .http_finalize) "http://ca.example/order/1/finalize" else base ++ "/order/1/finalize",
            .certificate = @as(?[]const u8, if (std.mem.eql(u8, state, "valid")) base ++ "/cert/1" else null),
            .identifiers = &[_]acme.client.Identifier{.{ .type = "dns", .value = "example.com" }},
        }) };
    }

    fn authz(s: *Server, a: Allocator, payload: []const u8) !acme.Response {
        try testing.expectEqualStrings("", payload);
        if (s.challenged and s.fault != .never_validates and s.fault != .padded and s.fault != .slow) {
            s.polls += 1;
            if (s.polls > 2) {
                s.polls = 0;
                s.authorized = true;
            }
        }
        const failed = s.authorized and s.fault == .challenge_fails;
        const Ch = struct { type: []const u8, url: []const u8 = base ++ "/chall/1", token: ?[]const u8 = null, @"error": ?acme.Problem = null };
        const http: Ch = .{
            .type = "http-01",
            .token = switch (s.fault) {
                .token_path => "../../../../etc/passwd",
                .token_long => &@as([257]u8, @splat('a')),
                else => token,
            },
            .@"error" = if (failed) .{ .type = "urn:ietf:params:acme:error:unauthorized", .detail = "wrong answer" } else null,
        };
        const dns: Ch = .{ .type = "dns-01", .url = base ++ "/chall/wrong", .token = "x" };
        const odd: Ch = .{ .type = "device-attest-01", .url = base ++ "/chall/wrong" };
        return .{ .status = 200, .body = try acme.jws.json(a, .{
            .status = if (failed) "invalid" else if (s.authorized) "valid" else "pending",
            .identifier = acme.client.Identifier{ .type = "dns", .value = if (s.fault == .foreign_name) "victim.example" else "example.com" },
            .challenges = if (s.fault == .no_challenge) &[_]Ch{ dns, odd } else &[_]Ch{ dns, odd, http },
        }) };
    }

    fn finalize(s: *Server, a: Allocator, payload: []const u8) !acme.Response {
        if (s.finalized) return problem(a, 403, "orderNotReady");
        try testing.expect(s.authorized);
        const p = try std.json.parseFromSliceLeaky(struct { csr: []const u8 }, a, payload, .{});
        const csr = try unbase64(a, p.csr);
        try testing.expectEqual(0x30, csr[0]);
        s.finalized = true;
        s.polls = 0;
        if (s.fault == .drop_finalize) return error.ConnectionFailed;
        return s.order(a, 200);
    }
};

fn unbase64(a: Allocator, s: []const u8) ![]u8 {
    const out = try a.alloc(u8, try url64.Decoder.calcSizeForSlice(s));
    try url64.Decoder.decode(out, s);
    return out;
}

const names = [_][]const u8{"example.com"};

const Run = struct {
    arena: std.heap.ArenaAllocator,
    server: Server,
    client: acme.Client,
    key: acme.KeyPair,

    fn init(r: *Run, fault: Fault) !void {
        r.arena = .init(testing.allocator);
        r.server = .{ .a = r.arena.allocator(), .fault = fault, .names = &names };
        r.key = try .generateDeterministic(@splat(7));
        r.client = .init(r.arena.allocator(), r.server.env(), &r.key, .{
            .directory_url = base ++ "/dir",
            .contact = &.{"mailto:a@example.com"},
            .terms_agreed = fault != .terms_unagreed,
        });
    }
    fn deinit(r: *Run) void {
        r.arena.deinit();
    }
    fn issue(r: *Run, replaces: ?[]const u8) acme.Error!acme.Issued {
        return r.client.issue(&names, r.server.solver(), replaces);
    }
};

/// The certificate at hand is for another key than the client makes, so a run that did
/// everything right ends with exactly this error, and with the download done.
const all_done = error.KeyMismatch;

fn expectIssue(fault: Fault, want: anyerror) !void {
    var r: Run = undefined;
    try r.init(fault);
    defer r.deinit();
    try testing.expectError(want, r.issue(null));
    // Whatever happened, no challenge answer stays behind.
    try testing.expectEqual(r.server.solver_calls[0], r.server.solver_calls[1]);
}

test "an order from start to end" {
    var r: Run = undefined;
    try r.init(.none);
    defer r.deinit();
    try testing.expectError(all_done, r.issue("old.cert"));
    try testing.expectEqualStrings("old.cert", r.server.saw_replaces.?);
    try testing.expect(r.server.finalized and r.server.solver_calls[0] == 1 and !r.server.presented);
    // The directory brought the first nonce, and every answer the next.
    try testing.expectEqual(r.server.posts + 1, r.server.requests);
}

test "a nonce refused, a connection lost" {
    try expectIssue(.bad_nonce_once, all_done);
    try expectIssue(.drop_once, all_done);
    try expectIssue(.drop_finalize, all_done);
    try expectIssue(.bad_nonce_always, error.BadNonce);
    try expectIssue(.drop_always, error.ConnectionFailed);
    var r: Run = undefined;
    try r.init(.bad_nonce_always);
    defer r.deinit();
    try testing.expectError(error.BadNonce, r.issue(null));
    try testing.expectEqual(acme.limits.max_resends + 1, r.server.posts);
}

test "answers a server must not give" {
    try expectIssue(.nonce_missing, error.BadResponse);
    try expectIssue(.nonce_malformed, error.BadResponse);
    try expectIssue(.no_location, error.BadResponse);
    try expectIssue(.http_order_url, error.BadUrl);
    try expectIssue(.http_finalize, error.BadUrl);
    try expectIssue(.token_path, error.BadResponse);
    try expectIssue(.token_long, error.BadResponse);
    try expectIssue(.foreign_name, error.BadResponse);
    try expectIssue(.extra_authorizations, error.BadResponse);
    try expectIssue(.html_certificate, error.BadResponse);
    try expectIssue(.huge_body, error.ResponseTooLarge);
    try expectIssue(.not_json, error.BadResponse);
}

test "refusals" {
    try expectIssue(.terms_unagreed, error.TermsNotAgreed);
    try expectIssue(.account_revoked, error.Refused);
    try expectIssue(.no_challenge, error.NoUsableChallenge);
    try expectIssue(.order_invalid, error.Refused);
    var r: Run = undefined;
    try r.init(.challenge_fails);
    defer r.deinit();
    try testing.expectError(error.ChallengeFailed, r.issue(null));
    try testing.expectEqualStrings("wrong answer", r.client.problem.?.detail);
    try testing.expectEqualStrings("example.com", r.client.failed_name.?);
}

test "limits are not run into twice" {
    var r: Run = undefined;
    try r.init(.rate_limited);
    defer r.deinit();
    try testing.expectError(error.RateLimited, r.issue("old.cert"));
    try testing.expectEqual(7200, r.client.retry_after.?);
    try testing.expectEqual(3, r.server.posts); // two for the account, one order
    var bare: Run = undefined;
    try bare.init(.rate_limited_bare);
    defer bare.deinit();
    try testing.expectError(error.RateLimited, bare.issue(null));
    try testing.expectEqual(5, bare.client.retry_after.?);
}

test "a predecessor the server does not accept" {
    var r: Run = undefined;
    try r.init(.replaces_refused);
    defer r.deinit();
    try testing.expectError(all_done, r.issue("old.cert"));
    try testing.expectEqual(null, r.server.saw_replaces);
}

test "waiting ends" {
    for ([_]Fault{ .never_validates, .never_issues }) |fault| {
        for ([_]?u64{ null, 0, 10, 1 << 60 }) |retry_after| {
            var r: Run = undefined;
            try r.init(fault);
            defer r.deinit();
            r.server.retry_after = retry_after;
            try testing.expectError(error.TimedOut, r.issue(null));
            try testing.expect(r.server.waited_ms > 200_000 and r.server.waited_ms < 400_000);
            try testing.expect(r.server.requests < 400);
        }
    }
}

test "a slow server and one that says much" {
    var slow: Run = undefined;
    try slow.init(.slow);
    defer slow.deinit();
    slow.client.options.max_total_s = 600;
    try testing.expectError(error.TimedOut, slow.issue(null));
    try testing.expect(slow.server.sent_s > 600 and slow.server.sent_s < 600 + 2 * 59);

    var much: Run = undefined;
    try much.init(.padded);
    defer much.deinit();
    much.server.retry_after = 1;
    much.client.options.max_wait_ms = 1 << 40;
    try testing.expectError(error.ResponseTooLarge, much.issue(null));
    try testing.expect(much.server.received > 8 << 20 and much.server.received < 9 << 20);
}

test "names are checked before anything is sent" {
    var r: Run = undefined;
    try r.init(.none);
    defer r.deinit();
    const s = r.server.solver();
    try testing.expectError(error.NoNames, r.client.issue(&.{}, s, null));
    try testing.expectError(error.WildcardUnsupported, r.client.issue(&.{"*.example.com"}, s, null));
    try testing.expectError(error.BadName, r.client.issue(&.{"a\".b"}, s, null));
    try testing.expectError(error.TooManyNames, r.client.issue(&@as([101][]const u8, @splat("a.b")), s, null));
    try testing.expectEqual(0, r.server.requests);
}

/// Answers every request with the next piece of its input.
const Script = struct {
    bytes: []const u8,
    kinds: u8,

    fn send(ctx: ?*anyopaque, arena: Allocator, r: acme.Request) acme.TransportError!acme.Response {
        const s: *Script = @ptrCast(@alignCast(ctx.?));
        if (s.bytes.len == 0) return error.TlsFailed;
        const n = @min(s.bytes.len, @as(usize, s.bytes[0]) * 8 + 1);
        defer s.bytes = s.bytes[n..];
        const body = try arena.dupe(u8, s.bytes[@min(1, n)..n]);
        _ = r;
        return .{
            .status = if (s.kinds & 1 != 0) 200 else 400,
            .body = body,
            .replay_nonce = "abc",
            .location = if (body.len > 40) body[0..40] else base ++ "/x",
            .content_type = if (s.kinds & 2 != 0) "application/problem+json" else "application/pem-certificate-chain",
        };
    }
};

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const n = smith.slice(&buf);
    try runScript(buf[0..n]);
}

fn runScript(bytes: []const u8) !void {
    if (bytes.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: Server = .{ .a = arena.allocator() };
    var script: Script = .{ .bytes = bytes[1..], .kinds = bytes[0] };
    const key: acme.KeyPair = try .generateDeterministic(@splat(7));
    var env = server.env();
    env.ctx = &script;
    env.sendFn = Script.send;
    env.waitFn = noWait;
    var c: acme.Client = .init(arena.allocator(), env, &key, .{ .directory_url = base ++ "/dir", .terms_agreed = true });
    // The directory is sound, so that the pieces reach the parsers behind it.
    c.directory = .{ .newNonce = base ++ "/n", .newAccount = base ++ "/a", .newOrder = base ++ "/o", .renewalInfo = base ++ "/r" };
    if (bytes[0] & 4 != 0) c.account_url = base ++ "/acct/1";
    const quiet: acme.Solver = .{ .ctx = null, .type = .@"http-01", .presentFn = quietPresent, .removeFn = quietRemove };
    if (bytes[0] & 8 != 0) {
        const leaf: acme.x509.Leaf = .{ .serial = "\x01", .authority_key_id = "\x02", .not_before = 0, .not_after = 1 };
        _ = c.renewalInfo(&leaf) catch return;
    } else _ = c.issue(&names, quiet, null) catch return;
}
fn noWait(_: ?*anyopaque, _: u64) error{Canceled}!void {}
fn quietPresent(_: ?*anyopaque, _: acme.Challenge) error{PresentFailed}!void {}
fn quietRemove(_: ?*anyopaque, _: acme.Challenge) void {}

test "fuzz: any answers at all" {
    try testing.fuzz({}, fuzzOne, .{});
}

test "damaged answers" {
    // Real answers, each damaged, in the order the client asks.
    const good = [_][]const u8{
        "{\"status\":\"valid\"}",
        "{\"status\":\"pending\",\"authorizations\":[\"https://ca.example/authz/1\"],\"finalize\":\"https://ca.example/f\"}",
        "{\"status\":\"pending\",\"identifier\":{\"type\":\"dns\",\"value\":\"example.com\"},\"challenges\":[{\"type\":\"http-01\",\"url\":\"https://ca.example/c\",\"token\":\"abc\"}]}",
        "{}",
        "{\"status\":\"valid\",\"identifier\":{\"type\":\"dns\",\"value\":\"example.com\"},\"challenges\":[]}",
        "{\"status\":\"ready\",\"authorizations\":[],\"finalize\":\"https://ca.example/f\"}",
        "{\"status\":\"valid\",\"authorizations\":[],\"finalize\":\"https://ca.example/f\",\"certificate\":\"https://ca.example/x\"}",
        chain_text,
    };
    var prng: std.Random.DefaultPrng = .init(8555);
    const r = prng.random();
    for (0..if (@import("builtin").mode == .debug) 200 else 20_000) |_| {
        var buf: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.writeByte(r.int(u8) | 1);
        for (good) |g| {
            try w.writeByte(@intCast(@min(255, (g.len + 7) / 8)));
            try w.writeAll(g);
            try w.splatByteAll(' ', (g.len + 7) / 8 * 8 - g.len);
        }
        const bytes = w.buffered();
        for (0..r.uintAtMost(usize, 3)) |_| bytes[r.uintLessThan(usize, bytes.len)] = switch (r.uintLessThan(u8, 3)) {
            0 => r.int(u8),
            1 => "{}[]\",:\\0-"[r.uintLessThan(usize, 10)],
            else => ' ',
        };
        try runScript(bytes);
    }
}
