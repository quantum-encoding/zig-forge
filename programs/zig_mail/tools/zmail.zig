//! zmail: read and write mail from the command line. See README.md.

const std = @import("std");
const mail = @import("zig_mail");
const Connection = @import("net.zig").Connection;

const usage =
    \\zmail: read and write Internet mail
    \\
    \\  zmail show [FILE]               the message's structure and headers, as JSON
    \\  zmail text [FILE]               the first text part, as UTF-8
    \\  zmail extract FILE DIR          save every part that has a file name into DIR
    \\  zmail write [options] < TEXT    a message, on standard output
    \\  zmail sign [options] [FILE]     the message with a DKIM signature, on standard output
    \\  zmail send [options] [FILE]     hand a message to an SMTP server
    \\  zmail imap [options]            the mailboxes on an IMAP server; with --mailbox its messages
    \\                                  (identifier, size, subject); with --uid too, that message
    \\  zmail auth [options] [FILE]     check SPF, DKIM, DMARC and ARC; prints the results field
    \\
    \\Without FILE, or with "-", the message is read from standard input.
    \\
    \\Options for write:
    \\  --from ADDR, --to LIST, --cc LIST, --subject TEXT, --message-id-domain NAME
    \\  --attach FILE     may be repeated
    \\  --utf8            UTF-8 in headers, for transports with SMTPUTF8
    \\
    \\Options for sign:
    \\  --domain NAME, --selector NAME, --key FILE    PEM, RSA or Ed25519
    \\
    \\Options for send:
    \\  --server NAME, --port N       default port 587, or 465 with --tls implicit
    \\  --address ADDR                of the server; needed, as names are not looked up
    \\  --tls starttls|implicit|none  default starttls
    \\  --ca FILE                     PEM roots instead of the system's
    \\  --user NAME, --password-file FILE
    \\  --helo NAME                   this host's name, default localhost
    \\  --from ADDR, --to ADDR        for the envelope; --to several times
    \\
    \\Options for imap:
    \\  --mailbox NAME, --uid N       reading changes nothing, not even whether it was read
    \\  --server, --port, --address, --tls, --ca, --user, --password-file
    \\                                as for send; default port 993, or 143 with --tls starttls;
    \\                                default --tls implicit, and none is not possible
    \\
    \\Options for auth:
    \\  --id NAME         this host, in the results
    \\  --zone FILE       the DNS to use: lines with a name, a type (A, AAAA, MX, PTR, TXT, CNAME)
    \\                    and a value; any other name does not exist
    \\  --ip ADDR, --helo NAME, --mail-from ADDR      for SPF, which is left out without --ip;
    \\                    without --mail-from the sender is <>
    \\
    \\Exit status: 0 done, 1 failed, 2 wrong usage.
    \\
;

const max_message = 256 << 20;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zmail: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn wrong(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zmail: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

const Context = struct {
    a: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,

    fn read(c: Context, path: []const u8) []const u8 {
        if (std.mem.eql(u8, path, "-")) {
            var buf: [4096]u8 = undefined;
            var r = std.Io.File.stdin().readerStreaming(c.io, &buf);
            return r.interface.allocRemaining(c.a, .limited(max_message)) catch |e| fail("standard input: {s}", .{@errorName(e)});
        }
        return std.Io.Dir.cwd().readFileAlloc(c.io, path, c.a, .limited(max_message)) catch |e| fail("{s}: {s}", .{ path, @errorName(e) });
    }

    fn entropy(c: *const Context) mail.Entropy {
        return .{
            .ctx = @constCast(&c.io),
            .fillFn = struct {
                fn f(ctx: ?*anyopaque, out: []u8) void {
                    const io: *const std.Io = @ptrCast(@alignCast(ctx.?));
                    // A boundary, an identifier or a nonce that can be guessed is worse than none.
                    io.randomSecure(out) catch |e| fail("no randomness: {s}", .{@errorName(e)});
                }
            }.f,
        };
    }

    fn message(c: Context, path: []const u8) mail.Message {
        return mail.Message.parse(c.a, c.read(path), .{}) catch |e| fail("{s}: {s}", .{ path, @errorName(e) });
    }
};

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    var it = try init.minimal.args.iterateAllocator(a);
    _ = it.next();
    var args: std.ArrayList([]const u8) = .empty;
    while (it.next()) |x| try args.append(a, x);
    var buf: [16384]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const c: Context = .{ .a = a, .io = init.io, .out = &stdout.interface };
    if (args.items.len == 0) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    const rest = args.items[1..];
    const command = args.items[0];
    if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help")) {
        try c.out.writeAll(usage);
    } else if (std.mem.eql(u8, command, "show")) {
        if (rest.len > 1) wrong("show takes one file", .{});
        try show(c, if (rest.len == 1) rest[0] else "-");
    } else if (std.mem.eql(u8, command, "text")) {
        if (rest.len > 1) wrong("text takes one file", .{});
        try showText(c, if (rest.len == 1) rest[0] else "-");
    } else if (std.mem.eql(u8, command, "extract")) {
        if (rest.len != 2) wrong("extract takes a file and a directory", .{});
        try extract(c, rest[0], rest[1]);
    } else if (std.mem.eql(u8, command, "write")) {
        try write(c, rest);
    } else if (std.mem.eql(u8, command, "sign")) {
        try sign(c, rest);
    } else if (std.mem.eql(u8, command, "imap")) {
        try readMailbox(c, rest);
    } else if (std.mem.eql(u8, command, "send")) {
        try send(c, rest);
    } else if (std.mem.eql(u8, command, "auth")) {
        try auth(c, rest);
    } else wrong("unknown command {s}; see zmail help", .{command});
    try c.out.flush();
    return 0;
}

