//! One fetch, by a browser's rules: redirects followed hop by hop, each address checked
//! again; https where the site has asked for it; a page from the public web kept away from
//! this machine and its local network; size and time limits; no cookies, no referrer.

const std = @import("std");
const Allocator = std.mem.Allocator;
const hs = @import("http-sentinel");
const url_mod = @import("zbrowse_core").url;
const Url = url_mod.Url;

// Certificates are checked by Zig's standard library, whose release does not check that the one
// who signed a certificate may do so (ziglang/zig #35877, #37353). Built with that, anyone on the
// way could pass for a server, so it is refused. `isCa` is the forge's patch's own name: a Zig
// release with these checks may not have it, so this goes when the forge drops the patch.
comptime {
    if (!@hasDecl(std.crypto.Certificate.Parsed, "isCa")) @compileError(
        "this Zig's standard library lacks certificate checks that zbrowse needs (ziglang/zig #35877, #37353). " ++
            "Build with the forge's Zig: scripts/patch-zig-0.17.sh installs it, and `zig` on PATH may be another one",
    );
}

pub const user_agent = "zbrowse/0.1";

pub const limits = struct {
    pub const max_redirects = 10;
    pub const max_header_bytes = 64 * 1024;
    pub const document_bytes = 24 << 20;
    pub const sheet_bytes = 4 << 20;
    pub const image_bytes = 24 << 20;
    pub const font_bytes = 8 << 20;
    pub const document_ns = 30 * std.time.ns_per_s;
    pub const other_ns = 20 * std.time.ns_per_s;
    pub const answer_bytes = 24 << 20;
};

pub const Kind = enum { document, sheet, image, font, script, data };

pub const Failure = enum {
    bad_address,
    refused_scheme,
    not_found_host,
    refused_connection,
    timeout,
    too_large,
    trust_store,
    wrong_name,
    expired,
    not_yet_valid,
    not_trusted,
    bad_certificate,
    tls,
    redirect_loop,
    insecure_redirect,
    private_address,
    bad_response,
    canceled,
    network,
    out_of_memory,

    pub fn text(f: Failure) []const u8 {
        return switch (f) {
            .bad_address => "This address is not one zbrowse can open.",
            .refused_scheme => "zbrowse opens only http and https addresses from the web.",
            .not_found_host => "No site with this name was found. Check the spelling, and your connection.",
            .refused_connection => "The site did not accept the connection.",
            .timeout => "The site took too long to answer.",
            .too_large => "The page is larger than zbrowse is willing to load.",
            .trust_store => "This computer's list of trusted certificate authorities could not be read, so no site's identity can be checked.",
            .wrong_name => "The site's certificate is for another name. Someone may be pretending to be this site, so the page was not loaded.",
            .expired => "The site's certificate has expired, so it no longer proves who the site is. If every site says this, check this computer's date.",
            .not_yet_valid => "The site's certificate is not valid yet. Check this computer's date; if it is right, the fault is the site's.",
            .not_trusted => "The site's certificate was not issued by an authority this computer trusts. Someone may be pretending to be this site, so the page was not loaded.",
            .bad_certificate => "The site's certificate could not be read, so the site cannot prove who it is.",
            .tls => "A secure connection could not be set up. The site's encryption may be too old, or something is interfering with the connection.",
            .redirect_loop => "The site kept sending zbrowse from one address to another.",
            .insecure_redirect => "The site tried to move from a secure connection to one that is not.",
            .private_address => "A page on the public web tried to open an address on this computer or its local network. If you trust it, type the address yourself.",
            .bad_response => "The site's answer was damaged or was not proper HTTP.",
            .canceled => "Loading was stopped.",
            .network => "The connection failed.",
            .out_of_memory => "There was not enough memory to load the page.",
        };
    }
};

