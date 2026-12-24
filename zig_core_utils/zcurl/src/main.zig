//! curl for http and https, on http_sentinel. Where a transfer could give a password
//! away, reach a private address or destroy a file, it is stricter than curl's.

const std = @import("std");
const core = @import("core");
const http = @import("http-sentinel");
const options = @import("options.zig");
const Sink = @import("sink.zig").Sink;
const sinks = @import("sink.zig");
const writeout = @import("writeout.zig");

const sys = core.sys;
const Client = http.HttpClient;
const Options = options.Options;

pub const std_options = core.std_options;

// Certificates are checked by Zig's standard library, whose release does not check that the one
// who signed a certificate may do so (ziglang/zig #35877, #37353). Built with that, anyone on the
// way could pass for a server, so it is refused.
comptime {
    if (!@hasDecl(std.crypto.Certificate.Parsed, "isCa")) @compileError(
        "this Zig's standard library lacks certificate checks that zcurl needs (ziglang/zig #35877, #37353). " ++
            "Build with the forge's Zig: scripts/patch-zig-0.17.sh installs it, and `zig` on PATH may be another one",
    );
}

const version = "2.0";

const help =
    \\Usage: zcurl [OPTION]... URL...
    \\Transfer data from or to a server over HTTP or HTTPS.
    \\
    \\What to ask for:
    \\  -X, --request METHOD       GET, HEAD, POST, PUT, PATCH, DELETE or OPTIONS
    \\  -H, --header LINE          send this header; "Name:" leaves a default one out,
    \\                             "Name;" sends it empty, @FILE reads lines from FILE
    \\  -d, --data DATA            send DATA in a POST request; @FILE reads FILE and
    \\                             leaves line ends out; more than one is joined with &
    \\      --data-raw DATA        the same, with no meaning for @
    \\      --data-binary DATA     the same, with line ends kept
    \\      --data-urlencode DATA  the same, with DATA encoded: TEXT, =TEXT, NAME=TEXT,
    \\                             @FILE or NAME@FILE
    \\      --json DATA            send DATA as JSON
    \\  -F, --form NAME=TEXT       send a form; NAME=@FILE sends a file, NAME=<FILE its text;
    \\                             ";type=TYPE" and ";filename=NAME" may follow
    \\      --form-string NAME=TEXT   the same, with no meaning for @, < and ;
    \\  -G, --get                  put the data into the URL and use GET
    \\  -I, --head                 ask for the headers only
    \\  -T, --upload-file FILE     send FILE in a PUT request
    \\  -u, --user NAME:PASSWORD   log in with basic authentication
    \\  -A, --user-agent NAME      be NAME instead of zcurl
    \\  -b, --cookie NAME=VALUE    send a cookie
    \\  -e, --referer URL          send this Referer header
    \\  -r, --range RANGE          ask for these bytes only, such as 0-99
    \\      --compressed           ask for compression, and undo it
    \\  -g, --globoff              take {} and [] in a URL as they are
    \\      --url URL              the same as URL
    \\
    \\Where to go:
    \\  -L, --location             follow redirects
    \\      --max-redirs N         at most N of them (50)
    \\      --proto LIST           schemes to use, such as =https
    \\      --proto-redir LIST     schemes that a redirect may lead to
    \\      --public-only          connect to public addresses only
    \\      --cacert FILE          trust the certificates in FILE instead of the system's
    \\
    \\What to do with the answer:
    \\  -o, --output FILE          write it to FILE
    \\  -O, --remote-name          write it to a file named like the last part of the URL
    \\      --create-dirs          make the directories that -o needs
    \\  -i, --include              write the headers too
    \\  -D, --dump-header FILE     write the headers to FILE
    \\  -f, --fail                 status 400 and above is an error (exit status 22)
    \\      --fail-with-body       the same, but write the answer all the same
    \\  -w, --write-out FORMAT     write FORMAT afterwards, such as '%{http_code}\n'
    \\      --max-filesize SIZE    stop when more than SIZE arrives
    \\
    \\How hard to try:
    \\  -m, --max-time SECONDS     for the whole transfer
    \\      --connect-timeout SECONDS  for each connection, from its name to TLS
    \\      --retry N              try N more times after a time-out or status 408, 429,
    \\                             500, 502, 503 or 504
    \\      --retry-delay SECONDS  wait this long each time
    \\      --retry-max-time SECONDS   start no new try after this time
    \\      --retry-connrefused    also when the connection is refused
    \\      --retry-all-errors     after any error
    \\      --fail-early           stop at the first URL that fails
    \\
    \\Messages:
    \\  -s, --silent               none
    \\  -S, --show-error           with -s, errors all the same
    \\  -v, --verbose              show the request and the answer's headers
    \\  -h, --help                 show this help and exit
    \\  -V, --version              show the version and exit
    \\
    \\Different from curl, for safety:
    \\  A redirect to another host, port or scheme takes along only these headers:
    \\  Accept, Accept-Encoding, Accept-Language, Cache-Control, Content-Type, Pragma
    \\  and User-Agent. All others are dropped, those given with -H too.
    \\  A redirect never leads from https to http, nor from a public address to a
    \\  private one. An address that you type may be private, unless --public-only.
    \\  Certificates are always checked; there is no -k.
    \\  A file gets its name when all of it has arrived, and is never written through
    \\  a symbolic link.
    \\  A redirect of status 301, 302 or 303 may turn the method into GET, with -X too.
    \\There are no proxies, cookie files or configuration file (.curlrc).
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zcurl", help, run);
}

