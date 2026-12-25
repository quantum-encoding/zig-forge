//! SMTP (RFC 5321), the client's side, with STARTTLS (3207), AUTH (4954), PIPELINING (2920),
//! SIZE (1870), 8BITMIME (6152), SMTPUTF8 (6531) and enhanced status codes (2034).

const std = @import("std");
const Allocator = std.mem.Allocator;
const dkim = @import("dkim.zig");
const dns = @import("dns.zig");
const line = @import("line.zig");
const sasl = @import("sasl.zig");
const spf = @import("spf.zig");
const text = @import("text.zig");
const Entropy = @import("compose.zig").Entropy;
const Transport = line.Transport;

pub const Reply = struct {
    code: u16,
    /// RFC 3463, such as 5.1.1.
    enhanced: ?[3]u16 = null,
    /// Printable ASCII, lines separated by "\n". Written by the server.
    text: []const u8 = "",

    pub fn isPositive(r: Reply) bool {
        return r.code >= 200 and r.code < 300;
    }

    /// Whether to try again later.
    pub fn isTransient(r: Reply) bool {
        return r.code >= 400 and r.code < 500;
    }
};

/// What the server says it can do.
pub const Extensions = struct {
    pipelining: bool = false,
    eight_bit: bool = false,
    utf8: bool = false,
    starttls: bool = false,
    /// The largest message, 0 if it is not known.
    size: ?u64 = null,
    auth: sasl.Set = .empty,
};

pub const Error = line.Error || error{
    OutOfMemory,
    /// The server does not speak SMTP, or said something nobody asked for.
    BadReply,
    /// The server said no; `Client.refusal` says what.
    Refused,
};

pub const Envelope = struct {
    /// The address for bounces; empty for "<>".
    from: []const u8,
    to: []const []const u8,
};

pub const Outcome = struct {
    /// Whether the server took the message, for those whose reply is positive.
    accepted: bool,
    /// The answer that decided: to the message, or to what was refused before it.
    reply: Reply,
    /// One for each of `to`. Without MAIL FROM accepted they are empty.
    recipients: []const Reply,
};

pub const SendError = Error || error{
    BadAddress,
    NoRecipients,
    /// A bare CR, a NUL, or a line of more than 998 bytes.
    BadMessage,
    /// The message needs 8BITMIME or SMTPUTF8, and the server has it not.
    Unsupported,
    TooLarge,
    /// The connection broke after the message was sent and before the answer: it may have been
    /// delivered.
    MaybeSent,
};

