//! The command line: curl's option names and rules, for the options that zcurl has.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const Header = struct {
    name: []const u8,
    value: []const u8 = "",
    /// Do not send this header, though it would be by default.
    drop: bool = false,
};

/// Where a body goes.
pub const Place = union(enum) { stdout, remote_name, file: []const u8 };

/// One field of a form.
pub const Field = struct {
    name: []const u8,
    data: []const u8 = "",
    filename: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
};

pub const Schemes = struct {
    http: bool = true,
    https: bool = true,

    pub fn has(s: Schemes, scheme: []const u8) bool {
        return if (std.ascii.eqlIgnoreCase(scheme, "https")) s.https else s.http;
    }
};

pub const Options = struct {
    urls: std.ArrayListUnmanaged([]const u8) = .empty,
    /// The n-th belongs to the n-th URL.
    places: std.ArrayListUnmanaged(Place) = .empty,
    uploads: std.ArrayListUnmanaged([]const u8) = .empty,
    headers: std.ArrayListUnmanaged(Header) = .empty,
    method: ?[]const u8 = null,
    data: ?std.ArrayListUnmanaged(u8) = null,
    /// A file that is all of the data, and too large to be read beforehand.
    data_file: ?[]const u8 = null,
    form: std.ArrayListUnmanaged(Field) = .empty,
    /// The data came from --json.
    json: bool = false,
    query: bool = false,
    head: bool = false,
    include: bool = false,
    dump: ?[]const u8 = null,
    follow: bool = false,
    max_redirects: u8 = 50,
    fail: bool = false,
    fail_with_body: bool = false,
    fail_early: bool = false,
    silent: bool = false,
    show_error: bool = false,
    verbose: bool = false,
    compressed: bool = false,
    literal: bool = false,
    public_only: bool = false,
    create_dirs: bool = false,
    no_proxy: bool = false,
    user: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    write_out: []const u8 = "",
    timeout_ns: u64 = 0,
    connect_timeout_ns: u64 = 0,
    max_size: ?u64 = null,
    retries: u64 = 0,
    /// Null: one second, twice as long each time.
    retry_delay_ns: ?u64 = null,
    retry_max_ns: u64 = 0,
    retry_refused: bool = false,
    retry_all: bool = false,
    ca_file: ?[]const u8 = null,
    schemes: Schemes = .{},
    redirect_schemes: Schemes = .{},

    /// Whether messages about failures are wanted.
    pub fn loud(o: *const Options) bool {
        return !o.silent or o.show_error;
    }
};

const Id = enum {
    // Without a value.
    get,
    head,
    include,
    location,
    fail,
    fail_with_body,
    fail_early,
    silent,
    show_error,
    verbose,
    compressed,
    globoff,
    remote_name,
    public_only,
    create_dirs,
    retry_connrefused,
    retry_all_errors,
    help,
    version,
    nothing,
    // With one.
    request,
    header,
    data,
    data_raw,
    data_binary,
    data_urlencode,
    json,
    form,
    form_string,
    output,
    upload,
    dump_header,
    max_redirs,
    user,
    user_agent,
    referer,
    cookie,
    range,
    write_out,
    max_time,
    connect_timeout,
    max_filesize,
    retry,
    retry_delay,
    retry_max_time,
    cacert,
    proto,
    proto_redir,
    url,
    noproxy,
    // Known to curl, and refused here with a reason.
    refused,

    fn takesValue(id: Id) bool {
        return @intFromEnum(id) >= @intFromEnum(Id.request) and id != .refused;
    }
};

const Option = struct { u8, []const u8, Id };