var opt: Options = .{};

/// What a request carries: a file is read while it is sent.
const Body = union(enum) {
    none,
    bytes: []const u8,
    file: *File,

    fn length(b: Body) u64 {
        return switch (b) {
            .none => 0,
            .bytes => |x| x.len,
            .file => |f| f.size,
        };
    }

    /// A file of the length that was announced, or the reason why not.
    fn open(path: []const u8) sys.Error!Body {
        const f = &core.alloc(File, 1)[0];
        f.* = .{ .fd = try sys.open(path, .{}) };
        f.size = (try sys.fstat(f.fd)).size;
        return .{ .file = f };
    }
};

const File = struct {
    fd: sys.fd_t,
    size: u64 = 0,
    reader: std.Io.Reader = undefined,
    err: ?sys.Error = null,

    var buffer: [128 << 10]u8 = undefined;

    fn rewind(ctx: ?*anyopaque) error{BodyUnavailable}!*std.Io.Reader {
        const f: *File = @ptrCast(@alignCast(ctx));
        _ = sys.seek(f.fd, 0, .set) catch return error.BodyUnavailable;
        f.reader = .{ .vtable = &.{ .stream = stream }, .buffer = &buffer, .seek = 0, .end = 0 };
        return &f.reader;
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const f: *File = @alignCast(@fieldParentPtr("reader", r));
        const n = sys.read(f.fd, limit.slice(try w.writableSliceGreedy(1))) catch |e| {
            f.err = e;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        w.advance(n);
        return n;
    }
};

/// One try at one URL, and what came of it.
pub const Transfer = struct {
    url: []const u8,
    place: options.Place = .stdout,
    path: []const u8 = "",
    method: std.http.Method = .GET,
    number: usize = 0,
    sink: Sink = .{},
    /// Bytes of the head that went to the sink; the rest is body.
    head_len: u64 = 0,
    start: sys.Time = .{},
    tries_left: u64 = 0,
    /// When the first try began, and how long to wait before the next.
    begin: sys.Time = .{},
    wait: u64 = 0,
    client: ?*Client = null,

    got_head: bool = false,
    /// The heads of redirects that were followed, until they are written.
    earlier: std.ArrayListUnmanaged(u8) = .empty,
    status: u16 = 0,
    redirects: u8 = 0,
    headers: []const std.http.Header = &.{},
    version: []const u8 = "0",
    final_url: []const u8 = "",
    first_byte: u64 = 0,
    total: u64 = 0,
    sent: u64 = 0,

    refused: enum { no, status, redirects, again, size, sink, dump } = .no,
    exit: u8 = 0,
    message: []const u8 = "",

    pub fn header(t: *const Transfer, name: []const u8) ?[]const u8 {
        for (t.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    pub fn received(t: *const Transfer) u64 {
        return t.sink.written + t.sink.writer.end -| t.head_len;
    }

    fn fail(t: *Transfer, code: u8, comptime fmt: []const u8, args: anytype) void {
        t.exit = code;
        t.message = std.fmt.allocPrint(core.arena, fmt, args) catch core.oom();
    }
};

fn run(args: []const []const u8) u8 {
    options.parse(&opt, args);
    writeout.check(opt.write_out);
    sinks.catchSignals();

    var client = Client.init(std.heap.smp_allocator) catch core.oom();
    // No deinit: the connections and threads end with the program.
    client.address_policy = if (opt.public_only) .public_only else .default;
    // The longest head that curl takes is 300 KB.
    client.client.read_buffer_size = 300 << 10;

    var status: u8 = 0;
    for (opt.urls.items, 0..) |url, n| {
        var t: Transfer = .{ .url = url, .number = n };
        if (n < opt.places.items.len) t.place = opt.places.items[n];
        status = one(&client, &t, if (n < opt.uploads.items.len) opt.uploads.items[n] else null);
        if (status != 0 and (opt.fail_early)) break;
    }
    return status;
}

/// Get one URL, in as many tries as it takes.
fn one(client: *Client, t: *Transfer, upload: ?[]const u8) u8 {
    var headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
    const body = prepare(client, t, upload, &headers) catch return report(t);
    t.begin = sys.now(.mono);
    t.client = client;
    const fresh = t.*;
    var left = opt.retries;
    var delay: u64 = std.time.ns_per_s;
    while (true) {
        t.* = fresh;
        t.tries_left = left;
        t.wait = opt.retry_delay_ns orelse delay;
        const e = attempt(client, t, headers.items, body);
        const why = again(t, e) orelse break;
        const wait = t.wait;
        if (t.exit != 0) complain(t);
        if (!opt.silent) {
            const s = std.math.divCeil(u64, wait, std.time.ns_per_s) catch unreachable;
            core.errOut().print("Warning: Problem : {s}. Will retry in {d} second{s}. {d} retr{s} left.\n", .{
                why, s, if (s == 1) "" else "s", left, if (left == 1) "y" else "ies",
            });
        }
        t.sink.close();
        var pause: sys.Time = .{ .sec = @intCast(wait / std.time.ns_per_s), .nsec = @intCast(wait % std.time.ns_per_s) };
        while (!sys.sleep(&pause)) {}
        delay = @min(delay * 2, 600 * std.time.ns_per_s);
        left -= 1;
    }
    return report(t);
}

/// Whether another try may be made: some are left, and it would start in time.
fn mayRetry(t: *Transfer) bool {
    if (t.tries_left == 0) return false;
    if (opt.retry_delay_ns == null) if (t.client.?.last_outcome.retry_after_ms) |ms| {
        t.wait = @max(t.wait, ms *| std.time.ns_per_ms);
    };
    return opt.retry_max_ns == 0 or since(t.begin) +| t.wait <= opt.retry_max_ns;
}

/// The reason to try once more, if there is one.
fn again(t: *Transfer, e: ?anyerror) ?[]const u8 {
    if (t.refused == .again) return "HTTP error";
    if (!mayRetry(t)) return null;
    // What went to standard output cannot be taken back.
    if (t.exit == 0 or (t.sink.temp == null and t.received() > 0)) return null;
    const err = e orelse return if (opt.retry_all) "(retrying all errors)" else null;
    if (err == error.Timeout or err == error.ConnectTimeout) return "timeout";
    if (err == error.ConnectionRefused and opt.retry_refused) return "connection refused";
    if (t.exit == 6 and err != error.UnknownHostName) return "name lookup failed";
    return if (opt.retry_all) "(retrying all errors)" else null;
}

fn report(t: *Transfer) u8 {
    if (t.exit != 0) complain(t);
    if (opt.write_out.len > 0) writeout.write(opt.write_out, t);
    core.out.flush();
    t.sink.close();
    return t.exit;
}

fn complain(t: *const Transfer) void {
    if (opt.loud()) core.warn("({d}) {s}", .{ t.exit, t.message });
}

const Stop = error{Stop};

fn stop(t: *Transfer, code: u8, comptime fmt: []const u8, args: anytype) Stop {
    t.fail(code, fmt, args);
    return error.Stop;
}

// ── The request ─────────────────────────────────────────────────────────────

/// Work out the method, URL, headers and body.
fn prepare(client: *Client, t: *Transfer, upload: ?[]const u8, headers: *std.ArrayListUnmanaged(std.http.Header)) Stop!Body {
    var body: Body = .none;
    var content_type: []const u8 = if (opt.json) "application/json" else "application/x-www-form-urlencoded";
    if (upload) |f| {
        body = if (options.isLarge(f))
            Body.open(f) catch |e| return stop(t, 26, "cannot read '{s}': {s}", .{ f, core.errno.message(e) })
        else
            .{ .bytes = options.read(f) catch |e| return stop(t, 26, "cannot read '{s}': {s}", .{ f, options.why(e) }) };
        t.method = .PUT;
    } else if (!opt.query) {
        if (opt.data) |d| body = .{ .bytes = d.items };
        if (opt.data_file) |f| body = Body.open(f) catch |e| return stop(t, 26, "cannot read '{s}': {s}", .{ f, core.errno.message(e) });
        if (body != .none) t.method = .POST;
    } else options.gather(&opt);
    if (opt.form.items.len > 0) {
        if (body != .none or opt.query) options.usage("(2) -F cannot be combined with -d, -G or -T", .{});
        const parts = core.alloc(http.multipart.Part, opt.form.items.len);
        for (opt.form.items, parts) |f, *p| p.* = .{ .name = f.name, .data = f.data, .filename = f.filename, .content_type = f.content_type };
        const form = http.multipart.build(core.arena, client.io(), parts) catch |e| switch (e) {
            error.OutOfMemory => core.oom(),
            else => return stop(t, 2, "a type given with -F is not valid", .{}),
        };
        body = .{ .bytes = form.bytes };
        content_type = form.content_type;
        t.method = .POST;
    }
    if (opt.head) {
        if (body != .none) options.usage("(2) -I asks for headers only and sends no data", .{});
        t.method = .HEAD;
    }
    if (opt.method) |m| {
        t.method = std.meta.stringToEnum(std.http.Method, m) orelse options.usage("(2) '{s}' is not a method that zcurl knows", .{m});
        if (t.method == .CONNECT) options.usage("(2) CONNECT is for proxies, which are not supported", .{});
        if (body != .none and !t.method.requestHasBody() and t.method != .DELETE) options.usage("(2) zcurl cannot send data with {s}", .{m});
    }

    var user = opt.user;
    const uri = try address(t, upload, &user);
    t.final_url = t.url;
    const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!opt.schemes.has(uri.scheme)) return stop(t, 1, "Protocol \"{s}\" disabled", .{uri.scheme});
    // http_sentinel follows http to https and never back, so https stays https.
    const next = opt.redirect_schemes;
    if (opt.follow and (!next.https or !opt.schemes.https or (!https and (!next.http or !opt.schemes.http))))
        return stop(t, 2, "zcurl can only follow redirects when --proto and --proto-redir allow {s}", .{if (https) "https" else "http and https"});
    if (!opt.no_proxy and !opt.silent) for ([_][]const u8{ if (https) "https_proxy" else "http_proxy", if (https) "HTTPS_PROXY" else "ALL_PROXY", "all_proxy", "ALL_PROXY" }) |k| {
        const v = core.getenv(k) orelse continue;
        if (v.len == 0) continue;
        core.errOut().print("Warning: {s} is set, but zcurl does not use proxies\n", .{k});
        break;
    };
    if (https) try trust(client, t);

    for (opt.headers.items) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-length") or std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) {
            if (h.drop) continue;
            const n = std.fmt.parseInt(u64, h.value, 10) catch std.math.maxInt(u64);
            // http_sentinel sends the right length by itself.
            if (n == body.length()) continue;
            return stop(t, 2, "the header {s} follows from the data and cannot be chosen", .{h.name});
        }
        if (h.drop) {
            if (std.ascii.eqlIgnoreCase(h.name, "host")) return stop(t, 2, "a request without the header Host is not possible", .{});
            // http_sentinel would put its own name there.
            if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) try add(t, headers, h.name, "");
            continue;
        }
        try add(t, headers, h.name, h.value);
    }
    const agent = opt.agent orelse "zcurl/" ++ version;
    if (!given("user-agent")) try add(t, headers, "User-Agent", agent);
    if (!given("accept")) try add(t, headers, "Accept", if (opt.json) "application/json" else "*/*");
    if (body != .none and upload == null and !given("content-type"))
        try add(t, headers, "Content-Type", content_type);
    if (user) |u| if (!given("authorization")) {
        const enc = std.base64.standard.Encoder;
        const text = core.alloc(u8, enc.calcSize(u.len));
        try add(t, headers, "Authorization", std.mem.concat(core.arena, u8, &.{ "Basic ", enc.encode(text, u) }) catch core.oom());
    };
    t.sent = body.length();
    return body;
}