pub const Client = struct {
    in: line.Input,
    extensions: Extensions = .{},
    /// Why the last call gave `error.Refused`.
    refusal: Reply = .{ .code = 0 },
    /// Broken: after an error in the conversation itself, every call gives `error.Closed`.
    state: enum { new, greeted, ready, broken } = .new,
    logged_in: bool = false,

    /// Use the same arena for `a` in every call, or another one for each message.
    pub fn init(transport: Transport) Client {
        return .{ .in = .{ .transport = transport } };
    }

    /// Waits for the server's greeting and introduces itself. `name` is this host's name, or its
    /// address as "[192.0.2.1]".
    pub fn hello(c: *Client, a: Allocator, name: []const u8) (Error || error{BadName})!void {
        if (c.state == .broken) return error.Closed;
        std.debug.assert(c.state == .new or c.state == .greeted);
        if (!isHostOrLiteral(name)) return error.BadName;
        if (c.state == .new) {
            const r = try c.reply(a);
            if (r.code != 220) return c.refused(r);
            c.state = .greeted;
        }
        c.extensions = .{};
        try c.command(a, "EHLO {s}\r\n", .{name});
        var r = try c.reply(a);
        if (r.code == 250) {
            var lines = std.mem.splitScalar(u8, r.text, '\n');
            _ = lines.next(); // the server's name
            while (lines.next()) |l| c.extension(l);
        } else if (r.code >= 500) {
            // A server from before 1995.
            try c.command(a, "HELO {s}\r\n", .{name});
            r = try c.reply(a);
            if (r.code != 250) return c.refused(r);
        } else return c.refused(r);
        c.state = .ready;
    }

    fn extension(c: *Client, l: []const u8) void {
        var it = std.mem.tokenizeScalar(u8, l, ' ');
        const name = it.next() orelse return;
        const eq = std.ascii.eqlIgnoreCase;
        const x = &c.extensions;
        if (eq(name, "PIPELINING")) x.pipelining = true //
        else if (eq(name, "8BITMIME")) x.eight_bit = true //
        else if (eq(name, "SMTPUTF8")) x.utf8 = true //
        else if (eq(name, "STARTTLS")) x.starttls = true //
        else if (eq(name, "SIZE")) x.size = if (it.next()) |n| std.fmt.parseInt(u64, n, 10) catch 0 else 0 //
        else if (eq(name, "AUTH")) while (it.next()) |m| if (sasl.Mechanism.parse(m)) |v| x.auth.insert(v);
    }

    /// Asks for TLS. When this returns, do the handshake on the same connection and call
    /// `secured`. On an error do not go on without TLS, or whoever sits in between decides.
    pub fn startTls(c: *Client, a: Allocator) (Error || error{Unsupported})!void {
        if (c.state == .broken) return error.Closed;
        std.debug.assert(c.state == .ready and !c.in.transport.secure);
        if (!c.extensions.starttls) return error.Unsupported;
        try c.command(a, "STARTTLS\r\n", .{});
        const r = try c.reply(a);
        if (r.code != 220) return c.refused(r);
        c.state = .broken; // until `secured`
        // What came behind the answer was not protected and must not be read as if it were.
        if (!c.in.isEmpty()) return error.BadReply;
    }

    /// The connection inside TLS. Say `hello` again: nothing said before counts.
    pub fn secured(c: *Client, transport: Transport) void {
        std.debug.assert(transport.secure and c.in.isEmpty());
        c.* = .{ .in = .{ .transport = transport }, .state = .greeted };
    }

    /// Only over a connection that is secure.
    pub fn login(c: *Client, a: Allocator, credentials: sasl.Credentials, entropy: Entropy) (Error || sasl.Error || error{NotSecure})!void {
        if (c.state == .broken) return error.Closed;
        std.debug.assert(c.state == .ready and !c.logged_in);
        if (!c.in.transport.secure) return error.NotSecure;
        var x: sasl.Exchange = try .init(credentials, c.extensions.auth, c.in.transport.binding, entropy);
        const first = try x.initial(a);
        const name = @tagName(x.mechanism);
        // Section 4 of RFC 4954: what does not fit in a line of 512 bytes goes after the server's
        // go-ahead.
        var pending: ?[]const u8 = null;
        if (first) |s| {
            if (name.len + std.base64.standard.Encoder.calcSize(s.len) + 8 <= 510) {
                try c.command(a, "AUTH {s} {b64}\r\n", .{ name, s });
            } else {
                pending = s;
                try c.command(a, "AUTH {s}\r\n", .{name});
            }
        } else try c.command(a, "AUTH {s}\r\n", .{name});
        while (true) {
            const r = try c.reply(a);
            if (r.code == 235) {
                x.finish() catch |e| {
                    c.state = .broken;
                    return e;
                };
                c.logged_in = true;
                return;
            }
            if (r.code != 334) return c.refused(r);
            const answer = if (pending) |s| s else answer: {
                const decoder = std.base64.standard.Decoder;
                const challenge = std.mem.trim(u8, r.text, " ");
                const raw = try a.alloc(u8, decoder.calcSizeForSlice(challenge) catch return c.cancel(a, error.BadChallenge));
                decoder.decode(raw, challenge) catch return c.cancel(a, error.BadChallenge);
                break :answer x.respond(a, raw) catch |e| return c.cancel(a, e);
            };
            pending = null;
            try c.command(a, "{b64}\r\n", .{answer});
        }
    }

    fn cancel(c: *Client, a: Allocator, e: sasl.Error) (Error || sasl.Error) {
        if (e == error.OutOfMemory or e == error.ServerNotVerified) {
            c.state = .broken;
            return e;
        }
        try c.command(a, "*\r\n", .{});
        const r = try c.reply(a);
        if (r.code == 235) c.state = .broken;
        return e;
    }

    /// Sends one message. Lines may end with LF alone; they go out with CRLF, and a dot at the
    /// start of one is doubled, so that nothing in the message ends it. `Refused` is not among the
    /// errors: see `Outcome`.
    pub fn send(c: *Client, a: Allocator, envelope: Envelope, message: []const u8) SendError!Outcome {
        if (c.state == .broken) return error.Closed;
        std.debug.assert(c.state == .ready);
        const facts = try examine(message);
        var utf8 = facts.utf8_header;
        if (envelope.to.len == 0) return error.NoRecipients;
        if (envelope.from.len != 0) utf8 = try checkAddress(envelope.from) or utf8;
        for (envelope.to) |to| utf8 = try checkAddress(to) or utf8;
        const x = c.extensions;
        if (utf8 and !x.utf8 or facts.eight_bit and !x.eight_bit) return error.Unsupported;
        if (x.size) |max| if (max != 0 and facts.size > max) return error.TooLarge;

        var out: text.List = .empty;
        try out.print(a, "MAIL FROM:<{s}>", .{envelope.from});
        if (x.size != null) try out.print(a, " SIZE={d}", .{facts.size});
        if (facts.eight_bit) try out.appendSlice(a, " BODY=8BITMIME");
        if (utf8) try out.appendSlice(a, " SMTPUTF8");
        try out.appendSlice(a, "\r\n");

        // So few at a time that neither side waits for the other to read (RFC 2920 section 3.1).
        // DATA is not among them: without a recipient it must not be said.
        const group: usize = if (x.pipelining) 50 else 1;
        const recipients = try a.alloc(Reply, envelope.to.len);
        @memset(recipients, .{ .code = 0 });
        var refused_by: ?Reply = null;
        var good: usize = 0;
        var next: usize = 0; // command 0 is MAIL
        while (next <= envelope.to.len) {
            const end = @min(next + group, envelope.to.len + 1);
            for (next..end) |i| if (i != 0) try out.print(a, "RCPT TO:<{s}>\r\n", .{envelope.to[i - 1]});
            try c.write(out.items);
            out.clearRetainingCapacity();
            for (next..end) |i| {
                const r = try c.reply(a);
                if (r.code == 421) return .{ .accepted = false, .reply = r, .recipients = recipients };
                if (i == 0) {
                    if (!r.isPositive()) refused_by = r;
                } else if (refused_by == null) {
                    recipients[i - 1] = r;
                    if (r.isPositive()) good += 1;
                }
            }
            if (refused_by != null) break;
            next = end;
        }
        if (refused_by != null or good == 0) return c.giveUp(a, refused_by orelse recipients[0], recipients);

        try c.command(a, "DATA\r\n", .{});
        const go = try c.reply(a);
        if (go.code != 354) {
            // Without the message the server would take what comes for commands.
            return c.giveUp(a, go, recipients);
        }
        try c.body(message);
        const r = c.reply(a) catch |e| return switch (e) {
            error.TransportFailed, error.Closed => error.MaybeSent,
            else => e,
        };
        return .{ .accepted = r.isPositive(), .reply = r, .recipients = recipients };
    }

    fn giveUp(c: *Client, a: Allocator, r: Reply, recipients: []const Reply) Error!Outcome {
        if (r.code != 421) {
            try c.command(a, "RSET\r\n", .{});
            if ((try c.reply(a)).code != 250) c.state = .broken;
        }
        return .{ .accepted = false, .reply = r, .recipients = recipients };
    }

    fn body(c: *Client, message: []const u8) Error!void {
        var buf: [4096]u8 = undefined;
        var n: usize = 0;
        var at: usize = 0;
        while (at < message.len) {
            const l = text.lineAt(message, at);
            at = l.next;
            // Room for a dot, a line of 998 bytes and its end.
            if (buf.len - n < 1001) {
                try c.write(buf[0..n]);
                n = 0;
            }
            if (l.text.len != 0 and l.text[0] == '.') {
                buf[n] = '.';
                n += 1;
            }
            @memcpy(buf[n..][0..l.text.len], l.text);
            n += l.text.len;
            buf[n..][0..2].* = "\r\n".*;
            n += 2;
        }
        try c.write(buf[0..n]);
        try c.write(".\r\n");
    }

    /// Says goodbye. Errors do not matter here: what was accepted is accepted.
    pub fn quit(c: *Client, a: Allocator) void {
        if (c.state == .broken) return;
        c.command(a, "QUIT\r\n", .{}) catch return;
        _ = c.reply(a) catch {};
        c.state = .broken;
    }

    fn refused(c: *Client, r: Reply) error{Refused} {
        c.refusal = r;
        return error.Refused;
    }

    /// The arguments have been checked: none holds a line end.
    fn command(c: *Client, a: Allocator, comptime format: []const u8, args: anytype) Error!void {
        const s = try std.fmt.allocPrint(a, format, args);
        std.debug.assert(std.mem.indexOfAny(u8, s, "\r\n").? == s.len - 2);
        try c.write(s);
    }

    fn write(c: *Client, bytes: []const u8) Error!void {
        // An answer to a question that was not asked yet.
        if (!c.in.isEmpty()) {
            c.state = .broken;
            return error.BadReply;
        }
        c.in.transport.sendAll(bytes) catch |e| {
            c.state = .broken;
            return e;
        };
    }

    const max_lines = 128;

    fn reply(c: *Client, a: Allocator) Error!Reply {
        errdefer c.state = .broken;
        var out: text.List = .empty;
        var code: ?u16 = null;
        var enhanced: ?[3]u16 = null;
        for (0..max_lines) |_| {
            const l = c.in.line() catch |e| return if (e == error.BadLine) error.BadReply else @as(Error, @errorCast(e));
            if (l.len < 3 or l.len > 3 and l[3] != ' ' and l[3] != '-') return error.BadReply;
            for (l[0..3]) |d| if (!std.ascii.isDigit(d)) return error.BadReply;
            const n = std.fmt.parseInt(u16, l[0..3], 10) catch return error.BadReply;
            if (n < 200 or n > 599 or code != null and code.? != n) return error.BadReply;
            var rest = if (l.len > 4) l[4..] else "";
            if (enhancedCode(rest)) |e| if (e.code[0] == n / 100) {
                enhanced = e.code;
                rest = rest[e.len..];
            };
            if (code != null) try out.append(a, '\n');
            code = n;
            for (rest) |b| try out.append(a, if (b < ' ' or b >= 0x7f) '?' else b);
            if (l.len == 3 or l[3] == ' ') {
                if (n == 421) c.state = .broken; // it is closing
                return .{ .code = n, .enhanced = enhanced, .text = out.items };
            }
        }
        return error.BadReply;
    }
};