const table = [_]Option{
    .{ 'G', "get", .get },
    .{ 'I', "head", .head },
    .{ 'i', "include", .include },
    .{ 0, "show-headers", .include },
    .{ 'L', "location", .location },
    .{ 'f', "fail", .fail },
    .{ 0, "fail-with-body", .fail_with_body },
    .{ 0, "fail-early", .fail_early },
    .{ 's', "silent", .silent },
    .{ 'S', "show-error", .show_error },
    .{ 'v', "verbose", .verbose },
    .{ 0, "compressed", .compressed },
    .{ 'g', "globoff", .globoff },
    .{ 'O', "remote-name", .remote_name },
    .{ 0, "public-only", .public_only },
    .{ 0, "create-dirs", .create_dirs },
    .{ 0, "retry-connrefused", .retry_connrefused },
    .{ 0, "retry-all-errors", .retry_all_errors },
    .{ 'h', "help", .help },
    .{ 'V', "version", .version },
    // What these ask for is how zcurl always works.
    .{ 'N', "no-buffer", .nothing },
    .{ '#', "progress-bar", .nothing },
    .{ 0, "no-progress-meter", .nothing },
    .{ 0, "http1.1", .nothing },
    .{ '1', "tlsv1", .nothing },
    .{ 0, "tlsv1.0", .nothing },
    .{ 0, "tlsv1.1", .nothing },
    .{ 0, "tlsv1.2", .nothing },
    .{ 0, "remove-on-error", .nothing },
    .{ 0, "path-as-is", .nothing },
    .{ 'q', "disable", .nothing },
    .{ 'X', "request", .request },
    .{ 'H', "header", .header },
    .{ 'd', "data", .data },
    .{ 0, "data-ascii", .data },
    .{ 0, "data-raw", .data_raw },
    .{ 0, "data-binary", .data_binary },
    .{ 0, "data-urlencode", .data_urlencode },
    .{ 0, "json", .json },
    .{ 'F', "form", .form },
    .{ 0, "form-string", .form_string },
    .{ 'o', "output", .output },
    .{ 'T', "upload-file", .upload },
    .{ 'D', "dump-header", .dump_header },
    .{ 0, "max-redirs", .max_redirs },
    .{ 'u', "user", .user },
    .{ 'A', "user-agent", .user_agent },
    .{ 'e', "referer", .referer },
    .{ 'b', "cookie", .cookie },
    .{ 'r', "range", .range },
    .{ 'w', "write-out", .write_out },
    .{ 'm', "max-time", .max_time },
    .{ 0, "connect-timeout", .connect_timeout },
    .{ 0, "max-filesize", .max_filesize },
    .{ 0, "retry", .retry },
    .{ 0, "retry-delay", .retry_delay },
    .{ 0, "retry-max-time", .retry_max_time },
    .{ 0, "cacert", .cacert },
    .{ 0, "proto", .proto },
    .{ 0, "proto-redir", .proto_redir },
    .{ 0, "url", .url },
    .{ 0, "noproxy", .noproxy },
    .{ 'k', "insecure", .refused },
    .{ 0, "location-trusted", .refused },
    .{ 0, "tlsv1.3", .refused },
    .{ 0, "tls-max", .refused },
    .{ 'x', "proxy", .refused },
    .{ 'K', "config", .refused },
    .{ 'c', "cookie-jar", .refused },
    .{ 'n', "netrc", .refused },
    .{ 'E', "cert", .refused },
    .{ 0, "key", .refused },
    .{ 0, "capath", .refused },
    .{ 'J', "remote-header-name", .refused },
    .{ 'R', "remote-time", .refused },
    .{ 'C', "continue-at", .refused },
    .{ 'Z', "parallel", .refused },
    .{ ':', "next", .refused },
    .{ '4', "ipv4", .refused },
    .{ '6', "ipv6", .refused },
    .{ '0', "http1.0", .refused },
    .{ 0, "http2", .refused },
    .{ 0, "http3", .refused },
    .{ 0, "resolve", .refused },
    .{ 0, "connect-to", .refused },
    .{ 0, "interface", .refused },
    .{ 0, "unix-socket", .refused },
    .{ 0, "limit-rate", .refused },
    .{ 0, "digest", .refused },
    .{ 0, "negotiate", .refused },
    .{ 0, "oauth2-bearer", .refused },
};

/// Why an option of curl's is not here, where there is more to say than that.
fn reason(long: []const u8) []const u8 {
    const reasons = [_][2][]const u8{
        .{ "insecure", "certificates are always checked; trust a private one with --cacert FILE" },
        .{ "location-trusted", "passwords, cookies and own headers never follow a redirect to another host" },
        .{ "tlsv1.3", "zcurl cannot keep to TLS 1.3; it uses 1.3 or 1.2, whichever the server has" },
        .{ "proxy", "proxies are not supported" },
        .{ "oauth2-bearer", "not supported; use -H 'Authorization: Bearer ...'" },
        .{ "remote-header-name", "not supported; a server does not choose where files go" },
    };
    for (reasons) |r| if (std.mem.eql(u8, r[0], long)) return r[1];
    return "not supported";
}

fn hint() noreturn {
    core.errOut().print("{s}: try '{s} --help' for more information\n", .{ core.name, core.name });
    core.exit(2);
}