fn given(name: []const u8) bool {
    for (opt.headers.items) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    return false;
}

fn add(t: *Transfer, headers: *std.ArrayListUnmanaged(std.http.Header), name: []const u8, value: []const u8) Stop!void {
    const line: std.http.Header = .{ .name = name, .value = value };
    if (std.mem.indexOfAny(u8, value, "\r\n\x00") != null) return stop(t, 2, "the header {s} contains a line end", .{name});
    headers.append(core.arena, line) catch core.oom();
}

/// Bring the URL into the form that is sent. A name and password in it move to `user`.
fn address(t: *Transfer, upload: ?[]const u8, user: *?[]const u8) Stop!std.Uri {
    var url = t.url;
    for (url) |c| if (c <= ' ' or c == 0x7f) return stop(t, 3, "URL rejected: Malformed input to a URL function", .{});
    if (std.mem.indexOfScalar(u8, url, '#')) |i| url = url[0..i];
    const scheme_end = std.mem.indexOf(u8, url, "://");
    const scheme = if (scheme_end) |i| url[0..i] else "http";
    for (scheme) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "+-.", c) == null)
        return stop(t, 3, "URL rejected: Malformed input to a URL function", .{});
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https"))
        return stop(t, 1, "Protocol \"{s}\" not supported", .{scheme});
    const rest = if (scheme_end) |i| url[i + 3 ..] else url;
    const path_start = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
    var host = rest[0..path_start];
    if (std.mem.lastIndexOfScalar(u8, host, '@')) |i| {
        if (user.* == null) {
            const text = core.arena.dupe(u8, host[0..i]) catch core.oom();
            const plain = std.Uri.percentDecodeInPlace(text);
            user.* = if (std.mem.indexOfScalar(u8, text[0..i], ':') == null) std.mem.concat(core.arena, u8, &.{ plain, ":" }) catch core.oom() else plain;
        }
        host = host[i + 1 ..];
    }
    if (host.len == 0 or host[0] == ':') return stop(t, 3, "URL rejected: No host part in the URL", .{});
    const v6 = host[0] == '[';
    if (v6 and std.mem.indexOfScalar(u8, host, '%') != null) return stop(t, 3, "an IPv6 address with a zone is not supported", .{});
    if (!opt.literal and ((!v6 and std.mem.indexOfAny(u8, host, "{}[]") != null) or std.mem.indexOfAny(u8, rest[path_start..], "{}[]") != null))
        return stop(t, 3, "zcurl does not expand {{}} and [] in a URL; use -g to take them as they are", .{});

    var b: std.ArrayListUnmanaged(u8) = .empty;
    const w = struct {
        fn put(l: *std.ArrayListUnmanaged(u8), parts: []const []const u8) void {
            for (parts) |p| l.appendSlice(core.arena, p) catch core.oom();
        }
    };
    w.put(&b, &.{ scheme, "://", host });
    const tail = rest[path_start..];
    if (tail.len == 0 or tail[0] == '?') w.put(&b, &.{"/"});
    const query = std.mem.indexOfScalar(u8, tail, '?');
    w.put(&b, &.{tail[0 .. query orelse tail.len]});
    // A file for a directory gets its own name there.
    if (upload) |f| if (b.items[b.items.len - 1] == '/' and !std.mem.eql(u8, f, "-")) {
        const name = if (std.mem.lastIndexOfScalar(u8, f, '/')) |i| f[i + 1 ..] else f;
        options.encode(&b, name, false);
    };
    if (query) |q| w.put(&b, &.{tail[q..]});
    if (opt.query) if (opt.data) |d| w.put(&b, &.{ if (query == null) "?" else "&", d.items });
    t.url = b.items;
    const uri = std.Uri.parse(t.url) catch return stop(t, 3, "URL rejected: Malformed input to a URL function", .{});
    if (uri.port) |p| if (p == 0) return stop(t, 3, "URL rejected: Port number was not a decimal number between 0 and 65535", .{});
    return uri;
}

