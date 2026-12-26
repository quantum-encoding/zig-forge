//! The ACME client (RFC 8555): account, order, authorizations, finalize, download, and renewal
//! information (RFC 9773). It does no I/O of its own: requests, waiting, time and randomness
//! come from the caller, so it runs without an operating system.

const std = @import("std");
const tls = @import("zig_tls");
const jws = @import("jws.zig");
const keys = @import("keys.zig");
const x509 = @import("x509.zig");
const names_mod = @import("names.zig");
const time = @import("time.zig");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;

pub const Method = enum { GET, HEAD, POST };

pub const Request = struct {
    method: Method,
    url: []const u8,
    /// A signed JSON object, `application/jose+json`; POST only.
    body: []const u8 = "",
    /// A longer response body is `error.ResponseTooLarge`.
    max_body: usize = limits.max_json,
};

/// Everything allocated in the arena the request was made with.
pub const Response = struct {
    status: u16,
    body: []const u8 = "",
    /// Header fields, as received.
    replay_nonce: ?[]const u8 = null,
    location: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    /// Seconds from now, whichever form the header had.
    retry_after: ?u64 = null,
};

pub const TransportError = error{
    OutOfMemory,
    /// The server was not reached, or the connection broke. The request may be sent again.
    ConnectionFailed,
    /// The server's certificate was refused, or the like. Sending again does not help.
    TlsFailed,
    ResponseTooLarge,
    Canceled,
};

/// What the client needs from its surroundings.
pub const Env = struct {
    ctx: ?*anyopaque,
    /// One HTTP exchange. Redirects are not followed.
    sendFn: *const fn (ctx: ?*anyopaque, arena: Allocator, request: Request) TransportError!Response,
    /// Seconds since 1970.
    nowFn: *const fn (ctx: ?*anyopaque) i64,
    waitFn: *const fn (ctx: ?*anyopaque, ms: u64) error{Canceled}!void,
    entropy: tls.Entropy,

    pub fn now(e: *const Env) i64 {
        return e.nowFn(e.ctx);
    }
    fn noise(e: *const Env) [32]u8 {
        var out: [32]u8 = undefined;
        e.entropy.fill(&out);
        return out;
    }
};

pub const ChallengeType = enum {
    @"http-01",
    @"tls-alpn-01",
};

pub const Challenge = struct {
    type: ChallengeType,
    /// The name being proved.
    name: []const u8,
    token: []const u8,
    key_authorization: []const u8,
};

/// Makes a challenge's answer visible to the server, and takes it away again.
pub const Solver = struct {
    ctx: ?*anyopaque,
    type: ChallengeType,
    /// Return once the answer can be fetched.
    presentFn: *const fn (ctx: ?*anyopaque, challenge: Challenge) error{PresentFailed}!void,
    removeFn: *const fn (ctx: ?*anyopaque, challenge: Challenge) void,
};

pub const Error = TransportError || x509.ChainError || names_mod.Error || error{
    SigningFailed,
    PresentFailed,
    /// A response that RFC 8555 does not allow.
    BadResponse,
    /// The server answered with an error; `Client.problem` says which.
    Refused,
    /// The same, for a limit; `Client.retry_after` may say when to come back.
    RateLimited,
    /// A name was not proved; `Client.problem` says why and `Client.failed_name` which.
    ChallengeFailed,
    /// The server offers no challenge of the solver's type for a name.
    NoUsableChallenge,
    /// The server did not come to a decision in time.
    TimedOut,
    /// The terms of service have not been agreed to; `Client.terms` has their address.
    TermsNotAgreed,
    ExternalAccountRequired,
    BadNonce,
    TooManyNames,
    NoNames,
    BadUrl,
};