pub const Request = struct {
    url: []const u8,
    kind: Kind = .document,
    /// The user typed or chose this address, so it may be on the local network.
    trusted: bool = false,
    /// With `trusted`: only this origin may be on the local network, whatever a redirect says.
    origin: ?*const Url = null,
    /// The page asking was loaded over https; what it embeds must be too.
    secure_parent: bool = false,
    /// Ask the server again, whatever the cache holds.
    reload: bool = false,
    etag: ?[]const u8 = null,
    last_modified: ?[]const u8 = null,
};

pub const Success = struct {
    status: u16,
    /// Address of the last hop.
    url: []const u8,
    body: []const u8,
    content_type: []const u8 = "",
    disposition: []const u8 = "",
    etag: []const u8 = "",
    last_modified: []const u8 = "",
    /// Seconds the response may be reused for; null when the server did not say.
    max_age: ?u32 = null,
    no_store: bool = false,
    /// Reached on this machine or the local network.
    local: bool = false,
};

/// Sites that asked, over https, never to be visited any other way. Kept for the session.
pub const Strict = struct {
    mutex: std.Io.Mutex = .init,
    hosts: std.StringHashMapUnmanaged(bool) = .empty,
    const max_hosts = 2000;

    pub fn deinit(s: *Strict, gpa: Allocator) void {
        var it = s.hosts.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        s.hosts.deinit(gpa);
    }

    fn remember(s: *Strict, gpa: Allocator, io: std.Io, host: []const u8, value: []const u8) void {
        const i = std.ascii.findIgnoreCase(value, "max-age=") orelse return;
        const digits = std.mem.trimStart(u8, value[i + 8 ..], "\"");
        if (digits.len == 0 or !std.ascii.isDigit(digits[0])) return;
        const subs = std.ascii.findIgnoreCase(value, "includesubdomains") != null;
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        if (digits[0] == '0') {
            if (s.hosts.fetchRemove(host)) |kv| gpa.free(kv.key);
            return;
        }
        if (s.hosts.getPtr(host)) |v| {
            v.* = subs;
            return;
        }
        if (s.hosts.count() >= max_hosts) return;
        const key = gpa.dupe(u8, host) catch return;
        s.hosts.put(gpa, key, subs) catch gpa.free(key);
    }

    fn applies(s: *Strict, io: std.Io, host: []const u8) bool {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        if (s.hosts.contains(host)) return true;
        var rest = host;
        while (std.mem.indexOfScalar(u8, rest, '.')) |i| {
            rest = rest[i + 1 ..];
            if (s.hosts.get(rest)) |subs| if (subs) return true;
        }
        return false;
    }
};

pub const Result = union(enum) { ok: Success, failed: Failure };

