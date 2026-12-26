//! SMTP (RFC 5321), the receiver's side: one conversation over the caller's transport. Whom mail
//! is taken for and what becomes of it are the handler's decisions.
//!
//! Only CRLF ends a line and only CRLF "." CRLF ends a message. A message with a CR or an LF by
//! itself is read to its real end and refused: the next program might see a line end there, and
//! behind it a second message.

const std = @import("std");
const Allocator = std.mem.Allocator;
const date = @import("date.zig");
const line = @import("line.zig");
const smtp = @import("smtp.zig");
const spf = @import("spf.zig");
const text = @import("text.zig");

pub const Config = struct {
    /// This host's name, in the greeting.
    name: []const u8,
    /// Offer STARTTLS; `run` then returns `.start_tls` when the client wants it.
    starttls: bool = false,
    /// Take no mail before TLS.
    require_tls: bool = false,
    max_message: usize = 25 << 20,
    max_recipients: usize = 100,
    /// Bad commands, refused recipients and refused messages without a message taken in between,
    /// before the connection is closed.
    max_errors: usize = 10,
    /// Commands in a row that bring no message.
    max_idle_commands: usize = 200,
};

/// A refusal. The code is 4xx to have the client try again, 5xx for no.
pub const Refusal = struct {
    code: u16,
    text: []const u8,
};

pub const Envelope = struct {
    /// Empty for "<>".
    from: []const u8,
    to: []const []const u8,
    /// The client declared SMTPUTF8.
    utf8: bool,
};

pub const Handler = struct {
    ctx: *anyopaque,
    /// Null takes the sender. `address` is empty for "<>".
    senderFn: *const fn (ctx: *anyopaque, s: *const Session, address: []const u8) ?Refusal = anySender,
    /// Null takes mail for this address. Say no to every domain that is not yours, or this is an
    /// open relay.
    recipientFn: *const fn (ctx: *anyopaque, s: *const Session, address: []const u8) ?Refusal,
    /// Null means that the message is safe with you: after that the client forgets it. It has
    /// CRLF line ends, and is good until this returns. Put `received` in front of it.
    messageFn: *const fn (ctx: *anyopaque, s: *const Session, envelope: Envelope, message: []const u8) ?Refusal,

    fn anySender(_: *anyopaque, _: *const Session, _: []const u8) ?Refusal {
        return null;
    }
};

pub const End = enum {
    /// The conversation is over; close the connection.
    closed,
    /// Do the handshake on the same connection, call `secured`, then `run` again.
    start_tls,
};

