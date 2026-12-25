//! Damaged conversations with SMTP and IMAP peers, in pieces of every size, and damaged
//! structures, challenges and policies directly before an unreadable page.

const std = @import("std");
const t = std.testing;
const mail = @import("zig_mail");
const Guarded = @import("guarded.zig").Guarded;
const Script = mail.line.Script;
const imap = mail.imap;
const data = mail.imap_data;

fn cases(comptime n: usize) usize {
    return n * @import("settings").fuzz_share / 100;
}

const pieces = [_][]const u8{
    "\r\n", "\r",   "\n",         ".",    "\r\n.\r\n", " ",     "(",         ")", "\"",         "\\",         "{3}\r\n", "{99999999999}\r\n", "{0}\r\n", "~{1}\r\n", "[",   "]",            "NIL",      "*",        "* ",       "+ ",         "+\r\n",       "A1 ", "A2 OK\r\n", "A3 OK\r\n", "* BYE x\r\n", "* 1 EXPUNGE\r\n",
    "\x00", "\xff", "250 ok\r\n", "250-", "421 x\r\n", "354 x", "550 x\r\n", "0", "4294967295", "4294967296", ":",       ",",                 "BODY[]",  "UID 1",    "<1>", "STARTTLS\r\n", "DATA\r\n", "RSET\r\n", "QUIT\r\n", "EHLO x\r\n", "MAIL FROM:<", ">",   "RCPT TO:<", "@",         "&",           "&AOk-",
};

fn damage(a: std.mem.Allocator, r: std.Random, seed: []const u8) ![]u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, seed);
    for (0..r.uintLessThan(usize, 5)) |_| {
        const at = r.uintAtMost(usize, s.items.len);
        const cut = @min(r.uintLessThan(usize, 12), s.items.len - at);
        switch (r.uintLessThan(u8, 5)) {
            0 => if (at < s.items.len) {
                s.items[at] = r.int(u8);
            },
            1 => try s.replaceRange(a, at, cut, ""),
            2, 3 => try s.insertSlice(a, at, pieces[r.uintLessThan(usize, pieces.len)]),
            else => if (r.uintLessThan(u8, 4) == 0) {
                s.items.len = at;
            },
        }
    }
    return s.items;
}

const zeros: mail.Entropy = .{ .ctx = null, .fillFn = struct {
    fn f(_: ?*anyopaque, out: []u8) void {
        @memset(out, 0);
    }
}.f };
const tim: mail.sasl.Credentials = .{ .user = "user", .secret = .{ .password = "pencil" } };

const smtp_seed = "220 mx.b.example ESMTP\r\n250-mx.b.example\r\n250-PIPELINING\r\n250-SIZE 1000\r\n250-8BITMIME\r\n250-SMTPUTF8\r\n250 AUTH PLAIN LOGIN\r\n235 2.7.0 ok\r\n250 2.1.0 ok\r\n250 2.1.5 ok\r\n550 5.1.1 no\r\n354 go\r\n250 2.0.0 queued\r\n221 bye\r\n";

/// `bye`: with the farewell, in which errors do not count.
fn smtpClient(a: std.mem.Allocator, s: *Script, bye: bool) !void {
    var transport = s.transport();
    transport.secure = true;
    var c: mail.smtp.Client = .init(transport);
    defer if (bye) c.quit(a);
    try c.hello(a, "h.example");
    try c.login(a, tim, zeros);
    const o = try c.send(a, .{ .from = "a@a.example", .to = &.{ "b@b.example", "c@b.example" } }, "Subject: x\n\n.\nl\xc3\xa9n\n");
    // Accepted by the server means accepted for somebody.
    if (o.accepted) for (o.recipients) |r| {
        if (r.isPositive()) break;
    } else return error.TestUnexpectedResult;
}

const receiver_seed = "EHLO c.example\r\nMAIL FROM:<a@a.example> SIZE=10 BODY=8BITMIME\r\nRCPT TO:<b@b.example>\r\nRCPT TO:<\"x y\"@b.example>\r\nDATA\r\nSubject: x\r\n\r\n..\r\nend\r\n.\r\nRSET\r\nNOOP\r\nMAIL FROM:<> SMTPUTF8\r\nRCPT TO:<postmaster>\r\nDATA\r\n.\r\nVRFY x\r\nSTARTTLS\r\n";

const Taken = struct {
    fault: bool = false,

    fn recipient(_: *anyopaque, _: *const mail.smtp_server.Session, address: []const u8) ?mail.smtp_server.Refusal {
        return if (address.len % 7 == 3) .{ .code = 550, .text = address } else null;
    }

    fn message(ctx: *anyopaque, s: *const mail.smtp_server.Session, e: mail.smtp_server.Envelope, bytes: []const u8) ?mail.smtp_server.Refusal {
        const me: *Taken = @ptrCast(@alignCast(ctx));
        // Whoever gets it next finds one kind of line end, and the peer's name is only a name.
        for (bytes, 0..) |c, i| switch (c) {
            '\n' => if (i == 0 or bytes[i - 1] != '\r') {
                me.fault = true;
            },
            '\r' => if (i + 1 == bytes.len or bytes[i + 1] != '\n') {
                me.fault = true;
            },
            else => {},
        };
        if (e.to.len == 0 or bytes.len > s.config.max_message or !mail.smtp.isHostOrLiteral(s.helo())) me.fault = true;
        for (e.to) |x| if (mail.text.hasControl(x)) {
            me.fault = true;
        };
        return null;
    }
};