pub fn usage(comptime fmt: []const u8, args: anytype) noreturn {
    core.warn(fmt, args);
    hint();
}

/// Read the arguments. Whatever is wrong with them ends the program.
pub fn parse(o: *Options, args: []const []const u8) void {
    if (args.len == 0) hint();
    var i: usize = 0;
    var operands = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (operands or a.len < 2 or a[0] != '-') {
            put(&o.urls, a);
        } else if (std.mem.eql(u8, a, "--")) {
            operands = true;
        } else if (a[1] == '-') {
            const no = std.mem.startsWith(u8, a, "--no-");
            const id, const long = find(a[2..]) orelse if (no) find(a[5..]) orelse unknown(a) else unknown(a);
            if (id == .refused) refuse(a, long);
            const off = no and !std.mem.eql(u8, long, a[2..]);
            if (!id.takesValue()) flag(o, id, !off) else {
                if (off) unknown(a);
                i += 1;
                if (i == args.len) usage("option {s}: requires parameter", .{a});
                value(o, id, a, args[i]);
            }
        } else {
            var k: usize = 1;
            while (k < a.len) : (k += 1) {
                const opt = [2]u8{ '-', a[k] };
                const id, const long = findShort(a[k]) orelse unknown(&opt);
                if (id == .refused) refuse(&opt, long);
                if (!id.takesValue()) {
                    flag(o, id, true);
                    continue;
                }
                if (k + 1 < a.len) {
                    value(o, id, &opt, a[k + 1 ..]);
                } else {
                    i += 1;
                    if (i == args.len) usage("option {s}: requires parameter", .{&opt});
                    value(o, id, &opt, args[i]);
                }
                break;
            }
        }
    }
    if (o.urls.items.len == 0) usage("(2) no URL specified", .{});
}

fn unknown(a: []const u8) noreturn {
    usage("option {s}: is unknown", .{a});
}

fn refuse(a: []const u8, long: []const u8) noreturn {
    usage("option {s}: {s}", .{ a, reason(long) });
}

fn find(long: []const u8) ?struct { Id, []const u8 } {
    for (table) |t| if (std.mem.eql(u8, t[1], long)) return .{ t[2], t[1] };
    return null;
}

fn findShort(c: u8) ?struct { Id, []const u8 } {
    for (table) |t| if (t[0] == c and c != 0) return .{ t[2], t[1] };
    return null;
}

fn put(list: anytype, item: anytype) void {
    list.append(core.arena, item) catch core.oom();
}

fn flag(o: *Options, id: Id, on: bool) void {
    switch (id) {
        .get => o.query = on,
        .head => o.head = on,
        .include => o.include = on,
        .location => o.follow = on,
        .fail => o.fail = on,
        .fail_with_body => o.fail_with_body = on,
        .fail_early => o.fail_early = on,
        .silent => o.silent = on,
        .show_error => o.show_error = on,
        .verbose => o.verbose = on,
        .compressed => o.compressed = on,
        .globoff => o.literal = on,
        .remote_name => if (on) put(&o.places, @as(Place, .remote_name)),
        .public_only => o.public_only = on,
        .create_dirs => o.create_dirs = on,
        .retry_connrefused => o.retry_refused = on,
        .retry_all_errors => o.retry_all = on,
        .help => core.help(),
        .version => core.version(),
        else => {},
    }
}