/// Use the certificates that the user names, by --cacert or by curl's variables.
fn trust(client: *Client, t: *Transfer) Stop!void {
    if (client.client.now != null) return;
    const file = opt.ca_file orelse for ([_][]const u8{ "CURL_CA_BUNDLE", "SSL_CERT_FILE" }) |k| {
        if (core.getenv(k)) |v| if (v.len > 0) break v;
    } else return;
    const pem = options.read(file) catch |e| return stop(t, 77, "error setting certificate file: {s}: {s}", .{ file, options.why(e) });
    client.setCaBundlePem(pem) catch |e| return stop(t, 77, "error setting certificate file: {s}: {s}", .{ file, @errorName(e) });
}

// ── The transfer ────────────────────────────────────────────────────────────

/// Try once. The outcome is in `t`; the error, if it was one of the network's, is
/// returned too.
fn attempt(client: *Client, t: *Transfer, headers: []const std.http.Header, body: Body) ?anyerror {
    t.start = sys.now(.mono);
    defer t.total = since(t.start);
    if (opt.verbose) showRequest(t, headers);
    const receiver: Client.Receiver = .{ .ctx = t, .head = onHead, .redirect = onRedirect };
    const how: Client.RequestOptions = .{
        .decode_body = opt.compressed,
        .max_stream_size = opt.max_size orelse std.math.maxInt(u64),
        .timeout_ns = opt.timeout_ns,
        .connect_timeout_ns = opt.connect_timeout_ns,
        // Like curl, wait for a slow server for as long as --max-time allows.
        .send_stall_ns = 0,
        .max_redirects = if (opt.follow) opt.max_redirects else 0,
    };
    const result = switch (body) {
        .none => client.requestStream(t.method, t.url, headers, null, receiver, how),
        .bytes => |b| client.requestStream(t.method, t.url, headers, b, receiver, how),
        .file => |f| client.requestStreamFrom(t.method, t.url, headers, .{ .length = f.size, .ctx = f, .open = File.rewind }, receiver, how),
    };
    if (result) |_| {} else |e| {
        explain(t, e);
        // The redirects that led here were answers too.
        if (!t.got_head and t.earlier.items.len > 0 and again(t, e) == null) leftover(t);
        return e;
    }
    switch (t.refused) {
        .status => t.fail(22, "The requested URL returned error: {d}", .{t.status}),
        .redirects => t.fail(47, "Maximum (0) redirects followed", .{}),
        .size => t.fail(63, "Maximum file size exceeded", .{}),
        .again => return null,
        // Already explained.
        .sink, .dump => return null,
        .no => {},
    }
    // http_sentinel does not follow a redirect that came before all data was sent.
    if (opt.follow and client.last_outcome.body_cut and t.exit == 0) switch (t.status) {
        301, 302, 303, 307, 308 => t.fail(55, "the server sent a redirect before it had all the data; it was not followed", .{}),
        else => {},
    };
    if (t.refused == .size or t.refused == .redirects) return null;
    if (t.refused == .status and !(opt.include or opt.head)) return null;
    if (t.sink.temp != null and t.exit != 0) return null;
    t.sink.finish() catch {
        t.fail(23, "cannot write {s}: {s}", .{ if (t.path.len > 0) t.path else "the output", t.sink.reason() });
        return null;
    };
    if (opt.fail_with_body and t.status >= 400) t.fail(22, "The requested URL returned error: {d}", .{t.status});
    return null;
}