fn show(c: Context, path: []const u8) !void {
    const m = c.message(path);
    const root = m.root();
    var j: std.json.Stringify = .{ .writer = c.out, .options = .{ .whitespace = .indent_1 } };
    try j.beginObject();
    try j.objectField("subject");
    try j.write(try root.textOf(c.a, "Subject"));
    try j.objectField("date");
    try j.write(if (root.sentAt()) |d| d.unix else null);
    for ([_][]const u8{ "From", "To", "Cc" }) |name| {
        try j.objectField(name);
        const f = root.field(name) orelse {
            try j.write(null);
            continue;
        };
        const list = mail.address.parseMailboxes(c.a, f.value) catch |e| {
            try j.write(@errorName(e));
            continue;
        };
        try j.beginArray();
        for (list) |x| try j.write([_][]const u8{ try utf8(c, x.name), try utf8(c, x.local), try utf8(c, x.domain) });
        try j.endArray();
    }
    try j.objectField("parts");
    try j.beginArray();
    for (m.parts) |*p| {
        try j.beginObject();
        try j.objectField("depth");
        try j.write(p.depth);
        try j.objectField("type");
        try j.write(p.content_type.main);
        try j.objectField("params");
        try j.beginArray();
        for (p.content_type.params) |x| try j.write([_][]const u8{ try utf8(c, x.name), x.value });
        try j.endArray();
        if (try p.fileName(c.a)) |name| {
            try j.objectField("filename");
            try j.write(name);
        }
        try j.objectField("encoding");
        try j.write(@tagName(p.encoding));
        inline for (comptime std.meta.fieldNames(mail.message.Defects)) |name| if (@field(p.defects, name)) {
            try j.objectField(name);
            try j.write(true);
        };
        try j.objectField("headers");
        try j.beginArray();
        for (p.fields) |f| try j.write([_][]const u8{ f.name, try utf8(c, try mail.header.unfold(c.a, f.value)) });
        try j.endArray();
        if (p.first_child == null) {
            const d = try p.decoded(c.a);
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(d.bytes, &hash, .{});
            try j.objectField("size");
            try j.write(d.bytes.len);
            try j.objectField("sha256");
            try j.write(&std.fmt.bytesToHex(hash, .lower));
        }
        try j.endObject();
    }
    try j.endArray();
    try j.endObject();
    try c.out.writeByte('\n');
}

fn utf8(c: Context, s: []const u8) ![]const u8 {
    var out: mail.text.List = .empty;
    try mail.text.appendUtf8(c.a, &out, s, .replace);
    return out.items;
}

fn showText(c: Context, path: []const u8) !void {
    const m = c.message(path);
    const part = for (m.parts) |*p| {
        if (std.mem.eql(u8, p.content_type.main, "text/plain")) break p;
    } else for (m.parts) |*p| {
        if (std.mem.eql(u8, p.content_type.major(), "text")) break p;
    } else fail("no text part", .{});
    const body = part.textBody(c.a) catch |e| fail("{s}", .{@errorName(e)});
    // It goes to a terminal, so only line ends and tabs are let through.
    var it = std.mem.splitScalar(u8, body, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try c.out.writeByte('\n');
        first = false;
        try c.out.writeAll(try utf8(c, std.mem.trimEnd(u8, line, "\r")));
    }
}