fn enhancedCode(s: []const u8) ?struct { code: [3]u16, len: usize } {
    const end = std.mem.indexOfScalar(u8, s, ' ') orelse s.len;
    var it = std.mem.splitScalar(u8, s[0..end], '.');
    var code: [3]u16 = undefined;
    for (&code) |*n| {
        const d = it.next() orelse return null;
        if (d.len == 0 or d.len > 3) return null;
        for (d) |x| if (!std.ascii.isDigit(x)) return null;
        n.* = std.fmt.parseInt(u16, d, 10) catch return null;
    }
    if (it.next() != null) return null;
    return .{ .code = code, .len = @min(end + 1, s.len) };
}

const Facts = struct { size: u64 = 0, eight_bit: bool = false, utf8_header: bool = false };

fn examine(message: []const u8) error{BadMessage}!Facts {
    var f: Facts = .{};
    var at: usize = 0;
    var in_header = true;
    while (at < message.len) {
        const l = text.lineAt(message, at);
        at = l.next;
        if (l.text.len > 998 or std.mem.indexOfAny(u8, l.text, "\r\x00") != null) return error.BadMessage;
        if (l.text.len == 0) in_header = false;
        if (!text.isAscii(l.text)) {
            f.eight_bit = true;
            if (in_header) f.utf8_header = true;
        }
        f.size += l.text.len + 2;
    }
    return f;
}