fn value(o: *Options, id: Id, opt: []const u8, v: []const u8) void {
    switch (id) {
        .request => o.method = v,
        .header => if (v.len > 0 and v[0] == '@') {
            var lines = std.mem.splitScalar(u8, contents(opt, v[1..]), '\n');
            while (lines.next()) |l| header(o, std.mem.trimEnd(u8, l, "\r"));
        } else header(o, v),
        .data => if (v.len > 0 and v[0] == '@') {
            // Line ends are no part of form data that was put into a file.
            const text = contents(opt, v[1..]);
            var n: usize = 0;
            for (text) |c| if (c != '\r' and c != '\n' and c != 0) {
                text[n] = c;
                n += 1;
            };
            data(o, text[0..n], "&");
        } else data(o, v, "&"),
        .data_raw => data(o, v, "&"),
        .data_binary => if (o.data == null and o.data_file == null and v.len > 1 and v[0] == '@' and isLarge(v[1..])) {
            o.data_file = v[1..];
        } else data(o, if (v.len > 0 and v[0] == '@') contents(opt, v[1..]) else v, "&"),
        .data_urlencode => {
            const at = std.mem.indexOfAny(u8, v, "=@");
            const name = v[0 .. at orelse 0];
            const text = if (at) |n| (if (v[n] == '@') contents(opt, v[n + 1 ..]) else v[n + 1 ..]) else v;
            var b: std.ArrayListUnmanaged(u8) = .empty;
            if (name.len > 0) add(&b, &.{ name, "=" });
            encode(&b, text, true);
            data(o, b.items, "&");
        },
        .json => {
            o.json = true;
            data(o, if (v.len > 0 and v[0] == '@') contents(opt, v[1..]) else v, "");
        },
        .form => field(o, opt, v),
        .form_string => {
            const at = std.mem.indexOfScalar(u8, v, '=') orelse usage("option {s}: is badly used here", .{opt});
            put(&o.form, Field{ .name = v[0..at], .data = v[at + 1 ..] });
        },
        .output => put(&o.places, @as(Place, if (std.mem.eql(u8, v, "-")) .stdout else .{ .file = v })),
        .upload => put(&o.uploads, v),
        .dump_header => o.dump = v,
        .max_redirs => o.max_redirects = if (std.mem.eql(u8, v, "-1")) 255 else @intCast(@min(255, number(opt, v))),
        .user => {
            if (std.mem.indexOfScalar(u8, v, ':') == null) usage("option {s}: needs NAME:PASSWORD; zcurl does not ask for one", .{opt});
            o.user = core.dupe(v);
            // Other users can see the arguments of a program for as long as it runs.
            @memset(@constCast(v), ' ');
        },
        .user_agent => o.agent = v,
        .referer => put(&o.headers, Header{ .name = "Referer", .value = v }),
        .cookie => {
            if (std.mem.indexOfScalar(u8, v, '=') == null) usage("option {s}: needs NAME=VALUE; cookie files are not supported", .{opt});
            put(&o.headers, Header{ .name = "Cookie", .value = v });
        },
        .range => put(&o.headers, Header{ .name = "Range", .value = concat(&.{ "bytes=", v }) }),
        .write_out => o.write_out = if (v.len > 0 and v[0] == '@') contents(opt, v[1..]) else v,
        .max_time => o.timeout_ns = seconds(opt, v),
        .connect_timeout => o.connect_timeout_ns = seconds(opt, v),
        .max_filesize => o.max_size = size(opt, v),
        .retry => o.retries = number(opt, v),
        .retry_delay => {
            const ns = seconds(opt, v);
            o.retry_delay_ns = if (ns == 0) null else ns;
        },
        .retry_max_time => o.retry_max_ns = seconds(opt, v),
        .cacert => o.ca_file = v,
        .proto => o.schemes = schemes(v),
        .proto_redir => o.redirect_schemes = schemes(v),
        .url => put(&o.urls, v),
        .noproxy => o.no_proxy = true,
        else => unreachable,
    }
}

/// "Name: value", or "Name:" to take a default header away, or "Name;" to send an
/// empty one. curl passes over a line that is none of these.
fn header(o: *Options, line: []const u8) void {
    const at = std.mem.indexOfAny(u8, line, ":;") orelse return;
    const v = std.mem.trim(u8, line[at + 1 ..], " \t");
    if (line[at] == ';') {
        if (v.len == 0) put(&o.headers, Header{ .name = line[0..at] });
        return;
    }
    put(&o.headers, Header{ .name = line[0..at], .value = v, .drop = v.len == 0 });
}

/// Read a large file into memory after all, to join it with something else.
pub fn gather(o: *Options) void {
    const path = o.data_file orelse return;
    o.data_file = null;
    o.data = .empty;
    add(&o.data.?, &.{contents("--data-binary", path)});
}