/// RFC 7807, as RFC 8555 section 6.7 uses it. Text from the server: print it with `printable`.
pub const Problem = struct {
    type: []const u8 = "about:blank",
    detail: []const u8 = "",
    subproblems: []const Sub = &.{},

    pub const Sub = struct {
        type: []const u8 = "about:blank",
        detail: []const u8 = "",
        identifier: ?Identifier = null,
    };

    pub fn is(p: *const Problem, comptime name: []const u8) bool {
        return std.mem.eql(u8, p.type, "urn:ietf:params:acme:error:" ++ name);
    }
};

pub const Identifier = struct { type: []const u8, value: []const u8 };

const Directory = struct {
    newNonce: []const u8,
    newAccount: []const u8,
    newOrder: []const u8,
    renewalInfo: ?[]const u8 = null,
    meta: struct {
        termsOfService: ?[]const u8 = null,
        externalAccountRequired: bool = false,
    } = .{},
};

const Status = enum { pending, ready, processing, valid, invalid, deactivated, expired, revoked };

const Order = struct {
    status: Status,
    authorizations: []const []const u8,
    finalize: []const u8,
    certificate: ?[]const u8 = null,
    @"error": ?Problem = null,
};

const ChallengeObject = struct {
    type: []const u8,
    url: ?[]const u8 = null,
    token: ?[]const u8 = null,
    @"error": ?Problem = null,
};

const Authorization = struct {
    status: Status,
    identifier: Identifier,
    challenges: []const ChallengeObject,
};

pub const Issued = struct {
    chain: x509.Chain,
    /// PKCS#8. Lives in the client's arena: wipe the arena's memory or let the process end.
    key_pem: []const u8,
};

pub const Options = struct {
    directory_url: []const u8,
    /// `mailto:` addresses.
    contact: []const []const u8 = &.{},
    terms_agreed: bool = false,
    external_account: ?jws.ExternalAccount = null,
    /// Most time spent waiting for one name's check, and for the certificate.
    max_wait_ms: u64 = 5 * 60 * 1000,
    first_poll_ms: u64 = 1000,
    /// Most time for everything one client does, slow answers included. The certificates after
    /// this one wait for it.
    max_total_s: u32 = 30 * 60,
};