pub const Fetcher = struct {
    gpa: Allocator,
    io: std.Io,
    client: hs.HttpClient,
    strict: *Strict,
    /// Stands in for the time limits, in tests.
    time_limit: ?u64 = null,

    pub fn init(gpa: Allocator, io: std.Io, strict: *Strict) Fetcher {
        var c = hs.HttpClient.initWithIo(gpa, io);
        c.client.read_buffer_size = limits.max_header_bytes;
        return .{ .gpa = gpa, .io = io, .client = c, .strict = strict };
    }

    pub fn deinit(f: *Fetcher) void {
        f.client.deinit();
    }

    /// Fetch `r`. Everything in the result lives in `arena`.
    pub fn fetch(f: *Fetcher, arena: Allocator, r: Request) Result {
        return f.follow(arena, r) catch |e| .{ .failed = classify(e) };
    }

    fn follow(f: *Fetcher, arena: Allocator, r: Request) !Result {
        const started = std.Io.Timestamp.now(f.io, .awake);
        const budget: u64 = f.time_limit orelse if (r.kind == .document) limits.document_ns else limits.other_ns;
        var u = url_mod.parse(arena, r.url, null) catch |e| return switch (e) {
            error.InvalidUrl => .{ .failed = .bad_address },
            error.OutOfMemory => error.OutOfMemory,
        };
        // A chain that starts somewhere public may not end up somewhere private.
        var trusted = r.trusted;
        var hops: usize = 0;
        while (true) : (hops += 1) {
            if (!u.isHttp()) return .{ .failed = .refused_scheme };
            const host = u.host orelse return .{ .failed = .bad_address };
            if (host.len == 0) return .{ .failed = .bad_address };
            const embedded = r.kind != .document and r.secure_parent;
            if (std.mem.eql(u8, u.scheme, "http") and u.port == null and (embedded or f.strict.applies(f.io, host))) {
                u.scheme = "https";
            } else if (embedded and std.mem.eql(u8, u.scheme, "http")) return .{ .failed = .insecure_redirect };

            const spent = started.durationTo(std.Io.Timestamp.now(f.io, .awake)).nanoseconds;
            if (spent >= budget) return .{ .failed = .timeout };
            const left: u64 = budget - @as(u64, @intCast(@max(0, spent)));
            const address = try u.requestString(arena);
            var local = false;
            f.client.address_policy = .public_only;
            var res = f.once(address, r, left, hops == 0) catch |e| blk: {
                if (e != error.SsrfBlocked) return e;
                if (!trusted or (r.origin != null and !u.sameOrigin(r.origin.?))) return .{ .failed = .private_address };
                f.client.address_policy = .default;
                local = true;
                break :blk try f.once(address, r, left, hops == 0);
            };
            defer res.deinit();
            if (!local) trusted = false;

            const status = @intFromEnum(res.status);
            if (std.mem.eql(u8, u.scheme, "https")) if (res.header("strict-transport-security")) |v| f.strict.remember(f.gpa, f.io, host, v);
            if (status == 301 or status == 302 or status == 303 or status == 307 or status == 308) if (res.header("location")) |to| {
                if (hops >= limits.max_redirects) return .{ .failed = .redirect_loop };
                var next = url_mod.parse(arena, try arena.dupe(u8, to), &u) catch return .{ .failed = .bad_response };
                if (!next.isHttp()) return .{ .failed = .refused_scheme };
                if (next.fragment == null) next.fragment = u.fragment;
                u = next;
                continue;
            };

            var out: Success = .{ .status = status, .url = try u.toString(arena), .body = try arena.dupe(u8, res.body), .local = local };
            out.content_type = try arena.dupe(u8, res.header("content-type") orelse "");
            out.disposition = try arena.dupe(u8, res.header("content-disposition") orelse "");
            out.etag = try arena.dupe(u8, res.header("etag") orelse "");
            out.last_modified = try arena.dupe(u8, res.header("last-modified") orelse "");
            if (res.header("cache-control")) |c| cacheControl(&out, c);
            return .{ .ok = out };
        }
    }

    fn once(f: *Fetcher, address: []const u8, r: Request, left: u64, first: bool) !hs.HttpClient.FullResponse {
        var headers: [7]std.http.Header = undefined;
        var n: usize = 0;
        const put = struct {
            fn header(list: []std.http.Header, at: *usize, name: []const u8, value: []const u8) void {
                list[at.*] = .{ .name = name, .value = value };
                at.* += 1;
            }
        }.header;
        put(&headers, &n, "User-Agent", user_agent);
        put(&headers, &n, "Accept", switch (r.kind) {
            .document => "text/html,application/xhtml+xml,text/plain;q=0.9,image/png,image/jpeg,image/gif;q=0.8,*/*;q=0.5",
            .sheet => "text/css,*/*;q=0.1",
            .image => "image/webp,image/png,image/jpeg,image/svg+xml,image/gif;q=0.9,*/*;q=0.1",
            .font => "font/woff2,font/woff,font/ttf,*/*;q=0.1",
            .script, .data => "*/*",
        });
        put(&headers, &n, "Accept-Language", "en");
        if (first) {
            if (r.reload) put(&headers, &n, "Cache-Control", "no-cache");
            if (r.etag) |v| put(&headers, &n, "If-None-Match", v);
            if (r.last_modified) |v| put(&headers, &n, "If-Modified-Since", v);
        }
        return f.client.getFull(address, headers[0..n], .{
            .max_redirects = 0,
            .timeout_ns = left,
            .max_body_size = switch (r.kind) {
                .document => limits.document_bytes,
                .sheet => limits.sheet_bytes,
                .image => limits.image_bytes,
                .font => limits.font_bytes,
                .script, .data => limits.answer_bytes,
            },
        });
    }
};