/// "name=text", "name=@file" to send a file, or "name=<file" for its contents alone,
/// then any of ";type=..." and ";filename=...".
fn field(o: *Options, opt: []const u8, v: []const u8) void {
    const at = std.mem.indexOfScalar(u8, v, '=') orelse usage("option {s}: is badly used here", .{opt});
    var f: Field = .{ .name = v[0..at] };
    var rest = v[at + 1 ..];
    const kind: u8 = if (rest.len > 0 and (rest[0] == '@' or rest[0] == '<')) rest[0] else 0;
    if (kind != 0) rest = rest[1..];
    rest = std.mem.trimStart(u8, rest, " \t");
    const text = word(&rest);
    while (rest.len > 0) {
        rest = std.mem.trimStart(u8, rest[1..], " ");
        const start = rest;
        if (std.mem.startsWith(u8, rest, "type=")) {
            rest = rest["type=".len..];
            f.content_type = word(&rest);
            // A type may have parameters of its own, such as "text/plain; charset=x".
            while (rest.len > 0 and !named(rest)) {
                rest = rest[1..];
                _ = word(&rest);
                f.content_type = start["type=".len .. start.len - rest.len];
            }
        } else if (std.mem.startsWith(u8, rest, "filename=")) {
            rest = rest["filename=".len..];
            f.filename = word(&rest);
        } else usage("option {s}: ';{s}' is not understood; --form-string takes any text as it is", .{ opt, start });
    }
    if (kind == 0) {
        f.data = text;
    } else {
        f.data = contents(opt, text);
        if (kind == '@') {
            const leaf = if (std.mem.lastIndexOfScalar(u8, text, '/')) |i| text[i + 1 ..] else text;
            if (f.filename == null) f.filename = leaf;
            if (f.content_type == null and !std.mem.eql(u8, text, "-")) f.content_type = typeOf(f.filename.?);
        }
    }
    put(&o.form, f);
}

/// Whether what follows a ";" is one of the attributes that `field` knows.
fn named(rest: []const u8) bool {
    const s = std.mem.trimStart(u8, rest[1..], " ");
    return std.mem.startsWith(u8, s, "type=") or std.mem.startsWith(u8, s, "filename=");
}

/// Everything up to the next ";", which quotes can protect. Moves `rest` there.
fn word(rest: *[]const u8) []const u8 {
    const s = rest.*;
    if (s.len > 0 and s[0] == '"') {
        const b = core.alloc(u8, s.len);
        var n: usize = 0;
        var i: usize = 1;
        while (i < s.len and s[i] != '"') : (i += 1) {
            if (s[i] == '\\' and i + 1 < s.len and (s[i + 1] == '"' or s[i + 1] == '\\')) i += 1;
            b[n] = s[i];
            n += 1;
        }
        // Without a second quote the first is an ordinary character.
        if (i < s.len and (i + 1 == s.len or s[i + 1] == ';')) {
            rest.* = s[i + 1 ..];
            return b[0..n];
        }
    }
    const end = std.mem.indexOfScalar(u8, s, ';') orelse s.len;
    rest.* = s[end..];
    return s[0..end];
}

/// The types that curl knows by the end of a file's name.
fn typeOf(name: []const u8) []const u8 {
    const types = [_][2][]const u8{
        .{ ".gif", "image/gif" },       .{ ".jpg", "image/jpeg" },      .{ ".jpeg", "image/jpeg" }, .{ ".png", "image/png" },
        .{ ".svg", "image/svg+xml" },   .{ ".txt", "text/plain" },      .{ ".htm", "text/html" },   .{ ".html", "text/html" },
        .{ ".pdf", "application/pdf" }, .{ ".xml", "application/xml" },
    };
    for (types) |t| if (std.ascii.endsWithIgnoreCase(name, t[0])) return t[1];
    return "application/octet-stream";
}

fn data(o: *Options, d: []const u8, between: []const u8) void {
    gather(o);
    if (o.data == null) o.data = .empty else add(&o.data.?, &.{between});
    add(&o.data.?, &.{d});
}

fn add(b: *std.ArrayListUnmanaged(u8), parts: []const []const u8) void {
    for (parts) |p| b.appendSlice(core.arena, p) catch core.oom();
}

fn concat(parts: []const []const u8) []const u8 {
    return std.mem.concat(core.arena, u8, parts) catch core.oom();
}

/// RFC 3986 percent-encoding of everything that is not unreserved.
pub fn encode(b: *std.ArrayListUnmanaged(u8), s: []const u8, plus: bool) void {
    for (s) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~' => add(b, &.{&.{c}}),
        else => if (c == ' ' and plus) add(b, &.{"+"}) else add(b, &.{&.{ '%', "0123456789ABCDEF"[c >> 4], "0123456789ABCDEF"[c & 15] }}),
    };
}

/// The most that is held in memory to be sent: pipes, forms and joined data.
const max_upload = 1 << 30;