/// One conversation with one certificate authority. Everything it allocates stays in `arena`,
/// so make one for each certificate and drop the arena after.
pub const Client = struct {
    arena: Allocator,
    env: Env,
    options: Options,
    account_key: *const jws.KeyPair,
    directory: ?Directory = null,
    account_url: ?[]const u8 = null,
    nonce_buf: [limits.max_nonce]u8 = undefined,
    nonce_len: usize = 0,
    started: ?i64 = null,
    received: usize = 0,
    /// After `Refused`, `RateLimited` or `ChallengeFailed`.
    problem: ?Problem = null,
    retry_after: ?u64 = null,
    failed_name: ?[]const u8 = null,
    terms: ?[]const u8 = null,

    pub fn init(arena: Allocator, env: Env, account_key: *const jws.KeyPair, options: Options) Client {
        return .{ .arena = arena, .env = env, .account_key = account_key, .options = options };
    }

    // ── one request ──────────────────────────────────────────────────

    /// Everything goes over HTTPS (RFC 8555 section 6.1), to addresses a server may have named.
    fn checkUrl(url: []const u8) error{BadUrl}!void {
        if (url.len > limits.max_url or !std.mem.startsWith(u8, url, "https://")) return error.BadUrl;
        for (url) |c| if (c <= ' ' or c >= 0x7f or c == '"' or c == '\\' or c == '#') return error.BadUrl;
        const rest = url["https://".len..];
        const host = rest[0 .. std.mem.indexOfAny(u8, rest, "/?") orelse rest.len];
        if (host.len == 0 or std.mem.indexOfScalar(u8, host, '@') != null) return error.BadUrl;
    }

    fn exchange(c: *Client, request: Request) Error!Response {
        try checkUrl(request.url);
        const now = c.env.now();
        if (c.started == null) c.started = now;
        if (now -| c.started.? > c.options.max_total_s) return error.TimedOut;
        const r = try c.env.sendFn(c.env.ctx, c.arena, request);
        c.received +|= r.body.len;
        if (r.body.len > request.max_body or c.received > limits.max_received) return error.ResponseTooLarge;
        if (r.replay_nonce) |n| {
            // RFC 8555 section 6.5.1: anything else is to be ignored.
            if (n.len <= limits.max_nonce and jws.isBase64url(n)) {
                @memcpy(c.nonce_buf[0..n.len], n);
                c.nonce_len = n.len;
            }
        }
        return r;
    }

    fn takeNonce(c: *Client) Error![]const u8 {
        if (c.nonce_len == 0) {
            const r = try c.exchange(.{ .method = .HEAD, .url = (try c.getDirectory()).newNonce });
            if (r.status != 200 and r.status != 204) return c.refused(r);
            if (c.nonce_len == 0) return error.BadResponse;
        }
        defer c.nonce_len = 0;
        return c.arena.dupe(u8, c.nonce_buf[0..c.nonce_len]);
    }

    const Sender = enum { key, account };

    /// A signed POST. Sent again with a fresh nonce when the server refuses the old one, and
    /// when the connection fails: every request this client makes may arrive twice.
    fn post(c: *Client, sender: Sender, url: []const u8, payload: []const u8, max_body: usize) Error!Response {
        try checkUrl(url);
        var tries: usize = 0;
        while (true) : (tries += 1) {
            return c.postOnce(sender, url, payload, max_body) catch |e| switch (e) {
                error.ConnectionFailed, error.BadNonce => {
                    if (tries == limits.max_resends) return e;
                    if (e == error.ConnectionFailed) try c.env.waitFn(c.env.ctx, @as(u64, 500) << @intCast(tries));
                    continue;
                },
                else => return e,
            };
        }
    }

    fn postOnce(c: *Client, sender: Sender, url: []const u8, payload: []const u8, max_body: usize) Error!Response {
        const nonce = try c.takeNonce();
        const identity: jws.Identity = switch (sender) {
            .key => .jwk,
            .account => .{ .kid = c.account_url orelse return error.BadResponse },
        };
        const body = try jws.sign(c.arena, c.account_key, identity, nonce, url, payload, c.env.noise());
        const r = try c.exchange(.{ .method = .POST, .url = url, .body = body, .max_body = max_body });
        if (r.status >= 200 and r.status < 300) return r;
        return c.refused(r);
    }

    /// The error for a response that is not a success. Never returns a response.
    fn refused(c: *Client, r: Response) Error {
        c.retry_after = r.retry_after;
        c.problem = null;
        if (isType(r.content_type, "application/problem+json")) {
            c.problem = c.parse(Problem, r.body) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
        }
        if (c.problem) |*p| {
            if (p.is("badNonce")) return error.BadNonce;
            if (p.is("rateLimited")) return error.RateLimited;
        } else c.problem = .{ .detail = try std.fmt.allocPrint(c.arena, "HTTP status {d}", .{r.status}) };
        if (r.status == 429 or r.status == 503) return error.RateLimited;
        return error.Refused;
    }

    fn parse(c: *Client, comptime T: type, body: []const u8) error{ OutOfMemory, BadResponse }!T {
        return std.json.parseFromSliceLeaky(T, c.arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.BadResponse,
        };
    }

    // ── the protocol ─────────────────────────────────────────────────

    pub fn getDirectory(c: *Client) Error!*const Directory {
        if (c.directory == null) {
            const r = try c.exchange(.{ .method = .GET, .url = c.options.directory_url });
            if (r.status != 200) return c.refused(r);
            const d = try c.parse(Directory, r.body);
            for ([_][]const u8{ d.newNonce, d.newAccount, d.newOrder }) |url| try checkUrl(url);
            if (d.renewalInfo) |url| try checkUrl(url);
            c.terms = d.meta.termsOfService;
            c.directory = d;
        }
        return &c.directory.?;
    }

    /// Find this key's account, or make it (RFC 8555 section 7.3).
    pub fn openAccount(c: *Client) Error!void {
        if (c.account_url != null) return;
        const d = try c.getDirectory();
        // An account that exists needs no agreement and no binding.
        if (c.newAccount(d, .{ .onlyReturnExisting = true })) return else |e| {
            if (e != error.Refused or !c.problem.?.is("accountDoesNotExist")) return e;
        }
        c.problem = null;
        if (d.meta.termsOfService != null and !c.options.terms_agreed) return error.TermsNotAgreed;
        const ext = c.options.external_account;
        if (ext == null and d.meta.externalAccountRequired) return error.ExternalAccountRequired;
        try c.newAccount(d, .{
            .contact = if (c.options.contact.len == 0) null else c.options.contact,
            .termsOfServiceAgreed = if (c.options.terms_agreed) true else null,
            .externalAccountBinding = if (ext) |x| try jws.bind(c.arena, x, c.account_key.public_key, d.newAccount) else null,
        });
    }

    const NewAccount = struct {
        contact: ?[]const []const u8 = null,
        termsOfServiceAgreed: ?bool = null,
        onlyReturnExisting: ?bool = null,
        externalAccountBinding: ?std.json.Value = null,
    };

    fn newAccount(c: *Client, d: *const Directory, payload: NewAccount) Error!void {
        const r = try c.post(.key, d.newAccount, try jws.json(c.arena, payload), limits.max_json);
        const account = try c.parse(struct { status: Status }, r.body);
        const url = r.location orelse return error.BadResponse;
        try checkUrl(url);
        if (account.status != .valid) {
            c.problem = .{ .detail = "the account is no longer valid" };
            return error.Refused;
        }
        c.account_url = url;
    }

    /// Get a certificate for `names` with a new key. `replaces` is the certificate this one
    /// succeeds (RFC 9773 section 5).
    pub fn issue(c: *Client, names: []const []const u8, solver: Solver, replaces: ?[]const u8) Error!Issued {
        if (names.len == 0) return error.NoNames;
        if (names.len > limits.max_names) return error.TooManyNames;
        for (names) |n| try names_mod.check(n);
        try c.openAccount();

        const order_url, var order = try c.newOrder(names, replaces);
        if (order.authorizations.len > names.len) return error.BadResponse;
        if (order.status == .pending) for (order.authorizations) |url| try c.authorize(url, names, solver);

        var key = keys.generate(c.env.entropy);
        defer keys.wipe(&key);
        order = try c.pollOrder(order_url, order, .pending);
        if (order.status == .ready) {
            const csr = try x509.request(c.arena, &key, names, c.env.noise());
            const payload = try jws.json(c.arena, .{ .csr = try jws.base64url(c.arena, csr) });
            if (c.post(.account, order.finalize, payload, limits.max_json)) |r| {
                order = try c.parse(Order, r.body);
            } else |e| {
                // A finalize whose answer was lost and that was sent again finds the order
                // already on its way.
                if (e != error.Refused or !c.problem.?.is("orderNotReady")) return e;
                c.problem = null;
                order.status = .processing;
            }
            order = try c.pollOrder(order_url, order, .processing);
        }
        // `valid` without our finalize would be a certificate for some other key; the check of
        // the chain finds that.
        if (order.status != .valid) return error.BadResponse;
        const r = try c.post(.account, order.certificate orelse return error.BadResponse, "", limits.max_chain_pem);
        if (!isType(r.content_type, "application/pem-certificate-chain")) return error.BadResponse;
        const chain = try x509.checkChain(c.arena, r.body, key.public_key, names, c.env.now());
        return .{ .chain = chain, .key_pem = try keys.toPem(c.arena, &key) };
    }

    fn newOrder(c: *Client, names: []const []const u8, replaces: ?[]const u8) Error!struct { []const u8, Order } {
        const d = try c.getDirectory();
        const identifiers = try c.arena.alloc(Identifier, names.len);
        for (names, identifiers) |n, *i| i.* = .{ .type = "dns", .value = n };
        // A server without renewal information need not know the field.
        var old = if (d.renewalInfo != null) replaces else null;
        const r = while (true) {
            const payload = try jws.json(c.arena, .{ .identifiers = identifiers, .replaces = old });
            break c.post(.account, d.newOrder, payload, limits.max_json) catch |e| {
                // Its predecessor has been replaced already, or is not this server's. The new
                // certificate matters more than the link between the two.
                if (e != error.Refused or old == null) return e;
                old = null;
                continue;
            };
        };
        c.problem = null;
        const url = r.location orelse return error.BadResponse;
        try checkUrl(url);
        return .{ url, try c.parse(Order, r.body) };
    }

    /// Prove one name (RFC 8555 section 7.5).
    fn authorize(c: *Client, url: []const u8, names: []const []const u8, solver: Solver) Error!void {
        var auth = try c.getAuthorization(url);
        if (auth.status == .valid) return;
        if (!std.mem.eql(u8, auth.identifier.type, "dns")) return error.BadResponse;
        const name = for (names) |n| {
            if (std.ascii.eqlIgnoreCase(n, auth.identifier.value)) break n;
        } else return error.BadResponse;
        if (auth.status != .pending) return c.challengeFailed(&auth, name);

        const offered = for (auth.challenges) |ch| {
            if (std.mem.eql(u8, ch.type, @tagName(solver.type))) break ch;
        } else {
            c.failed_name = name;
            return error.NoUsableChallenge;
        };
        const token = offered.token orelse return error.BadResponse;
        // It becomes a path and part of a file, so its alphabet matters (section 8.3).
        if (token.len > limits.max_token or !jws.isBase64url(token)) return error.BadResponse;
        const challenge: Challenge = .{
            .type = solver.type,
            .name = name,
            .token = token,
            .key_authorization = try jws.keyAuthorization(c.arena, token, c.account_key.public_key),
        };
        try solver.presentFn(solver.ctx, challenge);
        defer solver.removeFn(solver.ctx, challenge);
        _ = try c.post(.account, offered.url orelse return error.BadResponse, "{}", limits.max_json);

        var wait: Wait = .init(c);
        while (auth.status == .pending) {
            try wait.next();
            auth = try c.getAuthorization(url);
        }
        if (auth.status != .valid) return c.challengeFailed(&auth, name);
    }

    fn challengeFailed(c: *Client, auth: *const Authorization, name: []const u8) Error {
        c.failed_name = name;
        c.problem = null;
        for (auth.challenges) |ch| if (ch.@"error") |p| {
            c.problem = p;
        };
        return error.ChallengeFailed;
    }

    fn getAuthorization(c: *Client, url: []const u8) Error!Authorization {
        const r = try c.post(.account, url, "", limits.max_json);
        c.retry_after = r.retry_after;
        return c.parse(Authorization, r.body);
    }

    /// Wait until the order leaves `status`.
    fn pollOrder(c: *Client, url: []const u8, start: Order, status: Status) Error!Order {
        var order = start;
        var wait: Wait = .init(c);
        var first = status == .pending; // its authorizations are done: worth asking at once
        while (order.status == status) {
            if (!first) try wait.next();
            first = false;
            const r = try c.post(.account, url, "", limits.max_json);
            c.retry_after = r.retry_after;
            order = try c.parse(Order, r.body);
        }
        if (order.status == .invalid) {
            c.problem = order.@"error";
            if (c.problem == null) c.problem = .{ .detail = "the order became invalid" };
            return error.Refused;
        }
        return order;
    }

    /// The pauses between questions: growing, or as long as the server says.
    const Wait = struct {
        c: *Client,
        spent_ms: u64 = 0,
        step_ms: u64,

        fn init(c: *Client) Wait {
            c.retry_after = null;
            return .{ .c = c, .step_ms = c.options.first_poll_ms };
        }

        fn next(w: *Wait) Error!void {
            const ms = if (w.c.retry_after) |s| 1000 * std.math.clamp(s, 1, limits.max_retry_after_s) else w.step_ms;
            if (w.spent_ms +| ms > w.c.options.max_wait_ms) return error.TimedOut;
            try w.c.env.waitFn(w.c.env.ctx, ms);
            w.spent_ms += @max(ms, 1);
            w.step_ms = @min(w.step_ms *| 2, 15_000);
            w.c.retry_after = null;
        }
    };

    pub const RenewalInfo = struct {
        start: i64,
        end: i64,
        /// Seconds until the server wants to be asked again.
        ask_again: u64,
        explanation_url: ?[]const u8,
    };

    /// When the server suggests renewing (RFC 9773). Null if it has nothing to say about this
    /// certificate.
    pub fn renewalInfo(c: *Client, leaf: *const x509.Leaf) Error!?RenewalInfo {
        const base = (try c.getDirectory()).renewalInfo orelse return null;
        const id = try leaf.renewalId(c.arena) orelse return null;
        const url = try std.mem.concat(c.arena, u8, &.{ std.mem.trimEnd(u8, base, "/"), "/", id });
        const r = try c.exchange(.{ .method = .GET, .url = url });
        if (r.status == 404) return null;
        if (r.status != 200) return c.refused(r);
        const info = try c.parse(struct {
            suggestedWindow: struct { start: []const u8, end: []const u8 },
            explanationURL: ?[]const u8 = null,
        }, r.body);
        const start = time.parseRfc3339(info.suggestedWindow.start) orelse return error.BadResponse;
        const end = time.parseRfc3339(info.suggestedWindow.end) orelse return error.BadResponse;
        // Section 4.2: a window that ends before it starts is as good as none.
        if (end <= start) return error.BadResponse;
        return .{ .start = start, .end = end, .explanation_url = info.explanationURL, .ask_again = r.retry_after orelse 6 * 60 * 60 };
    }
};