pub const Session = struct {
    config: *const Config,
    handler: Handler,
    in: line.Input,
    /// Lives until the next message or the end.
    arena: std.heap.ArenaAllocator,
    helo_buf: [255]u8 = undefined,
    helo_len: usize = 0,
    /// It said EHLO.
    extended: bool = false,
    greeted: bool = false,
    from: ?[]const u8 = null,
    utf8: bool = false,
    to: std.ArrayList([]const u8) = .empty,
    errors: usize = 0,
    idle: usize = 0,

    pub fn init(gpa: Allocator, config: *const Config, handler: Handler, transport: line.Transport) Session {
        std.debug.assert(smtp.isHostOrLiteral(config.name));
        return .{ .config = config, .handler = handler, .in = .{ .transport = transport }, .arena = .init(gpa) };
    }

    pub fn deinit(s: *Session) void {
        s.arena.deinit();
    }

    /// What the client called itself: a host name or an address literal, and not checked.
    pub fn helo(s: *const Session) []const u8 {
        return s.helo_buf[0..s.helo_len];
    }

    pub fn isSecure(s: *const Session) bool {
        return s.in.transport.secure;
    }

    /// Everything said before TLS is forgotten (RFC 3207 section 4.2).
    pub fn secured(s: *Session, transport: line.Transport) void {
        std.debug.assert(transport.secure and s.in.isEmpty());
        s.in = .{ .transport = transport };
        s.helo_len = 0;
        s.extended = false;
        s.reset();
    }

    pub const Error = line.Error || Allocator.Error;

    /// Until the client leaves or misbehaves. `error.Closed`: it left without QUIT.
    pub fn run(s: *Session) Error!End {
        if (!s.greeted) {
            s.greeted = true;
            try s.say(220, "", &.{ s.config.name, " ESMTP" });
        }
        while (true) {
            const l = s.in.line() catch |e| switch (e) {
                error.BadLine => {
                    try s.say(500, "5.5.2 ", &.{"line too long, or not ended with CRLF"});
                    return .closed;
                },
                else => |x| return x,
            };
            if (try s.command(l)) |end| return end;
            if (s.errors >= s.config.max_errors or s.idle >= s.config.max_idle_commands) {
                try s.say(421, "4.7.0 ", &.{"too many commands"});
                return .closed;
            }
        }
    }

    const Command = enum { HELO, EHLO, MAIL, RCPT, DATA, RSET, NOOP, QUIT, VRFY, STARTTLS };

    fn command(s: *Session, l: []const u8) Error!?End {
        const end = std.mem.indexOfScalar(u8, l, ' ') orelse l.len;
        const args = std.mem.trim(u8, l[end..], " ");
        const verb = verb: {
            var buf: [8]u8 = undefined;
            if (end > buf.len) break :verb null;
            break :verb std.meta.stringToEnum(Command, std.ascii.upperString(&buf, l[0..end]));
        } orelse {
            // A browser that was made to talk to this port.
            for ([_][]const u8{ "GET", "POST", "PUT", "CONNECT", "HOST:" }) |w| if (std.ascii.eqlIgnoreCase(l[0..end], w)) {
                try s.say(500, "5.5.2 ", &.{"this is SMTP"});
                return .closed;
            };
            return s.bad(500, "5.5.2 ", "unknown command");
        };
        s.idle += 1;
        for (l) |c| if (text.isControl(c)) return s.bad(501, "5.5.2 ", "control character");
        switch (verb) {
            .HELO, .EHLO => {
                if (try s.early()) return .closed;
                if (args.len > s.helo_buf.len or !smtp.isHostOrLiteral(args)) return s.bad(501, "5.5.4 ", "a host name or address, please");
                @memcpy(s.helo_buf[0..args.len], args);
                s.helo_len = args.len;
                s.extended = verb == .EHLO;
                s.reset();
                if (verb == .HELO) try s.say(250, "", &.{s.config.name}) else try s.offer();
            },
            .MAIL => return s.mail(args),
            .RCPT => return s.rcpt(args),
            .DATA => return s.data(args),
            .RSET => {
                s.reset();
                try s.say(250, "2.0.0 ", &.{"ok"});
            },
            .NOOP => try s.say(250, "2.0.0 ", &.{"ok"}),
            // Whether an address exists is not told.
            .VRFY => try s.say(252, "2.5.2 ", &.{"send a message and see"}),
            .QUIT => {
                try s.say(221, "2.0.0 ", &.{"bye"});
                return .closed;
            },
            .STARTTLS => {
                if (!s.config.starttls or s.isSecure()) return s.bad(502, "5.5.1 ", "not available");
                if (args.len != 0) return s.bad(501, "5.5.4 ", "no arguments, please");
                // Commands sent in the clear must not be taken for encrypted ones.
                if (try s.early()) return .closed;
                try s.say(220, "2.0.0 ", &.{"go ahead"});
                return .start_tls;
            },
        }
        return null;
    }

    /// Whether the client sent more before it could know the answer. After these commands no
    /// honest one does (RFC 2920 section 3.1).
    fn early(s: *Session) Error!bool {
        if (s.in.isEmpty()) return false;
        try s.say(554, "5.5.0 ", &.{"you did not wait for the answer"});
        return true;
    }

    fn offer(s: *Session) Error!void {
        var buf: [600]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.print("250-{s}\r\n250-PIPELINING\r\n250-SIZE {d}\r\n", .{ s.config.name, s.config.max_message }) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE the name has at most 253 bytes
        if (s.config.starttls and !s.isSecure()) w.writeAll("250-STARTTLS\r\n") catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE as above
        w.writeAll("250-ENHANCEDSTATUSCODES\r\n250-8BITMIME\r\n250 SMTPUTF8\r\n") catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE as above
        try s.in.transport.sendAll(w.buffered());
    }

    fn mail(s: *Session, args: []const u8) Error!?End {
        if (s.helo_len == 0) return s.bad(503, "5.5.1 ", "say EHLO first");
        if (s.config.require_tls and !s.isSecure()) return s.bad(530, "5.7.0 ", "say STARTTLS first");
        if (s.from != null) return s.bad(503, "5.5.1 ", "there is a sender already");
        const path = parsePath(args, "FROM:") orelse return s.bad(501, "5.5.4 ", "MAIL FROM:<address>, please");
        var utf8 = false;
        var it = std.mem.tokenizeScalar(u8, path.rest, ' ');
        while (it.next()) |p| {
            const eq = std.ascii.eqlIgnoreCase;
            if (s.extended and std.ascii.startsWithIgnoreCase(p, "SIZE=")) {
                const digits = p["SIZE=".len..];
                for (digits) |c| if (!std.ascii.isDigit(c)) return s.bad(501, "5.5.4 ", "bad SIZE");
                const n = std.fmt.parseInt(u64, digits, 10) catch return s.bad(501, "5.5.4 ", "bad SIZE");
                if (n > s.config.max_message) {
                    try s.say(552, "5.3.4 ", &.{"message too large"});
                    return null;
                }
            } else if (s.extended and eq(p, "SMTPUTF8")) {
                utf8 = true;
            } else if (!s.extended or !eq(p, "BODY=8BITMIME") and !eq(p, "BODY=7BIT")) return s.bad(555, "5.5.4 ", "unknown parameter");
        }
        if (path.address.len != 0) {
            const needs = smtp.checkAddress(path.address) catch return s.bad(553, "5.1.7 ", "bad address");
            if (needs and !utf8) return s.bad(553, "5.6.7 ", "SMTPUTF8 is needed for this address");
        }
        if (s.handler.senderFn(s.handler.ctx, s, path.address)) |r| return s.refuse(r);
        s.from = try s.arena.allocator().dupe(u8, path.address);
        s.utf8 = utf8;
        try s.say(250, "2.1.0 ", &.{"ok"});
        return null;
    }

    fn rcpt(s: *Session, args: []const u8) Error!?End {
        if (s.from == null) return s.bad(503, "5.5.1 ", "say MAIL first");
        const path = parsePath(args, "TO:") orelse return s.bad(501, "5.5.4 ", "RCPT TO:<address>, please");
        if (path.rest.len != 0) return s.bad(555, "5.5.4 ", "unknown parameter");
        // Every host has a postmaster, who needs no domain (section 4.5.1).
        if (!std.ascii.eqlIgnoreCase(path.address, "postmaster")) {
            const needs = smtp.checkAddress(path.address) catch return s.bad(553, "5.1.3 ", "bad address");
            if (needs and !s.utf8) return s.bad(553, "5.6.7 ", "SMTPUTF8 is needed for this address");
        }
        if (s.to.items.len >= s.config.max_recipients) {
            try s.say(452, "4.5.3 ", &.{"too many recipients"});
            return null;
        }
        if (s.handler.recipientFn(s.handler.ctx, s, path.address)) |r| {
            s.errors += 1; // guessing addresses
            return s.refuse(r);
        }
        const a = s.arena.allocator();
        try s.to.append(a, try a.dupe(u8, path.address));
        try s.say(250, "2.1.5 ", &.{"ok"});
        return null;
    }

    fn data(s: *Session, args: []const u8) Error!?End {
        if (args.len != 0) return s.bad(501, "5.5.4 ", "no arguments, please");
        if (s.to.items.len == 0) return s.bad(503, "5.5.1 ", "say MAIL and RCPT first");
        if (try s.early()) return .closed;
        try s.say(354, "", &.{"go ahead, and end with a dot"});
        s.idle = 0;
        const max = s.config.max_message;
        var body: Body = .{ .max = max };
        while (!body.done) {
            // Read past what is too much, but not forever.
            if (body.seen > max *| 2 +| (1 << 20)) {
                try s.say(552, "5.3.4 ", &.{"message too large"});
                return .closed;
            }
            const bytes = try s.in.some(4096);
            const used = try body.feed(s.arena.allocator(), bytes);
            s.in.start -= bytes.len - used;
        }
        s.errors += 1;
        if (body.bare) {
            try s.say(554, "5.6.0 ", &.{"a CR or LF that is not part of a CRLF"});
        } else if (body.too_large) {
            try s.say(552, "5.3.4 ", &.{"message too large"});
        } else if (s.handler.messageFn(s.handler.ctx, s, .{ .from = s.from.?, .to = s.to.items, .utf8 = s.utf8 }, body.out.items)) |r| {
            if (try s.refuse(r)) |end| return end;
        } else {
            s.errors = 0;
            try s.say(250, "2.0.0 ", &.{"ok"});
        }
        s.reset();
        return null;
    }

    fn reset(s: *Session) void {
        s.from = null;
        s.utf8 = false;
        s.to = .empty;
        _ = s.arena.reset(.free_all);
    }

    fn refuse(s: *Session, r: Refusal) Error!?End {
        const code = if (r.code >= 400 and r.code <= 599) r.code else 451;
        try s.say(code, "", &.{r.text});
        return if (code == 421) .closed else null;
    }

    fn bad(s: *Session, code: u16, enhanced: []const u8, why: []const u8) Error!?End {
        s.errors += 1;
        try s.say(code, enhanced, &.{why});
        return null;
    }

    /// One line, whatever is in the pieces.
    fn say(s: *Session, code: u16, enhanced: []const u8, pieces: []const []const u8) Error!void {
        var buf: [512]u8 = undefined;
        var n: usize = 0;
        var digits: [4]u8 = undefined;
        const start = std.fmt.bufPrint(&digits, "{d} ", .{code}) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE codes have three digits
        for ([_][]const []const u8{ &.{ start, enhanced }, pieces }) |list| for (list) |p| for (p) |c| {
            if (n == buf.len - 2) break;
            buf[n] = if (c < ' ' or c >= 0x7f) '?' else c;
            n += 1;
        };
        buf[n..][0..2].* = "\r\n".*;
        try s.in.transport.sendAll(buf[0 .. n + 2]);
    }

    /// A Received field with its line end (section 4.4), to put in front of the message. `ip` is
    /// where the connection came from; `id` is yours, letters and digits.
    pub fn received(s: *const Session, a: Allocator, ip: spf.Ip, id: []const u8, when: date.Date) (Allocator.Error || error{ BadId, BadDate })![]const u8 {
        for (id) |c| if (!std.ascii.isAlphanumeric(c)) return error.BadId;
        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        if (!when.writable()) return error.BadDate;
        writeReceived(s, w, ip, id, when) catch return error.OutOfMemory;
        return out.written();
    }

    fn writeReceived(s: *const Session, w: *std.Io.Writer, ip: spf.Ip, id: []const u8, when: date.Date) std.Io.Writer.Error!void {
        // The names of RFC 3848 and RFC 6531 section 4.3.
        const protocol = if (!s.extended) "SMTP" else if (s.utf8) if (s.isSecure()) "UTF8SMTPS" else "UTF8SMTP" else if (s.isSecure()) "ESMTPS" else "ESMTP";
        try w.print("Received: from {s} ([{s}{f}])\r\n\tby {s} with {s}", .{ s.helo(), if (ip == .v6) "IPv6:" else "", ip, s.config.name, protocol });
        if (id.len != 0) try w.print(" id {s}", .{id});
        try w.writeAll(";\r\n\t");
        try w.print("{f}\r\n", .{when});
    }
};