fn extract(c: Context, path: []const u8, dir_path: []const u8) !void {
    const m = c.message(path);
    var dir = std.Io.Dir.cwd().openDir(c.io, dir_path, .{}) catch |e| fail("{s}: {s}", .{ dir_path, @errorName(e) });
    defer dir.close(c.io);
    for (m.parts, 0..) |*p, i| {
        if (p.first_child != null) continue;
        const given = try p.fileName(c.a) orelse continue;
        const name = try mail.safeFileName(c.a, given) orelse try std.fmt.allocPrint(c.a, "part-{d}", .{i});
        const bytes = (try p.decoded(c.a)).bytes;
        // Never over a file that is there, nor through a link.
        var target = name;
        var n: usize = 1;
        const file = while (true) : (n += 1) {
            break dir.createFile(c.io, target, .{ .exclusive = true }) catch |e| {
                if (e != error.PathAlreadyExists or n > 1000) fail("{s}: {s}", .{ target, @errorName(e) });
                target = try std.fmt.allocPrint(c.a, "{d}-{s}", .{ n, name });
                continue;
            };
        };
        defer file.close(c.io);
        file.writeStreamingAll(c.io, bytes) catch |e| fail("{s}: {s}", .{ target, @errorName(e) });
        try c.out.print("{s}\n", .{target});
    }
}

fn mailboxes(c: Context, option: []const u8, list: []const u8) []const mail.Mailbox {
    return mail.address.parseMailboxes(c.a, list) catch |e| wrong("{s} {s}: {s}", .{ option, list, @errorName(e) });
}

fn write(c: Context, args: []const []const u8) !void {
    var draft: mail.Draft = .{
        .from = &.{},
        .date = .{ .unix = std.Io.Clock.real.now(c.io).toSeconds() },
        .body = .{ .text = .{ .text = "" } },
    };
    var utf8_headers = false;
    var domain: ?[]const u8 = null;
    var parts: std.ArrayList(mail.Body) = .empty;
    try parts.append(c.a, draft.body);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const o = args[i];
        if (std.mem.eql(u8, o, "--utf8")) {
            utf8_headers = true;
            continue;
        }
        i += 1;
        if (i == args.len) wrong("{s} needs a value", .{o});
        const v = args[i];
        if (std.mem.eql(u8, o, "--from")) draft.from = mailboxes(c, o, v) //
        else if (std.mem.eql(u8, o, "--to")) draft.to = mailboxes(c, o, v) //
        else if (std.mem.eql(u8, o, "--cc")) draft.cc = mailboxes(c, o, v) //
        else if (std.mem.eql(u8, o, "--subject")) draft.subject = v //
        else if (std.mem.eql(u8, o, "--message-id-domain")) domain = v //
        else if (std.mem.eql(u8, o, "--attach")) {
            try parts.append(c.a, .{ .data = .{ .bytes = c.read(v), .disposition = .{ .file_name = std.fs.path.basename(v) } } });
        } else wrong("unknown option {s}", .{o});
    }
    if (draft.from.len == 0) wrong("--from is needed", .{});
    const entropy = c.entropy();
    draft.message_id = mail.compose.messageId(c.a, entropy, domain orelse draft.from[0].domain) catch |e| wrong("--message-id-domain: {s}", .{@errorName(e)});
    parts.items[0] = .{ .text = .{ .text = c.read("-") } };
    draft.body = if (parts.items.len == 1) parts.items[0] else .{ .multipart = .{ .parts = parts.items } };
    mail.compose.write(c.out, &draft, .{ .utf8 = utf8_headers, .entropy = entropy }) catch |e| fail("{s}", .{@errorName(e)});
}