pub fn isHostOrLiteral(s: []const u8) bool {
    if (s.len > 2 and s[0] == '[' and s[s.len - 1] == ']') {
        const in = s[1 .. s.len - 1];
        const v6 = std.ascii.startsWithIgnoreCase(in, "IPv6:");
        _ = spf.Ip.parse(if (v6) in[5..] else in) catch return false;
        return v6 == (std.mem.indexOfScalar(u8, in, ':') != null);
    }
    return dkim.isHost(s);
}

/// A Mailbox of RFC 5321 section 4.1.2. Returns whether it needs SMTPUTF8.
pub fn checkAddress(s: []const u8) error{BadAddress}!bool {
    const at = std.mem.lastIndexOfScalar(u8, s, '@') orelse return error.BadAddress;
    const local = s[0..at];
    const domain = s[at + 1 ..];
    if (s.len > 254 or local.len == 0) return error.BadAddress;
    const ascii = text.isAscii(s);
    if (!ascii and !std.unicode.utf8ValidateSlice(s)) return error.BadAddress;
    if (local[0] == '"') {
        if (local.len < 3 or local[local.len - 1] != '"') return error.BadAddress;
        var i: usize = 1;
        while (i < local.len - 1) : (i += 1) {
            if (local[i] == '\\') i += 1 else if (local[i] == '"') return error.BadAddress;
            if (i == local.len - 1 or local[i] < ' ' or local[i] == 0x7f) return error.BadAddress;
        }
    } else {
        var it = std.mem.splitScalar(u8, local, '.');
        while (it.next()) |atom| {
            if (atom.len == 0) return error.BadAddress;
            for (atom) |c| if (c < 0x80 and !text.isAtext(c)) return error.BadAddress;
        }
    }
    if (text.isAscii(domain)) {
        if (!isHostOrLiteral(domain)) return error.BadAddress;
    } else for (domain) |c| {
        if (c < 0x80 and !std.ascii.isAlphanumeric(c) and c != '-' and c != '.') return error.BadAddress;
    }
    return !ascii;
}