/// "FROM:<address> parameters". Some clients put a space behind the colon.
fn parsePath(args: []const u8, comptime word: []const u8) ?struct { address: []const u8, rest: []const u8 } {
    if (!std.ascii.startsWithIgnoreCase(args, word)) return null;
    const s = std.mem.trimStart(u8, args[word.len..], " ");
    if (s.len < 2 or s[0] != '<') return null;
    var quoted = false;
    var i: usize = 1;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '"' => quoted = !quoted,
        '\\' => i += 1,
        '>' => if (!quoted) {
            const rest = s[i + 1 ..];
            if (rest.len != 0 and rest[0] != ' ') return null;
            return .{ .address = s[1..i], .rest = rest };
        },
        else => {},
    };
    return null;
}

/// What follows DATA, taken in pieces of any size. The dots that were doubled are single again.
const Body = struct {
    max: usize,
    out: text.List = .empty,
    state: enum { start, dot, dot_cr, inside, cr } = .start,
    seen: usize = 0,
    bare: bool = false,
    too_large: bool = false,
    done: bool = false,

    /// Returns how many bytes belonged to the message.
    fn feed(b: *Body, a: Allocator, bytes: []const u8) Allocator.Error!usize {
        for (bytes, 1..) |c, n| {
            b.seen += 1;
            switch (b.state) {
                .start => switch (c) {
                    '.' => b.state = .dot,
                    else => try b.ordinary(a, c),
                },
                .dot => switch (c) {
                    '\r' => b.state = .dot_cr,
                    // A dot in front of something else is taken away, whatever it is.
                    else => try b.ordinary(a, c),
                },
                .dot_cr => {
                    if (c == '\n') {
                        b.done = true;
                        return n;
                    }
                    b.bare = true;
                    try b.ordinary(a, c);
                },
                .inside => try b.ordinary(a, c),
                .cr => if (c == '\n') {
                    try b.put(a, "\r\n");
                    b.state = .start;
                } else {
                    b.bare = true;
                    try b.ordinary(a, c);
                },
            }
        }
        return bytes.len;
    }

    fn ordinary(b: *Body, a: Allocator, c: u8) Allocator.Error!void {
        b.state = .inside;
        switch (c) {
            '\r' => b.state = .cr,
            '\n' => b.bare = true,
            else => try b.put(a, &.{c}),
        }
    }

    fn put(b: *Body, a: Allocator, s: []const u8) Allocator.Error!void {
        // Nothing more is kept of a message that will be refused.
        if (b.bare or b.too_large) return;
        if (b.out.items.len + s.len > b.max) {
            b.too_large = true;
            b.out.clearAndFree(a);
            return;
        }
        try b.out.appendSlice(a, s);
    }
};