/// Fills the fields of `into` from `--name value` pairs and returns the one other argument.
fn options(into: anytype, args: []const []const u8) []const u8 {
    var file: ?[]const u8 = null;
    var i: usize = 0;
    next: while (i < args.len) : (i += 1) {
        if (!std.mem.startsWith(u8, args[i], "--")) {
            if (file != null) wrong("one file, please", .{});
            file = args[i];
            continue;
        }
        inline for (comptime std.meta.fieldNames(@TypeOf(into.*))) |name| if (std.mem.eql(u8, args[i][2..], name)) {
            i += 1;
            if (i == args.len) wrong("--{s} needs a value", .{name});
            @field(into, name) = args[i];
            continue :next;
        };
        wrong("unknown option {s}", .{args[i]});
    }
    return file orelse "-";
}

/// With CRLF line ends, as it goes over the wire.
fn wire(c: Context, path: []const u8) ![]const u8 {
    const s = c.read(path);
    var out: std.ArrayList(u8) = try .initCapacity(c.a, s.len + s.len / 32);
    for (s, 0..) |b, i| {
        if (b == '\n' and (i == 0 or s[i - 1] != '\r')) try out.append(c.a, '\r');
        try out.append(c.a, b);
    }
    return out.items;
}

fn now(c: Context) i64 {
    return std.Io.Clock.real.now(c.io).toSeconds();
}

fn sign(c: Context, args: []const []const u8) !void {
    var o: struct { domain: []const u8 = "", selector: []const u8 = "", key: []const u8 = "" } = .{};
    const file = options(&o, args);
    if (o.domain.len == 0 or o.selector.len == 0 or o.key.len == 0) wrong("--domain, --selector and --key are needed", .{});
    var key = mail.dkim.PrivateKey.fromPem(c.read(o.key)) catch wrong("{s}: no key that can sign", .{o.key});
    defer key.wipe();
    const m = try wire(c, file);
    const field = mail.dkim.sign(c.a, m, .{ .domain = o.domain, .selector = o.selector, .key = &key, .now = now(c) }) catch |e| fail("{s}: {s}", .{ file, @errorName(e) });
    try c.out.writeAll(field);
    try c.out.writeAll(m);
}

fn zone(c: Context, path: []const u8) ![]const mail.zone.Entry {
    var out: std.ArrayList(mail.zone.Entry) = .empty;
    var lines = std.mem.tokenizeAny(u8, c.read(path), "\r\n");
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const name = it.next() orelse continue;
        const kind = it.next() orelse wrong("{s}: {s}: no type", .{ path, line });
        const v = std.mem.trim(u8, it.rest(), " \t");
        const eq = std.ascii.eqlIgnoreCase;
        const bad = "{s}: {s}: not a record";
        try out.append(c.a, .{ .name = trimDot(name), .data = if (eq(kind, "CNAME")) .{ .alias = trimDot(v) } else .{
            .record = if (eq(kind, "TXT"))
                .{ .txt = v }
            else if (eq(kind, "PTR"))
                .{ .ptr = trimDot(v) }
            else if (eq(kind, "MX")) mx: {
                const space = std.mem.indexOfAny(u8, v, " \t") orelse wrong(bad, .{ path, line });
                break :mx .{ .mx = .{ .preference = std.fmt.parseInt(u16, v[0..space], 10) catch wrong(bad, .{ path, line }), .host = trimDot(std.mem.trim(u8, v[space..], " \t")) } };
            } else if (eq(kind, "A") or eq(kind, "AAAA")) switch (mail.spf.Ip.parse(v) catch wrong(bad, .{ path, line })) {
                .v4 => |b| .{ .a = b },
                .v6 => |b| .{ .aaaa = b },
            } else wrong(bad, .{ path, line }),
        } });
    }
    return out.items;
}

fn trimDot(s: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, s, ".")) s[0 .. s.len - 1] else s;
}