const t = std.testing;
const Script = line.Script;

const Run = struct {
    arena: std.heap.ArenaAllocator = .init(t.allocator),
    out: std.Io.Writer.Allocating = .init(t.allocator),
    script: Script = undefined,

    fn start(r: *Run, peer: []const u8, piece: usize, secure: bool) Client {
        r.script = .{ .peer = peer, .piece = piece, .by_line = true, .sent_to = &r.out.writer };
        r.out.clearRetainingCapacity();
        var transport = r.script.transport();
        transport.secure = secure;
        return .init(transport);
    }

    fn deinit(r: *Run) void {
        r.out.deinit();
        r.arena.deinit();
    }
};

test "RFC 5321 appendix D.1" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    for ([_]usize{ 1, 7, 10_000 }) |piece| {
        var c = run.start("220 foo.com Simple Mail Transfer Service Ready\r\n" ++
            "250-foo.com greets bar.com\r\n250-8BITMIME\r\n250-SIZE\r\n250-DSN\r\n250 HELP\r\n" ++
            "250 OK\r\n250 OK\r\n550 No such user here\r\n250 OK\r\n354 Start mail input; end with <CRLF>.<CRLF>\r\n250 OK\r\n" ++
            "221 foo.com Service closing transmission channel\r\n", piece, false);
        try c.hello(a, "bar.com");
        try t.expect(c.extensions.eight_bit and !c.extensions.pipelining and !c.extensions.starttls and c.extensions.size.? == 0);
        const r = try c.send(a, .{ .from = "Smith@bar.com", .to = &.{ "Jones@foo.com", "Green@foo.com", "Brown@foo.com" } }, "Blah blah blah...\n...etc. etc. etc.\n");
        try t.expect(r.accepted);
        try t.expect(r.recipients[0].isPositive() and r.recipients[1].code == 550 and r.recipients[2].isPositive());
        try t.expectEqualStrings("No such user here", r.recipients[1].text);
        c.quit(a);
        try t.expectEqualStrings("EHLO bar.com\r\nMAIL FROM:<Smith@bar.com> SIZE=38\r\nRCPT TO:<Jones@foo.com>\r\nRCPT TO:<Green@foo.com>\r\nRCPT TO:<Brown@foo.com>\r\nDATA\r\n" ++
            "Blah blah blah...\r\n....etc. etc. etc.\r\n.\r\nQUIT\r\n", run.out.written());
    }
}

const ready = "220 x\r\n250-x\r\n250-PIPELINING\r\n250-SIZE 1000\r\n250-AUTH=LOGIN\r\n250-AUTH PLAIN SCRAM-SHA-256 X\r\n250-STARTTLS\r\n250 ENHANCEDSTATUSCODES\r\n";