const t = std.testing;

const Test = struct {
    arena: std.heap.ArenaAllocator = .init(t.allocator),
    sent: std.Io.Writer.Allocating = .init(t.allocator),
    script: line.Script = undefined,
    config: Config = .{ .name = "mx.b.example" },
    messages: std.ArrayList(struct { from: []const u8, to: usize, bytes: []const u8 }) = .empty,

    fn deinit(x: *Test) void {
        x.arena.deinit();
        x.sent.deinit();
    }

    fn session(x: *Test, peer: []const u8, piece: usize) Session {
        x.script = .{ .peer = peer, .piece = piece, .by_line = true, .sent_to = &x.sent.writer };
        x.sent.clearRetainingCapacity();
        x.messages = .empty;
        return .init(t.allocator, &x.config, .{ .ctx = x, .recipientFn = recipient, .messageFn = message }, x.script.transport());
    }

    /// The codes of the answers, and how it ended.
    fn talk(x: *Test, peer: []const u8, piece: usize) ![]const u8 {
        var s = x.session(peer, piece);
        defer s.deinit();
        const end = s.run();
        return x.codes(if (end) |e| @tagName(e) else |e| @errorName(e));
    }

    fn codes(x: *Test, end: []const u8) ![]const u8 {
        const a = x.arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitSequence(u8, x.sent.written(), "\r\n");
        while (it.next()) |l| if (l.len > 3 and l[3] == ' ') try out.print(a, "{s} ", .{l[0..3]});
        try out.appendSlice(a, end);
        return out.items;
    }

    fn recipient(_: *anyopaque, _: *const Session, address: []const u8) ?Refusal {
        if (std.ascii.eqlIgnoreCase(address, "postmaster")) return null;
        return if (std.ascii.endsWithIgnoreCase(address, "@b.example")) null else .{ .code = 550, .text = "5.7.1 no\r\n250 relaying" };
    }

    fn message(ctx: *anyopaque, _: *const Session, e: Envelope, bytes: []const u8) ?Refusal {
        const x: *Test = @ptrCast(@alignCast(ctx));
        const a = x.arena.allocator();
        if (std.mem.indexOf(u8, bytes, "refuse me") != null) return .{ .code = 7, .text = "x" };
        x.messages.append(a, .{ .from = a.dupe(u8, e.from) catch return .{ .code = 451, .text = "" }, .to = e.to.len, .bytes = a.dupe(u8, bytes) catch return .{ .code = 451, .text = "" } }) catch return .{ .code = 451, .text = "" };
        return null;
    }
};