fn auth(c: Context, args: []const []const u8) !void {
    var o: struct { id: []const u8 = "", zone: []const u8 = "", ip: []const u8 = "", helo: []const u8 = "", @"mail-from": []const u8 = "" } = .{};
    const file = options(&o, args);
    if (o.id.len == 0 or o.zone.len == 0) wrong("--id and --zone are needed", .{});
    var z: mail.zone.Zone = .{ .entries = try zone(c, o.zone) };
    const resolver = z.resolver();
    const m = try wire(c, file);
    var f: mail.authres.Findings = .{};
    var checked: ?[]const u8 = null;
    if (o.ip.len != 0) {
        const q: mail.spf.Query = .{ .ip = mail.spf.Ip.parse(o.ip) catch wrong("--ip {s}: no address", .{o.ip}), .helo = o.helo, .mail_from = o.@"mail-from", .now = now(c) };
        const r = try mail.spf.check(c.a, resolver, q);
        f.spf = .{ .result = r, .query = q };
        if (r.status == .pass) checked = r.domain;
    }
    const signatures = mail.dkim.verify(c.a, m, resolver, .{ .now = now(c) }) catch |e| fail("{s}: {s}", .{ file, @errorName(e) });
    f.dkim = signatures;
    f.arc = try mail.arc.verify(c.a, m, resolver);
    var signers: std.ArrayList([]const u8) = .empty;
    for (signatures) |s| if (s.status == .pass and !s.testing) try signers.append(c.a, s.domain);
    const parsed = mail.Message.parse(c.a, m, .{}) catch |e| fail("{s}: {s}", .{ file, @errorName(e) });
    if (mail.dmarc.authorDomain(c.a, parsed.root())) |author| {
        f.dmarc = .{ .author = author, .result = try mail.dmarc.check(c.a, resolver, .{ .author = author, .spf = checked, .dkim = signers.items }) };
    } else |e| std.debug.print("zmail: {s}: no DMARC check: {s}\n", .{ file, @errorName(e) });
    const results = mail.authres.write(c.a, o.id, try mail.authres.items(c.a, f)) catch |e| wrong("--id: {s}", .{@errorName(e)});
    try c.out.print("Authentication-Results: {s}\r\n", .{results});
}

fn connect(c: Context, address: []const u8, port: u16, name: []const u8, ca: []const u8) *Connection {
    const n = c.a.create(Connection) catch @panic("out of memory");
    n.open(c.a, c.io, address, port, name, if (ca.len == 0) null else c.read(ca)) catch |e| fail("{s} port {d}: {s}", .{ address, port, @errorName(e) });
    return n;
}

fn encrypt(c: Context, n: *Connection) mail.Transport {
    return n.encrypt(c.a) catch |e| fail("TLS with {s}: {s}", .{ n.config.server_name, @errorName(e) });
}

fn send(c: Context, args: []const []const u8) !void {
    var o: struct { server: []const u8 = "", address: []const u8 = "", port: []const u8 = "", tls: []const u8 = "starttls", ca: []const u8 = "", user: []const u8 = "", @"password-file": []const u8 = "", helo: []const u8 = "localhost", from: []const u8 = "" } = .{};
    var to: std.ArrayList([]const u8) = .empty;
    var rest: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--to") and i + 1 < args.len) {
            i += 1;
            try to.append(c.a, args[i]);
        } else try rest.append(c.a, args[i]);
    }
    const file = options(&o, rest.items);
    const Mode = enum { starttls, implicit, none };
    const mode = std.meta.stringToEnum(Mode, o.tls) orelse wrong("--tls {s}: starttls, implicit or none", .{o.tls});
    if (o.server.len == 0 or o.address.len == 0 or to.items.len == 0) wrong("--server, --address and --to are needed", .{});
    if (o.user.len != 0 and (mode == .none or o.@"password-file".len == 0)) wrong("--user needs TLS and --password-file", .{});
    const port = if (o.port.len == 0) @as(u16, if (mode == .implicit) 465 else 587) else std.fmt.parseInt(u16, o.port, 10) catch wrong("--port {s}", .{o.port});
    const m = c.read(file);

    const n = connect(c, o.address, port, o.server, if (mode == .none) "/dev/null" else o.ca);
    defer n.close();
    var client: mail.smtp.Client = .init(if (mode == .implicit) encrypt(c, n) else n.plain());
    client.hello(c.a, o.helo) catch |e| said(&client, "greeting", e);
    if (mode == .starttls) {
        client.startTls(c.a) catch |e| said(&client, "STARTTLS", e);
        client.secured(encrypt(c, n));
        client.hello(c.a, o.helo) catch |e| said(&client, "greeting", e);
    }
    if (o.user.len != 0) {
        const password = std.mem.trimEnd(u8, c.read(o.@"password-file"), "\r\n");
        client.login(c.a, .{ .user = o.user, .secret = .{ .password = password } }, c.entropy()) catch |e| said(&client, "login", e);
    }
    const r = client.send(c.a, .{ .from = o.from, .to = to.items }, m) catch |e| said(&client, "message", e);
    client.quit(c.a);
    var bad = !r.accepted;
    for (to.items, r.recipients) |address, x| {
        if (r.accepted and x.isPositive()) continue;
        bad = true;
        const why = if (x.code == 0 or x.isPositive()) r.reply else x;
        std.debug.print("zmail: {s}: {d} {s}\n", .{ address, why.code, why.text });
    }
    if (bad) std.process.exit(1);
    try c.out.print("{d} {s}\n", .{ r.reply.code, r.reply.text });
}