// ---- for a page's scripts ---------------------------------------------------------------------------

/// One request without what follows from its answer: redirects come back as answers. Whether the page
/// may ask and what it may see is for the caller to say; the rules on addresses hold here as well.
pub const Hop = struct {
    url: []const u8,
    method: []const u8,
    /// Checked by the caller. Those the client sets itself are not among them.
    headers: []const std.http.Header,
    body: ?[]const u8 = null,
    /// The page's own origin, which the user chose, so it may be on the local network.
    trusted: bool = false,
    secure_parent: bool = false,
};

pub const HopResult = union(enum) {
    ok: struct { status: u16, headers: []const std.http.Header, body: []const u8, reason: []const u8 },
    failed: Failure,
};

/// Send `h`. Everything in the result lives in `arena`.
pub fn hop(f: *Fetcher, arena: Allocator, h: Hop) HopResult {
    return hopOnce(f, arena, h) catch |e| .{ .failed = classify(e) };
}

fn hopOnce(f: *Fetcher, arena: Allocator, h: Hop) !HopResult {
    var u = url_mod.parse(arena, h.url, null) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{ .failed = .bad_address };
    if (!u.isHttp()) return .{ .failed = .refused_scheme };
    const host = u.host orelse return .{ .failed = .bad_address };
    if (host.len == 0) return .{ .failed = .bad_address };
    if (std.mem.eql(u8, u.scheme, "http")) {
        if (u.port == null and f.strict.applies(f.io, host)) u.scheme = "https" else if (h.secure_parent) return .{ .failed = .insecure_redirect };
    }
    const method = std.meta.stringToEnum(std.http.Method, h.method) orelse return .{ .failed = .bad_response };
    var headers: std.ArrayList(std.http.Header) = .empty;
    for ([_]std.http.Header{ .{ .name = "User-Agent", .value = user_agent }, .{ .name = "Accept", .value = "*/*" }, .{ .name = "Accept-Language", .value = "en" } }) |d| {
        const given = for (h.headers) |x| {
            if (std.ascii.eqlIgnoreCase(x.name, d.name)) break true;
        } else false;
        if (!given) try headers.append(arena, d);
    }
    try headers.appendSlice(arena, h.headers);

    var got: Received = .{ .arena = arena, .out = .init(arena) };
    const receiver: hs.HttpClient.Receiver = .{ .ctx = &got, .head = Received.head };
    const options: hs.HttpClient.RequestOptions = .{ .max_redirects = 0, .timeout_ns = f.time_limit orelse limits.other_ns, .max_stream_size = limits.answer_bytes };
    const address = try u.requestString(arena);
    f.client.address_policy = .public_only;
    const done = f.client.requestStream(method, address, headers.items, h.body, receiver, options) catch |e| blk: {
        if (e != error.SsrfBlocked) return e;
        if (!h.trusted) return .{ .failed = .private_address };
        f.client.address_policy = .default;
        break :blk try f.client.requestStream(method, address, headers.items, h.body, receiver, options);
    };
    if (got.failed) return error.OutOfMemory;
    if (std.mem.eql(u8, u.scheme, "https")) for (got.headers) |x| if (std.ascii.eqlIgnoreCase(x.name, "strict-transport-security")) f.strict.remember(f.gpa, f.io, host, x.value);
    return .{ .ok = .{ .status = @intFromEnum(done.status), .headers = got.headers, .body = got.out.written(), .reason = got.reason } };
}