/// The media type without parameters, in any case.
fn isType(header: ?[]const u8, comptime want: []const u8) bool {
    const h = header orelse return false;
    const end = std.mem.indexOfScalar(u8, h, ';') orelse h.len;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, h[0..end], " \t"), want);
}

/// Text from a server with everything but printable ASCII replaced, for terminals and logs.
pub fn printable(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const out = try a.dupe(u8, text[0..@min(text.len, 1024)]);
    for (out) |*ch| if (ch.* < ' ' or ch.* > '~') {
        ch.* = '?';
    };
    return out;
}

test "addresses" {
    for ([_][]const u8{ "https://ca.example/dir", "https://127.0.0.1:14000/dir?x=1" }) |u| try Client.checkUrl(u);
    for ([_][]const u8{ "http://ca.example/", "HTTPS://ca.example/", "https:///x", "https://u@ca/", "https://ca.example/\r\nx", "https://ca.example/#f", "" }) |u|
        try std.testing.expectError(error.BadUrl, Client.checkUrl(u));
}

test printable {
    const p = try printable(std.testing.allocator, "a\x1b[2J\r\n\x7f\xc3\xa9~ b");
    defer std.testing.allocator.free(p);
    try std.testing.expectEqualStrings("a?[2J?????~ b", p);
}

test isType {
    try std.testing.expect(isType("Application/Problem+JSON; charset=utf-8", "application/problem+json"));
    try std.testing.expect(!isType("application/problem+jsonx", "application/problem+json"));
    try std.testing.expect(!isType(null, "application/problem+json"));
}