const imap_seed = "* OK [CAPABILITY IMAP4rev1 IMAP4rev2 AUTH=PLAIN] hi\r\nA1 OK [CAPABILITY IMAP4rev1 IDLE MOVE] in\r\n" ++
    "* LIST (\\HasNoChildren) \"/\" Entw&APw-rfe\r\n* LIST () NIL {3}\r\na\r\n\r\nA2 OK\r\n" ++
    "* 3 EXISTS\r\n* OK [UIDVALIDITY 5] x\r\n* OK [PERMANENTFLAGS (\\Seen \\*)] x\r\nA3 OK [READ-WRITE] done\r\n" ++
    "* STATUS INBOX (MESSAGES 3 UNSEEN 1)\r\nA4 OK\r\n* SEARCH 1 2 3 9\r\n* ESEARCH (TAG \"A5\") UID ALL 1:3,7\r\nA5 OK\r\n" ++
    "* 1 FETCH " ++ fetch_seed ++ "\r\n* 2 EXPUNGE\r\nA6 OK\r\n* OK [COPYUID 5 1:2 8:9] x\r\nA7 OK\r\n+ go\r\nA8 OK [APPENDUID 5 10] x\r\n+ idling\r\n* 4 EXISTS\r\nA9 OK\r\n* BYE x\r\nA10 OK\r\n";

const fetch_seed = "(UID 1 FLAGS (\\Seen $X) INTERNALDATE \"17-Jul-1996 02:44:25 -0700\" RFC822.SIZE 4286 ENVELOPE (\"d\" \"s\\\"\" ((\"n\" NIL \"m\" \"h\")) NIL NIL ((NIL NIL \"g\" NIL)(NIL NIL NIL NIL)) NIL NIL NIL {2}\r\nid)" ++
    " BODYSTRUCTURE ((\"text\" \"plain\" (\"charset\" \"utf-8\") NIL NIL \"7bit\" 1 1 NIL (\"inline\" NIL) NIL NIL)(\"message\" \"rfc822\" NIL NIL NIL \"7bit\" 9 (NIL NIL NIL NIL NIL NIL NIL NIL NIL NIL) (\"text\" \"a\" NIL NIL NIL \"7bit\" 1 1) 5) \"mixed\" (\"boundary\" \"x\")) BODY[] {10}\r\n0123456789 BODY[1.HEADER.FIELDS (To)]<0> \"x\")";

const sections = [_]data.Section{ .{}, .{ .part = &.{1}, .what = .fields, .names = &.{"To"}, .from = 0 } };

fn imapClient(a: std.mem.Allocator, s: *Script, bye: bool) !void {
    var transport = s.transport();
    transport.secure = true;
    var c: imap.Client = .init(transport);
    c.limits = .{ .response = 1 << 16, .command = 1 << 18, .items = 100 };
    defer if (bye) c.logout(a);
    try c.hello(a);
    if (c.state != .ready) return;
    try c.login(a, tim, zeros);
    // What makes no sense costs one call; go on until the connection is given up.
    const boxes = try maybe(&c, c.list(a, .{ .wire = "*" })) orelse &.{};
    for (boxes) |b| if (mail.text.hasControl(b.text) or !std.unicode.utf8ValidateSlice(b.text)) return error.TestUnexpectedResult;
    _ = try maybe(&c, c.select(a, .inbox, false)) orelse return;
    _ = try maybe(&c, c.status(a, .inbox));
    if (try maybe(&c, c.search(a, &.{.all}))) |found| {
        for (found, 0..) |r, i| if (r.first == 0 or r.first > r.last or i != 0 and r.first <= found[i - 1].last) return error.TestUnexpectedResult;
    }
    const wanted: data.Range = .{ .first = 1, .last = 5 };
    if (try maybe(&c, c.fetch(a, &.{wanted}, .{ .flags = true, .sections = &sections }))) |got| {
        for (got) |m| if (m.uid < 1 or m.uid > 5 or m.sections.len != sections.len) return error.TestUnexpectedResult;
    }
    _ = try maybe(&c, c.copy(a, &.{wanted}, if (boxes.len != 0) boxes[0].name else .inbox));
    _ = try maybe(&c, c.append(a, .inbox, "Subject: x\n\nx\n", .{ .seen = true }, .{ .unix = 0 }));
    if (!c.capabilities.idle) return;
    _ = try maybe(&c, c.idle(a)) orelse return;
    try c.idleNext(a);
    try c.idleDone(a);
}