const Received = struct {
    arena: Allocator,
    out: std.Io.Writer.Allocating,
    headers: []const std.http.Header = &.{},
    failed: bool = false,
    reason: []const u8 = "",

    fn head(r: *const hs.HttpClient.ResponseHead, ctx: ?*anyopaque) ?*std.Io.Writer {
        const x: *Received = @ptrCast(@alignCast(ctx.?));
        x.headers = copied(x.arena, r.headers) catch {
            x.failed = true;
            return null;
        };
        // "HTTP/1.1 200 OK"
        var words = std.mem.splitScalar(u8, r.bytes[0 .. std.mem.indexOfAny(u8, r.bytes, "\r\n") orelse 0], ' ');
        for (0..2) |_| _ = words.next();
        x.reason = x.arena.dupe(u8, words.rest()) catch "";
        return &x.out.writer;
    }

    fn copied(a: Allocator, from: []const std.http.Header) ![]const std.http.Header {
        const out = try a.alloc(std.http.Header, from.len);
        for (out, from) |*to, x| to.* = .{ .name = try a.dupe(u8, x.name), .value = try a.dupe(u8, x.value) };
        return out;
    }
};

fn cacheControl(out: *Success, value: []const u8) void {
    var it = std.mem.tokenizeAny(u8, value, ", ");
    while (it.next()) |d| {
        if (std.ascii.eqlIgnoreCase(d, "no-store")) out.no_store = true;
        if (std.ascii.eqlIgnoreCase(d, "no-cache")) out.max_age = 0;
        if (std.ascii.startsWithIgnoreCase(d, "max-age=") and out.max_age == null) {
            out.max_age = std.fmt.parseInt(u32, d[8..], 10) catch 0;
        }
    }
}

fn classify(e: anyerror) Failure {
    return switch (e) {
        error.OutOfMemory => .out_of_memory,
        error.Timeout => .timeout,
        error.StreamTooLong => .too_large,
        error.SsrfBlocked => .private_address,
        error.Canceled => .canceled,
        error.UnknownHostName, error.NoAddressReturned, error.NameServerFailure, error.InvalidHostName, error.NameTooLong, error.ResolvConfParseFailed, error.DetectingNetworkConfigurationFailed => .not_found_host,
        error.ConnectionRefused, error.HostUnreachable, error.NetworkUnreachable, error.NetworkDown, error.AddressUnavailable => .refused_connection,
        error.CertificateBundleLoadFailure => .trust_store,
        error.CertificateHostMismatch => .wrong_name,
        error.CertificateExpired => .expired,
        error.CertificateNotYetValid => .not_yet_valid,
        error.CertificateNotTrusted => .not_trusted,
        error.CertificateInvalid => .bad_certificate,
        error.TlsInitializationFailed => .tls,
        error.CorruptBody, error.IncompleteBody, error.HttpHeadersInvalid, error.HttpHeadersOversize, error.HttpChunkInvalid, error.HttpChunkTruncated, error.HttpHeadersOversized, error.HttpContentEncodingUnsupported, error.TooManyInterimResponses, error.ReadFailed, error.EndOfStream, error.HttpConnectionClosing, error.HttpRequestTruncated => .bad_response,
        else => .network,
    };
}

test "cache-control" {
    var s: Success = .{ .status = 200, .url = "", .body = "" };
    cacheControl(&s, "public, max-age=600");
    try std.testing.expectEqual(@as(?u32, 600), s.max_age);
    var t: Success = .{ .status = 200, .url = "", .body = "" };
    cacheControl(&t, "no-cache, no-store, max-age=5");
    try std.testing.expect(t.no_store and t.max_age.? == 0);
}