test "what a message or an address may not do" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    var c = run.start(ready, 100, false);
    try c.hello(a, "[192.0.2.1]");
    const before = run.out.written().len;
    const good: Envelope = .{ .from = "", .to = &.{"b@b.example"} };
    for ([_][]const u8{ "a\r.\r\nb", "a\n\x00", "a\rb", "x\r\r\n.\r\n", &@as([999]u8, @splat('x')) }) |bad| try t.expectError(error.BadMessage, c.send(a, good, bad));
    try t.expectError(error.Unsupported, c.send(a, good, "A: b\n\n\xc3\xa9"));
    try t.expectError(error.TooLarge, c.send(a, good, &@as([999]u8, @splat('\n'))));
    try t.expectError(error.NoRecipients, c.send(a, .{ .from = "", .to = &.{} }, ""));
    for ([_][]const u8{ "", "a", "a@", "@b", "a@b>\r\nDATA", "a b@c", "a\r\n@b.example", "a>@b.example", "\"a\r\n\"@b.example", "\"a\\\"@b.example", "\"a\"b\"@b.example", "\"@b.example", "\"\"@b.example", ".a@b.example", "a..b@b.example", "a@b..example", "a@[192.0.2]", "a@[192.0.2.1", "a@b.example\x00", &(@as([250]u8, @splat('a')) ++ "@b.example".*) }) |bad| {
        try t.expectError(error.BadAddress, c.send(a, .{ .from = "", .to = &.{bad} }, "x"));
        if (bad.len != 0) try t.expectError(error.BadAddress, c.send(a, .{ .from = bad, .to = good.to }, "x"));
    }
    try t.expectEqual(before, run.out.written().len);
    for ([_][]const u8{ "a.b+c@b.example", "\"a b>\\\"\"@b.example", "a@[192.0.2.1]", "a@[IPv6:2001:db8::1]" }) |ok| try t.expect(!try checkAddress(ok));
    try t.expect(try checkAddress("\u{fc}@b\u{fc}cher.example"));
    for ([_][]const u8{ "", "a b", "a\r\nMAIL", "[1.2.3]", "[::1]", "[]" }) |bad| {
        var d = run.start(ready, 100, false);
        try t.expectError(error.BadName, d.hello(a, bad));
    }
}

test "dots and line ends" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    for ([_][2][]const u8{
        .{ "", ".\r\n" },
        .{ ".", "..\r\n.\r\n" },
        .{ "a\n.\nb", "a\r\n..\r\nb\r\n.\r\n" },
        .{ "a\r\n.\r\nMAIL FROM:<x@y.example>\r\n", "a\r\n..\r\nMAIL FROM:<x@y.example>\r\n.\r\n" },
        .{ "\n\n", "\r\n\r\n.\r\n" },
    }) |x| {
        var c = run.start(ready ++ "250 x\r\n250 x\r\n354 x\r\n250 x\r\n", 100, false);
        try c.hello(a, "h.example");
        try t.expect((try c.send(a, .{ .from = "", .to = &.{"b@b.example"} }, x[0])).accepted);
        const sent = run.out.written();
        try t.expectEqualStrings(x[1], sent[std.mem.indexOf(u8, sent, "DATA\r\n").? + 6 ..]);
    }
    // Long enough to go out in pieces.
    const l = ("." ++ @as([997]u8, @splat('x')) ++ "\n").*;
    const m = std.mem.asBytes(&@as([20][999]u8, @splat(l)));
    var c = run.start("220 x\r\n250 x\r\n250 x\r\n250 x\r\n354 x\r\n250 x\r\n", 100, false);
    try c.hello(a, "h.example");
    try t.expect((try c.send(a, .{ .from = "", .to = &.{"b@b.example"} }, m)).accepted);
    try t.expectEqual(20, std.mem.count(u8, run.out.written(), "\n..x"));
}