const begin = "EHLO c.example\r\nMAIL FROM:<a@a.example>\r\nRCPT TO:<b@b.example>\r\nDATA\r\n";

test "RFC 5321 appendix D.1, received" {
    var x: Test = .{};
    defer x.deinit();
    for ([_]usize{ 1, 5, 1000 }) |piece| {
        try t.expectEqualStrings("220 250 250 250 550 354 250 221 closed", try x.talk("EHLO bar.com\r\nMAIL FROM:<Smith@bar.com>\r\nRCPT TO:<Jones@b.example>\r\nRCPT TO:<Green@foo.com>\r\nDATA\r\n" ++
            "Blah blah blah...\r\n....etc. etc. etc.\r\n.\r\nQUIT\r\n", piece));
        try t.expectEqual(1, x.messages.items.len);
        try t.expectEqualStrings("Blah blah blah...\r\n...etc. etc. etc.\r\n", x.messages.items[0].bytes);
        try t.expectEqualStrings("Smith@bar.com", x.messages.items[0].from);
        try t.expect(std.mem.indexOf(u8, x.sent.written(), "550 5.7.1 no??250 relaying\r\n") != null);
    }
}

test "only CRLF . CRLF ends a message" {
    var x: Test = .{};
    defer x.deinit();
    const inner = "MAIL FROM:<evil@a.example>\r\nRCPT TO:<b@b.example>\r\nDATA\r\nsecond\r\n.\r\n";
    // What other programs have taken for an end, or passed on as something that is one.
    for ([_][]const u8{ "\n.\n", "\n.\r\n", "\r\n.\n", "\r.\r", "\r\n.\r", "\r.\r\n", "\r\n.\r\r\n", "\n\r.\r\n", "\r\n\x00.\r\n", "\r\n.\x00\r\n", "\r\r\n.\n", "\r\n.\r\x00\n", "\r\n .\r\n", "\r\n. \r\n" }) |fake| {
        for ([_]usize{ 1, 1000 }) |piece| {
            const codes = try x.talk(try std.mem.concat(x.arena.allocator(), u8, &.{ begin, "first", fake, inner, "QUIT\r\n" }), piece);
            const harmless = std.mem.indexOfAny(u8, fake, "\x00 ") != null and std.mem.indexOf(u8, fake, "\r\x00") == null;
            try t.expectEqualStrings(if (harmless) "220 250 250 250 354 250 221 closed" else "220 250 250 250 354 554 221 closed", codes);
            try t.expectEqual(@as(usize, if (harmless) 1 else 0), x.messages.items.len);
        }
    }
    for ([_][2][]const u8{ .{ "", "" }, .{ "..\r\n", ".\r\n" }, .{ ".x\r\n", "x\r\n" }, .{ "\r\n", "\r\n" }, .{ "a\r\n...\r\nb\r\n", "a\r\n..\r\nb\r\n" } }) |c| {
        _ = try x.talk(try std.mem.concat(x.arena.allocator(), u8, &.{ begin, c[0], ".\r\nQUIT\r\n" }), 1);
        try t.expectEqualStrings(c[1], x.messages.items[0].bytes);
    }
}