/// What came before the body. Decides whether the body is wanted, and where.
fn onHead(r: *const Client.ResponseHead, ctx: ?*anyopaque) ?*std.Io.Writer {
    const t: *Transfer = @ptrCast(@alignCast(ctx));
    t.got_head = true;
    t.first_byte = since(t.start);
    t.status = @intFromEnum(r.status);
    t.redirects = r.redirects;
    t.final_url = core.dupe(r.url);
    const own = core.alloc(std.http.Header, r.headers.len);
    for (r.headers, own) |h, *o| o.* = .{ .name = core.dupe(h.name), .value = core.dupe(h.value) };
    t.headers = own;
    t.version = if (std.mem.startsWith(u8, r.bytes, "HTTP/1.0")) "1.0" else "1.1";
    if (opt.verbose) showHead(r.bytes);

    if (mayRetry(t)) switch (t.status) {
        408, 429, 500, 502, 503, 504 => {
            t.refused = .again;
            return null;
        },
        else => {},
    };
    t.earlier.appendSlice(core.arena, r.bytes) catch core.oom();
    if (opt.dump) |f| dump(t, f) catch return null;
    if (opt.follow and opt.max_redirects == 0 and t.header("location") != null) switch (t.status) {
        301, 302, 303, 307, 308 => {
            t.refused = .redirects;
            return null;
        },
        else => {},
    };
    if (opt.max_size) |max| if (r.has_body) if (t.header("content-length")) |v| {
        if ((std.fmt.parseInt(u64, v, 10) catch 0) > max) {
            t.refused = .size;
            return null;
        }
    };
    const failed = opt.fail and !opt.fail_with_body and t.status >= 400;
    if (failed) t.refused = .status;
    const heads = opt.include or opt.head;
    if (failed and !heads) return null;
    open(t) catch |e| {
        t.refused = .sink;
        t.fail(23, "cannot write {s}: {s}", .{ t.path, sinks.message(e) });
        return null;
    };
    if (heads) {
        t.sink.writer.writeAll(t.earlier.items) catch {
            t.refused = .sink;
            t.fail(23, "cannot write {s}: {s}", .{ if (t.path.len > 0) t.path else "the output", t.sink.reason() });
            return null;
        };
        t.head_len = t.earlier.items.len;
    }
    return if (failed) null else &t.sink.writer;
}