test "answers" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    const e: Envelope = .{ .from = "a@a.example", .to = &.{ "b@b.example", "c@c.example" } };
    const Want = struct { []const u8, anyerror!u16, []const u8 };
    for ([_]Want{
        .{ "250 x\r\n250 x\r\n250 x\r\n354 x\r\n451 4.3.0 later\r\n", 451, "\r\n.\r\n" },
        // Nobody to send it to, or no sender: no DATA.
        .{ "250 x\r\n550 x\r\n550 x\r\n250 x\r\n", 550, "RSET\r\n" },
        .{ "550 no\r\n503 x\r\n503 x\r\n250 x\r\n", 550, "RSET\r\n" },
        // DATA refused: the message is not sent.
        .{ "250 x\r\n250 x\r\n250 x\r\n554 x\r\n250 x\r\n", 554, "DATA\r\nRSET\r\n" },
        .{ "250 x\r\n421 x\r\n", 421, "<c@c.example>\r\n" },
        .{ "250 x\r\n250 x\r\n250 x\r\n354 x\r\n", error.MaybeSent, "\r\n.\r\n" },
        .{ "250 x\r\n250 x\r\n250 x\r\n354 x\r\n25", error.MaybeSent, "\r\n.\r\n" },
        .{ "250 x\r\n250 x\r\n", error.Closed, "<c@c.example>\r\n" },
        .{ "250 x\r\n250 x\r\n250 x\r\n250 x\r\n", error.Closed, "RSET\r\n" }, // no go-ahead
        .{ "250 x\r\n250 x\r\n250 x\n", error.BadReply, "<c@c.example>\r\n" },
        .{ "250-x\r\n251 x\r\n", error.BadReply, "<c@c.example>\r\n" },
        .{ "150 x\r\n", error.BadReply, "<c@c.example>\r\n" },
        .{ "250_x\r\n", error.BadReply, "<c@c.example>\r\n" },
        .{ "2x0 x\r\n", error.BadReply, "<c@c.example>\r\n" },
        .{ "\r\n", error.BadReply, "<c@c.example>\r\n" },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var client = run.start(try std.mem.concat(a, u8, &.{ ready, c[0] }), 10_000, false);
        // The greeting and the rest in one piece: answers to what was not asked yet.
        run.script.by_line = false;
        try t.expectError(error.BadReply, client.hello(a, "h.example"));
        client = run.start(try std.mem.concat(a, u8, &.{ ready, c[0] }), 1, false);
        try client.hello(a, "h.example");
        const r = client.send(a, e, "x\n");
        if (c[1]) |code| {
            try t.expectEqual(code, (try r).reply.code);
            try t.expect(!(try r).accepted);
        } else |err| {
            try t.expectError(err, r);
            try t.expectError(error.Closed, client.send(a, e, "x\n"));
        }
        try t.expect(std.mem.endsWith(u8, run.out.written(), c[2]));
    }
    var c = run.start("220 x\r\n" ++ "250-x\r\n" ++ @as([8200]u8, @splat('z')), 1, false);
    try t.expectError(error.BadReply, c.hello(a, "h.example"));
    var endless: std.ArrayList(u8) = .empty;
    try endless.appendSlice(a, "220 x\r\n");
    for (0..200) |_| try endless.appendSlice(a, "250-x\r\n");
    c = run.start(endless.items, 1, false);
    try t.expectError(error.BadReply, c.hello(a, "h.example"));
    c = run.start("554-no\x1b[2J\r\n554 5.7.1 go away\r\n", 1, false);
    try t.expectError(error.Refused, c.hello(a, "h.example"));
    try t.expectEqualStrings("no?[2J\ngo away", c.refusal.text);
    try t.expectEqual([3]u16{ 5, 7, 1 }, c.refusal.enhanced.?);
}

test "pipelining" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    const to: [120][]const u8 = @splat("b@b.example");
    for ([_][]const u8{ ready, "220 x\r\n250 x\r\n" }, [_]usize{ 1 + 3 + 1 + 2, 1 + 121 + 1 + 2 }) |start, sends| {
        var peer: std.ArrayList(u8) = .empty;
        try peer.appendSlice(a, start);
        for (0..121) |i| try peer.appendSlice(a, if (i == 60) "450 busy\r\n" else "250 x\r\n");
        try peer.appendSlice(a, "354 x\r\n250 x\r\n");
        var c = run.start(peer.items, 100, false);
        try c.hello(a, "h.example");
        const r = try c.send(a, .{ .from = "", .to = &to }, "x\n");
        try t.expect(r.accepted and r.recipients[59].isTransient() and r.recipients[58].isPositive() and r.recipients[119].isPositive());
        try t.expectEqual(sends, run.script.sends);
        try t.expectEqual(120, std.mem.count(u8, run.out.written(), "RCPT TO:<b@b.example>\r\n"));
    }
}