test "commands" {
    var x: Test = .{};
    defer x.deinit();
    const hi = "EHLO c.example\r\n";
    const from = hi ++ "MAIL FROM:<>\r\n";
    const send = "MAIL FROM:<>\r\nRCPT TO:<b@b.example>\r\nDATA\r\n";
    for ([_][2][]const u8{
        .{ "", "220 Closed" },
        .{ "QUIT\r\n", "220 221 closed" },
        .{ "MAIL FROM:<a@a.example>\r\nRCPT TO:<b@b.example>\r\nDATA\r\n", "220 503 503 503 Closed" },
        .{ "HELO c.example\r\nmail from: <a@a.example>\r\nrcpt to:<POSTMASTER>\r\nNOOP x\r\nRSET\r\nDATA\r\nVRFY a\r\nHELP\r\n", "220 250 250 250 250 250 503 252 500 Closed" },
        .{ "NOOP a\x01b\r\nNOOP a\x00\r\n", "220 501 501 Closed" },
        .{ "HELO c.example\r\nMAIL FROM:<a@a.example> SIZE=1\r\n", "220 250 555 Closed" },
        .{ "EHLO\r\nEHLO a b\r\nEHLO a\tb\r\nEHLO [192.0.2.1]\r\n", "220 501 501 501 250 Closed" },
        .{ from ++ "MAIL FROM:<>\r\nDATA\r\n", "220 250 250 503 503 Closed" },
        .{ hi ++ "MAIL FROM:<a@a.example> SIZE=99 BODY=8BITMIME SMTPUTF8\r\nRCPT TO:<\xc3\xa9@b.example>\r\n", "220 250 250 250 Closed" },
        .{ hi ++ "MAIL FROM:<\xc3\xa9@a.example>\r\nMAIL FROM:<a@a.example> SIZE=99999999\r\nMAIL FROM:<a@a.example> SIZE=-1\r\nMAIL FROM:<a@a.example> SIZE=\r\nMAIL FROM:<a@a.example> X=1\r\n", "220 250 553 552 501 501 555 Closed" },
        .{ hi ++ "MAIL FROM:a@a.example\r\nMAIL FROM:<a@a.example\r\nMAIL FROM:<a@a.example>x\r\nMAIL FROM:<a>\r\nMAIL <a@a.example>\r\nMAIL FROM:<@x.example:a@a.example>\r\n", "220 250 501 501 501 553 501 553 Closed" },
        .{ from ++ "RCPT TO:<\xc3\xa9@b.example>\r\n", "220 250 250 553 Closed" },
        .{ from ++ "RCPT TO:<\"a>b\"@b.example>\r\nRCPT TO:<\"a\\\"@b.example>\r\nRCPT TO:<>\r\nRCPT TO:<b@b.example> X\r\n", "220 250 250 250 501 553 555 Closed" },
        .{ "GET / HTTP/1.1\r\nHost: x\r\n", "220 500 closed" },
        .{ "EHLO c.example\nMAIL", "220 500 closed" },
        .{ "NOOP\rQUIT\r\n", "220 500 closed" },
        .{ repeat("x\r\n", 20), "220 " ++ comptime repeat("500 ", 10) ++ "421 closed" },
        .{ repeat("NOOP\r\n", 300), "220 " ++ comptime repeat("250 ", 200) ++ "421 closed" },
        .{ "STARTTLS\r\n", "220 502 Closed" },
        .{ begin ++ "x\r\n.\r\n" ++ "DATA\r\nMAIL FROM:<>\r\n", "220 250 250 250 354 250 503 250 Closed" },
        .{ begin ++ "refuse me\r\n.\r\n", "220 250 250 250 354 451 Closed" },
        .{ hi ++ repeat(send ++ "refuse me\r\n.\r\n", 11), "220 250 " ++ comptime repeat("250 250 354 451 ", 10) ++ "421 closed" },
        .{ hi ++ repeat(send ++ "x\n\r\n.\r\n", 11), "220 250 " ++ comptime repeat("250 250 354 554 ", 10) ++ "421 closed" },
        .{ begin ++ "x\r\n.\r", "220 250 250 250 354 Closed" },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try t.expectEqualStrings(c[1], try x.talk(c[0], 1000));
    }
    const one = "MAIL FROM:<>\r\nRCPT TO:<b@c.example>\r\nRCPT TO:<b@b.example>\r\nDATA\r\nx\r\n.\r\n";
    try t.expectEqualStrings("220 250 " ++ comptime repeat("250 550 250 354 250 ", 12) ++ "Closed", try x.talk(hi ++ comptime repeat(one, 12), 1000));
    try t.expectEqualStrings("220 250 250 " ++ comptime repeat("550 ", 10) ++ "421 closed", try x.talk(from ++ comptime repeat("RCPT TO:<b@c.example>\r\n", 12), 1000));
    x.config.max_recipients = 2;
    try t.expectEqualStrings("220 250 250 250 250 452 354 250 Closed", try x.talk(from ++ repeat("RCPT TO:<b@b.example>\r\n", 3) ++ "DATA\r\nx\r\n.\r\n", 1000));
    try t.expectEqual(2, x.messages.items[0].to);
}

test "limits and answers not waited for" {
    var x: Test = .{ .config = .{ .name = "mx.b.example", .max_message = 100 } };
    defer x.deinit();
    const full = @as([98]u8, @splat('x')) ++ "\r\n";
    try t.expectEqualStrings("220 250 250 250 354 250 Closed", try x.talk(begin ++ full ++ ".\r\n", 1000));
    try t.expectEqualStrings("220 250 250 250 354 552 250 Closed", try x.talk(begin ++ "x" ++ full ++ ".\r\nNOOP\r\n", 1000));
    // Endless.
    const a = x.arena.allocator();
    const much = try a.alloc(u8, 3 << 20);
    @memset(much, 'x');
    try t.expectEqualStrings("220 250 250 250 354 552 closed", try x.talk(try std.mem.concat(a, u8, &.{ begin, much }), 1 << 20));

    for ([_][2][]const u8{
        .{ "EHLO c.example\r\nMAIL FROM:<>\r\n", "220 554 closed" },
        .{ begin ++ "x\r\n.\r\n", "220 554 closed" },
    }) |c| {
        var s = x.session(c[0], 1000);
        defer s.deinit();
        x.script.by_line = false;
        try t.expectEqualStrings(c[1], try x.codes(@tagName(try s.run())));
    }
    // MAIL, RCPT and DATA may come together, the message may not.
    for ([_][]const u8{ "", "x\r\n.\r\n" }, [_][]const u8{ "220 250 250 250 354 Closed", "220 250 250 250 554 closed" }) |more, want| {
        var s = x.session("EHLO c.example\r\n", 1000);
        defer s.deinit();
        try t.expectError(error.Closed, s.run());
        x.script.peer = try std.mem.concat(a, u8, &.{ begin["EHLO c.example\r\n".len..], more });
        x.script.by_line = false;
        const end = s.run();
        try t.expectEqualStrings(want, try x.codes(if (end) |e| @tagName(e) else |e| @errorName(e)));
    }
}

test "STARTTLS, received" {
    var x: Test = .{ .config = .{ .name = "mx.b.example", .starttls = true, .require_tls = true } };
    defer x.deinit();
    const a = x.arena.allocator();
    var s = x.session("EHLO c.example\r\nMAIL FROM:<>\r\nSTARTTLS x\r\nSTARTTLS\r\n", 1000);
    defer s.deinit();
    try t.expectEqual(End.start_tls, try s.run());
    try t.expectEqualStrings("220 250 530 501 220 ", try x.codes(""));
    try t.expect(std.mem.indexOf(u8, x.sent.written(), "250-STARTTLS\r\n") != null);
    x.sent.clearRetainingCapacity();
    x.script.peer = "MAIL FROM:<>\r\nEHLO d.example\r\nSTARTTLS\r\nMAIL FROM:<>\r\n";
    var secure = x.script.transport();
    secure.secure = true;
    s.secured(secure);
    try t.expectError(error.Closed, s.run());
    try t.expectEqualStrings("503 250 502 250 ", try x.codes(""));
    try t.expect(std.mem.indexOf(u8, x.sent.written(), "STARTTLS") == null);
    const when: date.Date = .{ .unix = 0 };
    try t.expectEqualStrings("Received: from d.example ([192.0.2.1])\r\n\tby mx.b.example with ESMTPS id a1;\r\n\tThu, 1 Jan 1970 00:00:00 +0000\r\n", try s.received(a, try .parse("192.0.2.1"), "a1", when));
    try t.expect(std.mem.indexOf(u8, try s.received(a, try .parse("2001:db8::1"), "", when), "([IPv6:2001:db8::1])\r\n\tby mx.b.example with ESMTPS;\r\n") != null);
    try t.expectError(error.BadId, s.received(a, try .parse("192.0.2.1"), "a\r\n", when));

    // Commands that come with STARTTLS are not taken into the encrypted part.
    var early = x.session("STARTTLS\r\nEHLO evil.example\r\n", 1000);
    defer early.deinit();
    x.script.by_line = false;
    try t.expectEqual(End.closed, try early.run());
}

fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    return &struct {
        const all = blk: {
            var out: [s.len * n]u8 = undefined;
            for (0..n) |i| out[i * s.len ..][0..s.len].* = s[0..s.len].*;
            break :blk out;
        };
    }.all;
}