/// Whether a file is better read while it is sent. A small one is read beforehand,
/// also because files of the kernel do not tell their true size.
pub fn isLarge(path: []const u8) bool {
    const st = sys.stat(path) catch return false;
    return st.isReg() and st.size > 1 << 20;
}

/// A file, or standard input for "-".
fn contents(opt: []const u8, path: []const u8) []u8 {
    return read(path) catch |e| {
        core.warn("Failed to open {s}: {s}", .{ path, why(e) });
        core.warn("option {s}: error encountered when reading a file", .{opt});
        core.errOut().print("{s}: try '{s} --help' for more information\n", .{ core.name, core.name });
        core.exit(26);
    };
}

pub fn read(path: []const u8) error{ TooLarge, Failed }![]u8 {
    const fd = if (std.mem.eql(u8, path, "-")) 0 else sys.open(path, .{}) catch |e| return failed(e);
    defer if (fd != 0) sys.close(fd);
    const st = sys.fstat(fd) catch |e| return failed(e);
    if (st.isReg() and st.size > max_upload) return error.TooLarge;
    const text = core.input.readAll(fd) catch |e| return failed(e);
    return if (text.len > max_upload) error.TooLarge else text;
}

var read_error: anyerror = error.EIO;

fn failed(e: anyerror) error{Failed} {
    read_error = e;
    return error.Failed;
}

pub fn why(e: error{ TooLarge, Failed }) []const u8 {
    return if (e == error.TooLarge) "larger than 1 GiB, the most that zcurl holds in memory" else core.errno.message(read_error);
}

fn number(opt: []const u8, v: []const u8) u64 {
    return std.fmt.parseInt(u32, v, 10) catch usage("option {s}: expected a proper numerical parameter", .{opt});
}

fn seconds(opt: []const u8, v: []const u8) u64 {
    for (v) |c| if (!std.ascii.isDigit(c) and c != '.') usage("option {s}: expected a proper numerical parameter", .{opt});
    const s = std.fmt.parseFloat(f64, v) catch usage("option {s}: expected a proper numerical parameter", .{opt});
    // Nothing waits for more than a century.
    return @intFromFloat(@min(s, 3e9) * 1e9);
}

fn size(opt: []const u8, v: []const u8) u64 {
    const shift: u6 = if (v.len == 0) 0 else switch (v[v.len - 1]) {
        'k', 'K' => 10,
        'm', 'M' => 20,
        'g', 'G' => 30,
        else => 0,
    };
    const n = std.fmt.parseInt(u32, v[0 .. v.len - @intFromBool(shift > 0)], 10) catch usage("option {s}: expected a proper numerical parameter", .{opt});
    return @as(u64, n) << shift;
}

/// "=https", "-http", "all,-http": as curl reads them, with the schemes zcurl has.
fn schemes(v: []const u8) Schemes {
    var s: Schemes = .{};
    var it = std.mem.tokenizeScalar(u8, v, ',');
    while (it.next()) |t| {
        const name = std.mem.trimStart(u8, t, "+-=");
        const signs = t[0 .. t.len - name.len];
        const only = std.mem.indexOfScalar(u8, signs, '=') != null;
        const on = std.mem.indexOfScalar(u8, signs, '-') == null;
        if (only) s = .{ .http = false, .https = false };
        const all = std.ascii.eqlIgnoreCase(name, "all");
        if (all or std.ascii.eqlIgnoreCase(name, "http")) s.http = on;
        if (all or std.ascii.eqlIgnoreCase(name, "https")) s.https = on;
    }
    return s;
}

const testing = std.testing;

test "lists of schemes" {
    try testing.expectEqual(Schemes{ .http = false }, schemes("=https"));
    try testing.expectEqual(Schemes{ .http = false }, schemes("-all,https"));
    try testing.expectEqual(Schemes{ .http = false }, schemes("-http"));
    try testing.expectEqual(Schemes{}, schemes("ftp"));
    try testing.expectEqual(Schemes{ .http = false, .https = false }, schemes("=ftp"));
    try testing.expectEqual(Schemes{}, schemes("=http,https"));
}

test "fields of a form" {
    core.arena = testing.allocator;
    var o: Options = .{};
    defer o.form.deinit(testing.allocator);
    field(&o, "-F", "a=b;type=text/plain; charset=x;filename=n");
    try testing.expectEqualDeep(Field{ .name = "a", .data = "b", .filename = "n", .content_type = "text/plain; charset=x" }, o.form.items[0]);
}