test "STARTTLS and logging in" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    const me: sasl.Credentials = .{ .user = "tim", .secret = .{ .password = "tanstaaftanstaaf" } };
    const zeros: Entropy = .{ .ctx = null, .fillFn = struct {
        fn f(_: ?*anyopaque, out: []u8) void {
            @memset(out, 0);
        }
    }.f };
    var c = run.start(ready ++ "220 go\r\n", 1, false);
    try c.hello(a, "h.example");
    try t.expect(c.extensions.auth.contains(.PLAIN) and c.extensions.auth.contains(.@"SCRAM-SHA-256") and !c.extensions.auth.contains(.LOGIN));
    try t.expectError(error.NotSecure, c.login(a, me, zeros));
    try c.startTls(a);
    try t.expect(c.state == .broken);
    try t.expectError(error.Closed, c.send(a, .{ .from = "", .to = &.{"b@b.example"} }, "x"));
    // What comes with the go-ahead is not taken into the encrypted part.
    c = run.start(ready ++ "220 go\r\n250 injected\r\n", 1, false);
    c.in.transport.recvFn = struct {
        fn f(ctx: *anyopaque, buf: []u8) error{TransportFailed}!usize {
            const s: *Script = @ptrCast(@alignCast(ctx));
            s.piece = if (s.peer.len > "220 go\r\n250 injected\r\n".len) 1 else 100;
            const n = @min(s.piece, s.peer.len, buf.len);
            @memcpy(buf[0..n], s.peer[0..n]);
            s.peer = s.peer[n..];
            return n;
        }
    }.f;
    try c.hello(a, "h.example");
    try t.expectError(error.BadReply, c.startTls(a));
    c = run.start("220 x\r\n250 x\r\n", 1, false);
    try c.hello(a, "h.example");
    try t.expectError(error.Unsupported, c.startTls(a));

    const Case = struct { []const u8, []const u8, anyerror!void, []const u8 };
    const plain = "220 x\r\n250-x\r\n250 AUTH PLAIN\r\n";
    const login = "220 x\r\n250-x\r\n250 AUTH LOGIN\r\n";
    const scram = "220 x\r\n250-x\r\n250 AUTH SCRAM-SHA-256 PLAIN\r\n";
    for ([_]Case{
        .{ plain, "235 2.7.0 ok\r\n", {}, "AUTH PLAIN AHRpbQB0YW5zdGFhZnRhbnN0YWFm\r\n" }, // RFC 4954 section 4.1
        .{ plain, "535 no\r\n", error.Refused, "Fm\r\n" },
        .{ plain, "334 \r\n501 x\r\n", error.BadChallenge, "Fm\r\n*\r\n" },
        .{ login, "334 VXNlcm5hbWU6\r\n334 UGFzc3dvcmQ6\r\n235 ok\r\n", {}, "AUTH LOGIN\r\ndGlt\r\ndGFuc3RhYWZ0YW5zdGFhZg==\r\n" },
        // A yes without the server's signature.
        .{ scram, "235 ok\r\n", error.ServerNotVerified, "biwsbj10aW0scj1BQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUE=\r\n" },
        .{ scram, "334 !!\r\n501 x\r\n", error.BadChallenge, "\r\n*\r\n" },
        .{ scram, "334 cj14LHM9QUFBQSxpPTQwOTY=\r\n501 x\r\n", error.BadChallenge, "\r\n*\r\n" },
    }, 0..) |x, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        c = run.start(try std.mem.concat(a, u8, &.{ x[0], x[1] }), 1, true);
        try c.hello(a, "h.example");
        const r = c.login(a, me, zeros);
        if (x[2]) |_| try r else |e| try t.expectError(e, r);
        try t.expectEqual(i == 0 or i == 3, c.logged_in);
        try t.expect(std.mem.endsWith(u8, run.out.written(), x[3]));
    }
}