/// The head of a redirect, before it is followed or refused.
fn onRedirect(r: *const Client.ResponseHead, ctx: ?*anyopaque) void {
    const t: *Transfer = @ptrCast(@alignCast(ctx));
    t.status = @intFromEnum(r.status);
    t.redirects = r.redirects;
    t.final_url = core.dupe(r.url);
    t.earlier.appendSlice(core.arena, r.bytes) catch core.oom();
    if (opt.verbose) showHead(r.bytes);
}

/// Write the heads of a transfer that ended before its last answer came.
fn leftover(t: *Transfer) void {
    if (opt.dump) |f| dump(t, f) catch {};
    if ((opt.include or opt.head) and t.place == .stdout) {
        core.out.write(t.earlier.items);
        core.out.flush();
    }
}

fn open(t: *Transfer) sinks.Error!void {
    switch (t.place) {
        .stdout => {
            t.sink = .stdout(opt.places.items.len > t.number);
            return;
        },
        .file => |f| t.path = f,
        .remote_name => {
            // The URL that was asked for decides, not the one that a server sent us to.
            const url = t.url[0 .. std.mem.indexOfScalar(u8, t.url, '?') orelse t.url.len];
            t.path = url[std.mem.lastIndexOfScalar(u8, url, '/').? + 1 ..];
            if (t.path.len == 0) {
                t.path = "curl_response";
                if (!opt.silent) core.errOut().print("Warning: No remote file name, uses \"{s}\"\n", .{t.path});
            }
            if (std.mem.eql(u8, t.path, ".") or std.mem.eql(u8, t.path, "..")) return error.Directory;
        },
    }
    if (opt.create_dirs) {
        var i: usize = 1;
        while (std.mem.indexOfScalarPos(u8, t.path, i, '/')) |n| : (i = n + 1)
            sys.mkdirAt(sys.cwd, t.path[0..n], 0o750) catch |e| if (e != error.EEXIST) return e;
    }
    t.sink = try .file(t.path);
}