fn said(client: *const mail.smtp.Client, what: []const u8, e: anyerror) noreturn {
    if (e == error.Refused) fail("{s}: {d} {s}", .{ what, client.refusal.code, client.refusal.text });
    fail("{s}: {s}", .{ what, @errorName(e) });
}

fn readMailbox(c: Context, args: []const []const u8) !void {
    var o: struct { server: []const u8 = "", address: []const u8 = "", port: []const u8 = "", tls: []const u8 = "implicit", ca: []const u8 = "", user: []const u8 = "", @"password-file": []const u8 = "", mailbox: []const u8 = "", uid: []const u8 = "" } = .{};
    // `options` takes the one word that is no option for a file.
    if (options(&o, args).len > 1) wrong("nothing goes behind the options", .{});
    const Mode = enum { starttls, implicit };
    const mode = std.meta.stringToEnum(Mode, o.tls) orelse wrong("--tls {s}: starttls or implicit", .{o.tls});
    if (o.server.len == 0 or o.address.len == 0 or o.user.len == 0 or o.@"password-file".len == 0) wrong("--server, --address, --user and --password-file are needed", .{});
    if (o.uid.len != 0 and o.mailbox.len == 0) wrong("--uid needs --mailbox", .{});
    const port = if (o.port.len == 0) @as(u16, if (mode == .implicit) 993 else 143) else std.fmt.parseInt(u16, o.port, 10) catch wrong("--port {s}", .{o.port});
    const uid = if (o.uid.len == 0) null else std.fmt.parseInt(u32, o.uid, 10) catch wrong("--uid {s}", .{o.uid});
    const password = std.mem.trimEnd(u8, c.read(o.@"password-file"), "\r\n");

    const n = connect(c, o.address, port, o.server, o.ca);
    defer n.close();
    var client: mail.imap.Client = .init(if (mode == .implicit) encrypt(c, n) else n.plain());
    client.hello(c.a) catch |e| imapSaid(&client, "greeting", e);
    if (mode == .starttls) {
        client.startTls(c.a) catch |e| imapSaid(&client, "STARTTLS", e);
        client.secured(encrypt(c, n));
        client.hello(c.a) catch |e| imapSaid(&client, "greeting", e);
    }
    client.login(c.a, .{ .user = o.user, .secret = .{ .password = password } }, c.entropy()) catch |e| imapSaid(&client, "login", e);
    defer client.logout(c.a);
    if (o.mailbox.len == 0) {
        const boxes = client.list(c.a, .{ .wire = "*" }) catch |e| imapSaid(&client, "list", e);
        for (boxes) |b| if (b.isSelectable()) try c.out.print("{s}\n", .{b.text});
        return;
    }
    const name = client.mailbox(c.a, o.mailbox) catch wrong("--mailbox: not a name", .{});
    _ = client.select(c.a, name, true) catch |e| imapSaid(&client, "mailbox", e);
    if (uid) |u| {
        const got = client.fetch(c.a, &.{.one(u)}, .{ .sections = &.{.{}} }) catch |e| imapSaid(&client, "message", e);
        if (got.len == 0) fail("no message {d}", .{u});
        return c.out.writeAll(got[0].sections[0] orelse fail("the server did not send message {d}", .{u}));
    }
    const got = client.fetch(c.a, &.{.all}, .{ .envelope = true, .size = true }) catch |e| imapSaid(&client, "messages", e);
    for (got) |m| {
        const subject = if (m.envelope) |e| e.subject orelse "" else "";
        try c.out.print("{d}\t{d}\t{s}\n", .{ m.uid, m.size orelse 0, try utf8(c, try mail.encoded_word.decode(c.a, subject)) });
    }
}

fn imapSaid(client: *const mail.imap.Client, what: []const u8, e: anyerror) noreturn {
    if (client.refusal.text.len != 0) fail("{s}: {s}", .{ what, client.refusal.text });
    fail("{s}: {s}", .{ what, @errorName(e) });
}