fn maybe(c: *const imap.Client, r: anytype) !?@typeInfo(@TypeOf(r)).error_union.payload {
    return r catch |e| if (c.state == .broken or e == error.OutOfMemory) e else null;
}

fn isTest(e: anyerror) bool {
    return e == error.TestUnexpectedResult;
}

test "damaged conversations" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    for (0..cases(60_000)) |i| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const bytes = try damage(a, r, switch (i % 3) {
            0 => smtp_seed,
            1 => receiver_seed,
            else => imap_seed,
        });
        var s: Script = .{ .peer = bytes, .piece = switch (r.uintLessThan(u8, 3)) {
            0 => 1,
            1 => 1 + r.uintLessThan(usize, 40),
            else => 1 << 20,
        }, .by_line = i % 3 == 0 or r.boolean() };
        switch (i % 3) {
            0 => smtpClient(a, &s, true) catch |e| if (isTest(e)) return e,
            1 => {
                var taken: Taken = .{};
                var session: mail.smtp_server.Session = .init(t.allocator, &.{ .name = "mx.b.example", .max_message = 60, .starttls = r.boolean() }, .{ .ctx = &taken, .recipientFn = Taken.recipient, .messageFn = Taken.message }, s.transport());
                defer session.deinit();
                _ = session.run() catch {};
                try t.expect(!taken.fault);
            },
            else => imapClient(a, &s, true) catch |e| if (isTest(e)) return e,
        }
    }
}

test "damaged pieces of the protocols" {
    const g = try Guarded.init(8192);
    defer g.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(8);
    const r = prng.random();
    const policy = "version: STSv1\r\nmode: enforce\r\nmx: mail.example.com\r\nmx: *.example.net\r\nmax_age: 604800\r\n";
    const scram = "r=AAAAAAAAAAAAAAAAAAAAAAAAx,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096";
    for (0..cases(60_000)) |i| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const text = g.put(try damage(a, r, switch (i % 4) {
            0 => fetch_seed,
            1 => policy,
            2 => scram,
            else => "11,5:3,1:2,&U,BTFw-/&ZeVnLIqe-",
        }));
        switch (i % 4) {
            0 => {
                var l: data.Lexer = .{ .s = text };
                const m = data.Message.parse(a, &l, 1, &sections) catch null;
                if (m) |x| if (x.structure) |s| for ([_][]const u32{ &.{}, &.{1}, &.{ 2, 1 }, &.{ 2, 1, 1 } }) |p| {
                    _ = s.find(p);
                };
                l = .{ .s = text };
                l.skip() catch {};
                try t.expect(l.i <= text.len);
            },
            1 => {
                const p = mail.mta_sts.Policy.parse(a, text) catch continue;
                try t.expect(p.max_age <= 31557600 and !p.allows(""));
                _ = p.allows(text);
            },
            2 => {
                // The number of iterations is bounded, but still the slow part.
                if (std.mem.indexOf(u8, text, "i=4096") == null or text[text.len - 1] != '6') continue;
                var x: mail.sasl.Exchange = try .init(tim, .full, null, zeros);
                _ = try x.initial(a);
                _ = x.respond(a, text) catch continue;
                _ = x.respond(a, text) catch {};
                try t.expectError(error.ServerNotVerified, x.finish());
            },
            else => {
                const ranges = data.parseRanges(a, text) catch &.{};
                for (ranges, 0..) |x, n| try t.expect(x.first != 0 and x.first <= x.last and (n == 0 or x.first > ranges[n - 1].last));
                if (try data.decodeName(a, text)) |name| try t.expectEqualStrings(text, try data.encodeName(a, name));
            },
        }
    }
}

/// Never grows a block where it is: whether that works depends on what lies behind it, and then the
/// number of allocations would differ from one run to the next.
const moving: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = struct {
        fn f(_: *anyopaque, n: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
            return t.allocator.rawAlloc(n, alignment, ret);
        }
    }.f,
    .resize = std.mem.Allocator.noResize,
    .remap = std.mem.Allocator.noRemap,
    .free = struct {
        fn f(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
            t.allocator.rawFree(memory, alignment, ret);
        }
    }.f,
} };

test "running out of memory in a conversation" {
    try t.checkAllAllocationFailures(moving, struct {
        fn f(gpa: std.mem.Allocator) !void {
            for ([_]*const fn (std.mem.Allocator, *Script, bool) anyerror!void{ smtpClient, imapClient }, [_][]const u8{ smtp_seed, imap_seed }) |run, seed| {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                var s: Script = .{ .peer = seed, .by_line = true };
                run(arena.allocator(), &s, false) catch |e| return if (e == error.OutOfMemory) e else error.Wrong;
            }
            var taken: Taken = .{};
            var s: Script = .{ .peer = receiver_seed, .by_line = true };
            var session: mail.smtp_server.Session = .init(gpa, &.{ .name = "mx.b.example" }, .{ .ctx = &taken, .recipientFn = Taken.recipient, .messageFn = Taken.message }, s.transport());
            defer session.deinit();
            _ = session.run() catch |e| if (e == error.OutOfMemory) return e;
        }
    }.f, .{});
}