/// The heads of all URLs so far, for one file.
var dumped: std.ArrayListUnmanaged(u8) = .empty;

fn dump(t: *Transfer, path: []const u8) error{Stop}!void {
    const to_stdout = std.mem.eql(u8, path, "-");
    if (to_stdout) dumped.clearRetainingCapacity();
    dumped.appendSlice(core.arena, t.earlier.items) catch core.oom();
    var s: Sink = if (to_stdout) .stdout(true) else Sink.file(path) catch |e| {
        t.refused = .dump;
        return stop(t, 23, "cannot write {s}: {s}", .{ path, sinks.message(e) });
    };
    defer s.close();
    s.writer.writeAll(dumped.items) catch {};
    s.finish() catch {};
    if (s.err) |_| {
        t.refused = .dump;
        return stop(t, 23, "cannot write {s}: {s}", .{ path, s.reason() });
    }
}

fn since(t: sys.Time) u64 {
    const n = sys.now(.mono);
    const d = (@as(i128, n.sec) - t.sec) * std.time.ns_per_s + n.nsec - t.nsec;
    return std.math.cast(u64, d) orelse 0;
}

/// Turn an error of http_sentinel into curl's exit status and a sentence.
fn explain(t: *Transfer, e: anyerror) void {
    const uri = std.Uri.parse(t.url) catch unreachable;
    const host = if (uri.host) |h| switch (h) {
        inline else => |s| std.mem.trim(u8, s, "[]"),
    } else "";
    const port = uri.port orelse @as(u16, if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80);
    const ms = since(t.start) / std.time.ns_per_ms;
    // Which host it was is not known once a redirect has been followed.
    const at = if (opt.follow) " or a host it redirects to" else "";
    switch (e) {
        error.WriteFailed => if (t.sink.err != null)
            t.fail(23, "cannot write {s}: {s}", .{ if (t.path.len > 0) t.path else "the output", t.sink.reason() })
        else
            t.fail(55, "Send failure: the server closed the connection", .{}),
        error.UnknownHostName, error.NameServerFailure, error.NoAddressReturned, error.ResolvConfParseFailed, error.InvalidDnsARecord, error.InvalidDnsAAAARecord, error.InvalidDnsCnameRecord, error.DetectingNetworkConfigurationFailed => t.fail(6, "Could not resolve host: {s}{s}", .{ host, at }),
        error.InvalidHostName, error.NameTooLong => t.fail(3, "URL rejected: Bad hostname", .{}),
        error.ConnectionRefused, error.HostUnreachable, error.NetworkUnreachable, error.NetworkDown, error.AddressUnavailable, error.AddressFamilyUnsupported => t.fail(7, "Failed to connect to {s} port {d}{s} after {d} ms: {s}", .{
            host, port, at, ms, if (e == error.ConnectionRefused) "Could not connect to server" else "No route to host",
        }),
        error.Timeout => t.fail(28, "{s} timed out after {d} milliseconds with {d} bytes received", .{ if (t.got_head) "Operation" else "Connection", ms, t.received() }),
        error.ConnectTimeout => t.fail(28, "Connection timed out after {d} milliseconds", .{ms}),
        error.BodyUnavailable, error.BodyReadFailed => t.fail(26, "Failed to read the data to send", .{}),
        error.BodyTooShort => t.fail(26, "the file to send became shorter while it was sent", .{}),
        error.ConnectionResetByPeer, error.ReadFailed, error.HttpChunkInvalid => t.fail(56, "Recv failure: {s}", .{if (e == error.HttpChunkInvalid) "invalid chunk size" else "the connection broke"}),
        error.CertificateHostMismatch => t.fail(60, "SSL: the certificate is not for host name '{s}'{s}", .{ host, at }),
        error.CertificateExpired => t.fail(60, "SSL certificate problem: certificate has expired", .{}),
        error.CertificateNotYetValid => t.fail(60, "SSL certificate problem: certificate is not yet valid", .{}),
        error.CertificateNotTrusted => t.fail(60, "SSL certificate problem: it is self-signed or from an unknown issuer; --cacert FILE trusts the certificates in FILE", .{}),
        error.CertificateInvalid => t.fail(60, "SSL certificate problem: the certificate is damaged or of an unknown kind", .{}),
        error.TlsInitializationFailed => t.fail(35, "TLS connect error: {s}:{d}{s} did not agree on a connection", .{ host, port, at }),
        error.CertificateBundleLoadFailure => t.fail(77, "cannot read the system's trusted certificates; name a file with --cacert", .{}),
        error.TooManyRedirects => t.fail(47, "Maximum ({d}) redirects followed", .{opt.max_redirects}),
        error.InsecureRedirect => t.fail(1, "Protocol \"http\" disabled: a redirect from https to http is not followed", .{}),
        error.UnsupportedUriScheme => t.fail(1, "Protocol not supported: a redirect leads to something other than http or https", .{}),
        error.SsrfBlocked => t.fail(7, "{s} refused", .{if (opt.public_only) "an address that is not public was" else "a redirect to a private address was"}),
        error.HttpRedirectLocationInvalid => t.fail(3, "URL rejected: the server sent a redirect to a malformed URL", .{}),
        error.HttpConnectionClosing => t.fail(52, "Empty reply from server", .{}),
        error.IncompleteBody, error.HttpChunkTruncated => t.fail(18, "end of response with data missing, {d} bytes received", .{t.received()}),
        error.CorruptBody, error.HttpContentEncodingUnsupported, error.HttpTransferEncodingUnsupported => t.fail(61, "{s}", .{if (e == error.CorruptBody) "the compressed data is damaged" else "Unrecognized content encoding type. zcurl understands deflate, gzip content encodings."}),
        error.StreamTooLong => t.fail(63, "Maximum file size exceeded", .{}),
        error.HttpHeadersInvalid, error.HttpHeadersOversize, error.HttpRequestTruncated, error.TooManyInterimResponses => t.fail(8, "Weird server reply: {s}", .{if (e == error.HttpHeadersOversize) "the headers are too long" else "the headers cannot be understood"}),
        error.InvalidHeader => t.fail(2, "a header contains characters that are not allowed", .{}),
        error.OutOfMemory => t.fail(27, "Out of memory", .{}),
        else => t.fail(if (t.got_head) 56 else 7, "The transfer failed: {s}", .{@errorName(e)}),
    }
}

// ── Verbose ─────────────────────────────────────────────────────────────────

fn showRequest(t: *const Transfer, headers: []const std.http.Header) void {
    const w = core.errOut();
    w.print("> {s} {s}\n", .{ @tagName(t.method), t.url });
    for (headers) |h| {
        const secret = std.ascii.eqlIgnoreCase(h.name, "authorization") or std.ascii.eqlIgnoreCase(h.name, "cookie");
        w.print("> {s}: {s}\n", .{ h.name, if (secret) "[not shown]" else h.value });
    }
    w.print(">\n", .{});
}

fn showHead(bytes: []const u8) void {
    var it = std.mem.splitSequence(u8, std.mem.trimEnd(u8, bytes, "\r\n"), "\r\n");
    while (it.next()) |l| core.errOut().print("< {s}\n", .{l});
    core.errOut().print("<\n", .{});
}

test {
    _ = options;
    _ = writeout;
}
