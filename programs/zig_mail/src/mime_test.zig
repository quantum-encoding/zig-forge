//! Messages from outside: the RFCs' own examples, read and compared with what the RFCs say
//! about them.

const std = @import("std");
const t = std.testing;
const mail = @import("zig_mail");
const compose = mail.compose;

const file = @embedFile("rfc_messages.txt");

/// One of the examples, with CRLF line ends.
fn example(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    const head = try std.fmt.allocPrint(a, "%%%% {s}\n", .{name});
    const at = std.mem.indexOf(u8, file, head) orelse return error.NoSuchExample;
    const start = at + head.len;
    const end = std.mem.indexOfPos(u8, file, start, "%%%%") orelse file.len;
    return std.mem.replaceOwned(u8, a, file[start..end], "\n", "\r\n");
}

/// `name|local@domain`, groups as `name:...;`, separated by commas.
fn render(a: std.mem.Allocator, list: []const mail.Address) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const one = struct {
        fn f(al: std.mem.Allocator, o: *std.ArrayList(u8), m: mail.Mailbox) !void {
            try o.print(al, "{s}|{s}@{s},", .{ m.name, m.local, m.domain });
        }
    }.f;
    for (list) |x| switch (x) {
        .mailbox => |m| try one(a, &out, m),
        .group => |g| {
            try out.print(a, "{s}:", .{g.name});
            for (g.members) |m| try one(a, &out, m);
            try out.appendSlice(a, ";,");
        },
    };
    return out.items;
}

test "RFC 5322 appendix A" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const C = struct { n: u32, from: []const u8 = "John Doe|jdoe@machine.example,", to: []const u8 = "Mary Smith|mary@example.net,", cc: []const u8 = "", unix: i64 = 880127706, id: []const u8 = "1234@local.machine.example" };
    for ([_]C{
        .{ .n = 1 },
        .{ .n = 2 },
        .{ .n = 3, .from = "Joe Q. Public|john.q.public@example.com,", .to = "Mary Smith|mary@x.test,|jdoe@example.org,Who?|one@y.test,", .cc = "|boss@nil.test,Giant; \"Big\" Box|sysservices@example.net,", .unix = 1057049557, .id = "5678.21-Nov-1997@example.com" },
        .{ .n = 4, .from = "Pete|pete@silly.example,", .to = "A Group:Ed Jones|c@a.test,|joe@where.test,John|jdoe@one.test,;,", .cc = "Undisclosed recipients:;,", .unix = -27723426, .id = "testabcd.1234@silly.example" },
        .{ .n = 5 },
        .{ .n = 6, .from = "Mary Smith|mary@example.net,", .to = "John Doe|jdoe@machine.example,", .unix = 880128070, .id = "3456@example.net" },
        .{ .n = 7, .to = "Mary Smith: Personal Account|smith@home.example,", .unix = 880131600, .id = "abcd.1234@local.machine.test" },
        .{ .n = 8 },
        .{ .n = 9 },
        .{ .n = 10, .from = "John Doe|jdoe@node.example,", .id = "1234@local.node.example" },
        .{ .n = 11, .from = "Pete|pete@silly.test,", .to = "A Group:Chris Jones|c@public.example,|joe@example.org,John|jdoe@one.test,;,", .cc = "Hidden recipients:;,", .unix = -27723480, .id = "testabcd.1234@silly.test" },
        .{ .n = 12, .from = "Joe Q. Public|john.q.public@example.com,", .to = "Mary Smith|mary@example.net,|jdoe@test.example,", .unix = 1057049557, .id = "5678.21-Nov-1997@example.com" },
        .{ .n = 13, .unix = 880106106 },
        .{ .n = 14 },
    }) |c| {
        errdefer std.debug.print("example {d}\n", .{c.n});
        const m = try mail.Message.parse(a, try example(a, try std.fmt.allocPrint(a, "rfc5322-{d}", .{c.n})), .{});
        const r = m.root();
        try t.expectEqual(1, m.parts.len);
        try t.expect(!r.defects.any());
        try t.expectEqualStrings(c.from, try render(a, try r.addresses(a, "From")));
        try t.expectEqualStrings(c.to, try render(a, try r.addresses(a, "To")));
        try t.expectEqualStrings(c.cc, try render(a, try r.addresses(a, "Cc")));
        try t.expectEqual(c.unix, r.sentAt().?.unix);
        const ids = try mail.address.parseMessageIds(a, r.field("Message-ID").?.value);
        try t.expectEqual(1, ids.len);
        try t.expectEqualStrings(c.id, ids[0]);
        const body = if (c.n == 3 or c.n == 12) "Hi everyone.\r\n" else if (c.n == 4 or c.n == 11) "Testing.\r\n" else if (c.n == 6) "This is a reply to your hello.\r\n" else if (c.n == 7) "This is a reply to your reply.\r\n" else "This is a message just to say hello.\r\nSo, \"Hello\".\r\n";
        try t.expectEqualStrings(body, r.body);
    }
}

test "RFC 2049 appendix A" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const crlf = try example(a, "rfc2049");
    // The same with bare LF, as mailbox files have it.
    for ([_][]const u8{ crlf, try std.mem.replaceOwned(u8, a, crlf, "\r\n", "\n") }) |bytes| {
        const m = try mail.Message.parse(a, bytes, .{});
        const W = struct { u32, []const u8, mail.message.Encoding };
        const want = [_]W{
            .{ 0, "multipart/mixed", .identity },    .{ 1, "text/plain", .identity },
            .{ 1, "text/plain", .identity },         .{ 1, "multipart/parallel", .identity },
            .{ 2, "audio/basic", .base64 },          .{ 2, "image/jpeg", .base64 },
            .{ 1, "text/enriched", .identity },      .{ 1, "message/rfc822", .identity },
            .{ 2, "text/plain", .quoted_printable },
        };
        try t.expectEqual(want.len, m.parts.len);
        for (want, m.parts) |w, p| {
            try t.expectEqual(w[0], p.depth);
            try t.expectEqualStrings(w[1], p.content_type.main);
            try t.expectEqual(w[2], p.encoding);
            try t.expect(!p.defects.any());
        }
        try t.expectEqual(0, m.parts[1].fields.len);
        try t.expect(std.mem.endsWith(u8, m.parts[1].body, " next part.]"[0..]) or std.mem.endsWith(u8, m.parts[1].body, "next part.]\r\n") or std.mem.endsWith(u8, m.parts[1].body, "next part.]\n"));
        try t.expectEqualStrings("(subject in US-ASCII)", (try m.parts[8].textOf(a, "Subject")).?);
        var n: usize = 0;
        var it = m.children(m.root());
        while (it.next()) |_| n += 1;
        try t.expectEqual(5, n); // "This message contains five parts"
    }
}

test "RFC 2047 section 8" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "=?US-ASCII?Q?Keith_Moore?= <moore@cs.utk.edu>", "Keith Moore|moore@cs.utk.edu," },
        .{ "=?ISO-8859-1?Q?Keld_J=F8rn_Simonsen?= <keld@dkuug.dk>", "Keld J\u{f8}rn Simonsen|keld@dkuug.dk," },
        .{ "=?ISO-8859-1?Q?Andr=E9?= Pirard <PIRARD@vm1.ulg.ac.be>", "Andr\u{e9} Pirard|PIRARD@vm1.ulg.ac.be," },
        .{ "=?ISO-8859-1?Q?Olle_J=E4rnefors?= <ojarnef@admin.kth.se>", "Olle J\u{e4}rnefors|ojarnef@admin.kth.se," },
        .{ "=?ISO-8859-1?Q?Patrik_F=E4ltstr=F6m?= <paf@nada.kth.se>", "Patrik F\u{e4}ltstr\u{f6}m|paf@nada.kth.se," },
        .{ "Nathaniel Borenstein <nsb@thumper.bellcore.com>\r\n (=?iso-8859-8?b?7eXs+SDv4SDp7Oj08A==?=)", "Nathaniel Borenstein|nsb@thumper.bellcore.com," },
        .{ "nsb@thumper.bellcore.com (=?iso-8859-8?b?7eXs+SDv4SDp7Oj08A==?=)", "\u{5dd}\u{5d5}\u{5dc}\u{5e9} \u{5df}\u{5d1} \u{5d9}\u{5dc}\u{5d8}\u{5e4}\u{5e0}|nsb@thumper.bellcore.com," },
        // RFC 2231 section 5.
        .{ "=?US-ASCII*EN?Q?Keith_Moore?= <moore@cs.utk.edu>", "Keith Moore|moore@cs.utk.edu," },
    }) |c| try t.expectEqualStrings(c[1], try render(a, try mail.address.parseList(a, c[0])));
    for ([_][2][]const u8{
        .{ "=?ISO-8859-1?B?SWYgeW91IGNhbiByZWFkIHRoaXMgeW8=?=\r\n =?ISO-8859-2?B?dSB1bmRlcnN0YW5kIHRoZSBleGFtcGxlLg==?=", "If you can read this you understand the example." },
        .{ "=?ISO-8859-1?Q?a?=", "a" },
        .{ "=?ISO-8859-1?Q?a?= b", "a b" },
        .{ "=?ISO-8859-1?Q?a?= =?ISO-8859-1?Q?b?=", "ab" },
        .{ "=?ISO-8859-1?Q?a?=  =?ISO-8859-1?Q?b?=", "ab" },
        .{ "=?ISO-8859-1?Q?a?=\r\n    =?ISO-8859-1?Q?b?=", "ab" },
        .{ "=?ISO-8859-1?Q?a_b?=", "a b" },
        .{ "=?ISO-8859-1?Q?a?= =?ISO-8859-2?Q?_b?=", "a b" },
    }) |c| try t.expectEqualStrings(c[1], try mail.encoded_word.decode(a, try mail.header.unfold(a, c[0])));
}

/// The shape of a message: depth and type of each part, and the defects.
fn shape(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var m = try mail.Message.parse(a, bytes, .{});
    defer m.deinit();
    var out: std.ArrayList(u8) = .empty;
    for (m.parts) |p| {
        try out.print(a, "{d}{s}", .{ p.depth, p.content_type.main });
        inline for (comptime std.meta.fieldNames(mail.message.Defects)) |n| if (@field(p.defects, n)) try out.print(a, "!{s}", .{n});
        if (p.first_child == null) try out.print(a, "[{s}]", .{p.body});
        try out.append(a, ' ');
    }
    return out.items;
}

test "odd multiparts" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ct = "Content-Type: multipart/mixed; boundary=b\n\n";
    for ([_][2][]const u8{
        .{ ct ++ "--b\n\n1\n--b\n\n2\n--b--\nafter\n--b\n\n3", "0multipart/mixed 1text/plain[1] 1text/plain[2] " },
        .{ ct ++ "--b\n\n1", "0multipart/mixed!unclosed 1text/plain[1] " },
        .{ ct ++ "nothing", "0multipart/mixed!no_parts[nothing] " },
        .{ ct ++ "--b--\n", "0multipart/mixed!no_parts[--b--\n] " },
        // An empty part, with and without its blank line.
        .{ ct ++ "--b\n\n--b\n--b--", "0multipart/mixed 1text/plain[] 1text/plain!header_unterminated[] " },
        // More on the line than white space, or less than the boundary: no delimiter.
        .{ ct ++ "--b \t\n\n--bb\n --b\n--b-\n--b--", "0multipart/mixed 1text/plain[--bb\n --b\n--b-] " },
        // The outer multipart's delimiter ends the inner one (RFC 2046 section 5.1.2).
        .{ ct ++ "--b\nContent-Type: multipart/x; boundary=c\n\n--c\n\n1\n--b\n\n2\n--b--", "0multipart/mixed 1multipart/x!unclosed 2text/plain[1] 1text/plain[2] " },
        // One boundary is the start of the other.
        .{ ct ++ "--b\nContent-Type: multipart/x; boundary=bb\n\n--bb\n\n1\n--bb--\n--b--", "0multipart/mixed 1multipart/x 2text/plain[1] " },
        // The same boundary inside: the inner one takes them all.
        .{ ct ++ "--b\nContent-Type: multipart/x; boundary=b\n\n--b\n\n1\n--b--\n--b--", "0multipart/mixed 1multipart/x 2text/plain[1] " },
        // A delimiter inside a header, and one that looks like a field.
        .{ ct ++ "--b\nX: 1\n--b\n\n2\n--b--", "0multipart/mixed 1text/plain!header_unterminated[] 1text/plain[2] " },
        .{ "Content-Type: multipart/x; boundary=\"b:c\"\n\n--b:c\nX: 1\n--b:c\n\n2\n--b:c--", "0multipart/x 1text/plain!header_unterminated[] 1text/plain[2] " },
        // Digests, attached messages, and one that is encoded.
        .{ "Content-Type: multipart/digest; boundary=b\n\n--b\n\nSubject: x\n\n1\n--b--", "0multipart/digest 1message/rfc822 2text/plain[1] " },
        .{ "Content-Type: message/rfc822\nContent-Transfer-Encoding: base64\n\nQQ==", "0message/rfc822!bad_encoding[QQ==] " },
        .{ "Content-Type: multipart/x; boundary=b\nContent-Transfer-Encoding: base64\n\n--b\n\n1\n--b--", "0multipart/x!bad_encoding 1text/plain[1] " },
        // Types that cannot be read.
        .{ "Content-Type: multipart/mixed\n\n--b\n\n1\n--b--", "0multipart/mixed!no_boundary[--b\n\n1\n--b--] " },
        .{ "Content-Type: nonsense\n\nx", "0text/plain!bad_content_type[x] " },
        .{ "Content-Type: a/b\nContent-Type: text/html\n\nx", "0a/b!bad_content_type[x] " },
        .{ "X: 1\rFrom: a@b\n\nx\ry", "0text/plain!bare_cr[x\ry] " },
        .{ "X: 1\n\r\r\nx", "0text/plain!header_unterminated!bare_cr[\r\r\nx] " },
        .{ "X: 1\r\n\r\nx\ry", "0text/plain[x\ry] " },
        // No header, no message.
        .{ "x\n\ny", "0text/plain!header_unterminated[x\n\ny] " },
        .{ "", "0text/plain!header_unterminated[] " },
        .{ "\nx", "0text/plain[x] " },
        .{ "From a@b Thu Jan  1 00:00:00 1970\nX: 1\n\nx", "0text/plain[x] " },
    }) |c| t.expectEqualStrings(c[1], try shape(a, c[0])) catch |e| {
        std.debug.print("in: {s}\n", .{c[0]});
        return e;
    };
}

test "limits" {
    const a = t.allocator;
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(a);
    for (0..33) |_| try deep.appendSlice(a, "Content-Type: message/rfc822\n\n");
    try t.expectError(error.TooDeep, mail.Message.parse(a, deep.items, .{}));
    var ok = try mail.Message.parse(a, deep.items[30..], .{});
    try t.expectEqual(33, ok.parts.len);
    ok.deinit();

    const parts = "Content-Type: multipart/x; boundary=b\n\n--b\n\n--b\n\n--b\n\n--b--";
    try t.expectError(error.TooManyParts, mail.Message.parse(a, parts, .{ .max_parts = 3 }));
    ok = try mail.Message.parse(a, parts, .{ .max_parts = 4 });
    ok.deinit();
    try t.expectError(error.TooManyFields, mail.Message.parse(a, "A: 1\nB: 2\nC: 3\n\n", .{ .max_fields = 2 }));
    try t.expectError(error.HeaderTooLarge, mail.Message.parse(a, "A: 12345678901234567890\n\n", .{ .max_header = 20 }));
    try t.expectError(error.HeaderTooLarge, mail.Message.parse(a, "Content-Type: multipart/x; boundary=b\n\n--b\nA: 12345678901234567890123456789012345678901234567890\n\n", .{ .max_header = 50 }));
    // A long part without a header is no long header.
    ok = try mail.Message.parse(a, "Content-Type: multipart/x; boundary=b\n\n--b\nA12345678901234567890123456789012345678901234567890\n\n", .{ .max_header = 50 });
    ok.deinit();
}

fn testEntropy(ctx: ?*anyopaque, out: []u8) void {
    const r: *std.Random.DefaultPrng = @ptrCast(@alignCast(ctx.?));
    r.random().bytes(out);
}

fn written(a: std.mem.Allocator, draft: mail.Draft, utf8: bool) ![]const u8 {
    var prng = std.Random.DefaultPrng.init(3);
    var out: std.Io.Writer.Allocating = .init(a);
    try compose.write(&out.writer, &draft, .{ .utf8 = utf8, .entropy = .{ .ctx = &prng, .fillFn = testEntropy } });
    return out.written();
}

const plain: mail.Draft = .{ .from = &.{.{ .local = "a", .domain = "b.example" }}, .date = .{ .unix = 0 }, .body = .{ .text = .{ .text = "x\n" } } };

test "a message written" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("Date: Thu, 1 Jan 1970 00:00:00 +0000\r\nFrom: a@b.example\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=us-ascii\r\n\r\nx\r\n", try written(a, plain, false));

    const names = [_][]const u8{ "", "Ann Lee", "Lee, Ann", "J\u{f6}rg \"Joe\" \\ M\u{fc}ller", "=?utf-8?q?x?=", "a  b", "\u{4e2d}\u{6587}", "x@y.example>", "Ann <root>" };
    const locals = [_][]const u8{ "a", "a.b+c", "a b", "a\"b\\", ".a", "a..b", "@", "a@b", "<>" };
    for ([_]bool{ false, true }) |utf8| for (names) |name| for (locals) |local| {
        var draft = plain;
        draft.from = &.{.{ .name = name, .local = local, .domain = "[192.0.2.1]" }};
        draft.to = &.{ .{ .name = name, .local = local, .domain = "c.example" }, .{ .local = "z", .domain = "z" } };
        draft.subject = name;
        draft.message_id = "x.1@a.example";
        draft.references = &.{ "a@b", "c@d" };
        draft.extra = &.{.{ .name = "X-Note", .value = name }};
        const m = try mail.Message.parse(a, try written(a, draft, utf8), .{});
        const r = m.root();
        try t.expectEqual(@as(usize, if (name.len == 0) 9 else 10) - 1, r.fields.len);
        const from = try mail.address.parseMailboxes(a, r.field("from").?.value);
        const to = try mail.address.parseMailboxes(a, r.field("to").?.value);
        try t.expectEqual(1, from.len);
        try t.expectEqual(2, to.len);
        for ([_]mail.Mailbox{ from[0], to[0] }) |x| {
            try t.expectEqualStrings(name, x.name);
            try t.expectEqualStrings(local, x.local);
        }
        if (name.len != 0) try t.expectEqualStrings(name, (try r.textOf(a, "subject")).?);
        try t.expectEqualStrings(name, (try r.textOf(a, "x-note")).?);
        const refs = try mail.address.parseMessageIds(a, r.field("references").?.value);
        try t.expectEqual(2, refs.len);
    };
}

test "nothing a caller passes makes a new line in a header" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bads = [_][]const u8{ "a\r\nBcc: x@y", "a\nBcc: x@y", "a\rBcc: x@y", "a\x00b", "\r\n\r\nbody", "a\x7f", "\n", "a\r\n b" };
    for (bads) |bad| for (0..14) |place| for ([_]bool{ false, true }) |utf8| {
        var d = plain;
        const box: []const mail.Mailbox = &.{.{ .name = if (place == 0) bad else "", .local = if (place == 1) bad else "a", .domain = if (place == 2) bad else "b" }};
        const extra: []const compose.Extra = &.{.{ .name = if (place == 7) bad else "X", .value = if (place == 6 or place == 8) bad else "v", .kind = if (place == 8) .structured else .text }};
        const params: []const compose.Param = &.{.{ .name = if (place == 9) bad else "p", .value = if (place == 10) bad else "v" }};
        switch (place) {
            0, 1, 2 => d.to = box,
            3 => d.subject = bad,
            4 => d.message_id = bad,
            5 => d.references = &.{bad},
            6, 7, 8 => d.extra = extra,
            9, 10 => d.body = .{ .text = .{ .text = "", .params = params } },
            11 => d.body = .{ .data = .{ .bytes = "", .disposition = .{ .file_name = bad } } },
            12 => d.body = .{ .data = .{ .bytes = "", .media_type = bad } },
            else => d.body = .{ .data = .{ .bytes = "", .content_id = bad } },
        }
        if (written(a, d, utf8)) |out| {
            std.debug.print("place {d} took {s}\n{s}\n", .{ place, bad, out });
            return error.Accepted;
        } else |e| try t.expect(e == error.BadHeader or e == error.BadAddress or e == error.BadParameter);
    };
}

test "what the writer refuses" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = plain;
    d.from = &.{};
    try t.expectError(error.BadAddress, written(a, d, false));
    d.from = &.{ plain.from[0], plain.from[0] };
    try t.expectError(error.BadAddress, written(a, d, false));
    d.sender = plain.from[0];
    _ = try written(a, d, false);
    d = plain;
    for ([_]mail.Mailbox{
        .{ .local = "", .domain = "b" },        .{ .local = "a", .domain = "" },        .{ .local = "a", .domain = "b..c" },
        .{ .local = "a", .domain = "b c" },     .{ .local = "a", .domain = "b>" },      .{ .local = "a", .domain = "[b]c" },
        .{ .local = "a", .domain = "." },       .{ .local = "a\xff", .domain = "b" },   .{ .local = "a\n", .domain = "b" },
        .{ .local = "a\u{9b}", .domain = "b" }, .{ .local = "a", .domain = "b\u{9b}" },
    }) |bad| {
        d.to = &.{bad};
        try t.expectError(error.BadAddress, written(a, d, true));
    }
    d.to = &.{.{ .local = "j\u{f6}rg", .domain = "b" }};
    try t.expectError(error.NeedsUtf8, written(a, d, false));
    _ = try written(a, d, true);
    d = plain;
    for ([_][]const u8{ "Subject", "bcc", "content-type", "Content-Foo", "MIME-version", "a b", "", "a:" }) |name| {
        d.extra = &.{.{ .name = name, .value = "x" }};
        try t.expectError(error.BadHeader, written(a, d, false));
    }
    d = plain;
    for ([_]mail.Body{
        .{ .multipart = .{ .parts = &.{} } },                           .{ .text = .{ .text = "\xff" } },
        .{ .data = .{ .bytes = "", .media_type = "multipart/mixed" } }, .{ .data = .{ .bytes = "", .media_type = "Message/rfc822" } },
        .{ .message = "a\rb" },                                         .{ .message = "a\x00b" },
    }) |bad| {
        d.body = bad;
        try t.expectError(error.BadBody, written(a, d, false));
    }
    for ([_][]const u8{ "image", "image/", "/png", "image/p\r\nBcc: x", "image/a b", "image/a/b" }) |bad| {
        d.body = .{ .data = .{ .bytes = "", .media_type = bad } };
        try t.expectError(error.BadParameter, written(a, d, false));
    }
    // A dot in front is for SMTP to double, and not every program on the way does it.
    d.body = .{ .text = .{ .text = "a\n.\n.b\n" } };
    try t.expect(std.mem.indexOf(u8, try written(a, d, false), "\n.") == null);
    const p: compose.Param = .{ .name = "Charset", .value = "x" };
    d.body = .{ .text = .{ .text = "", .params = &.{p} } };
    try t.expectError(error.BadParameter, written(a, d, false));
    d.body = .{ .data = .{ .bytes = "", .params = &.{ p, p } } };
    try t.expectError(error.BadParameter, written(a, d, false));
    d.date.unix = std.math.maxInt(i64);
    try t.expectError(error.BadDate, written(a, d, false));
}

test "bodies written" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes: [1000]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i *% 7);
    const long_name = "\u{4e2d}\u{6587} long name 'with' \"everything\" % * ;=, that goes on for longer than any line of a header may be \u{e9}.pdf";
    const inner = "From: x@y\nSubject: caf\u{e9}\n\ninner";
    var d = plain;
    d.body = .{ .multipart = .{ .parts = &.{
        .{ .multipart = .{ .subtype = "alternative", .parts = &.{
            .{ .text = .{ .text = "caf\u{e9}\n.\nFrom here\n" } },
            .{ .text = .{ .text = "<p>hi", .subtype = "html" } },
        } } },
        .{ .data = .{ .bytes = &bytes, .media_type = "application/pdf", .disposition = .{ .file_name = long_name }, .content_id = "a@b" } },
        .{ .data = .{ .bytes = "", .disposition = .{ .kind = .@"inline", .file_name = "a \"b\" \\.txt" } } },
        .{ .message = inner },
    } } };
    const out = try written(a, d, false);
    var it = std.mem.splitSequence(u8, out, "\r\n");
    var n: usize = 0;
    while (it.next()) |line| : (n += 1) {
        try t.expect(line.len <= 78);
        try t.expect(std.mem.indexOfAny(u8, line, "\r\n") == null);
    }
    const m = try mail.Message.parse(a, out, .{});
    for (m.parts) |p| try t.expect(!p.defects.any());
    try t.expectEqual(8, m.parts.len);
    try t.expectEqualStrings("caf\u{e9}\r\n.\r\nFrom here\r\n", try m.parts[2].textBody(a));
    try t.expectEqualStrings("<p>hi", try m.parts[3].textBody(a));
    try t.expectEqualSlices(u8, &bytes, (try m.parts[4].decoded(a)).bytes);
    try t.expectEqualStrings(long_name, (try m.parts[4].fileName(a)).?);
    try t.expectEqualStrings("a \"b\" \\.txt", (try m.parts[5].fileName(a)).?);
    try t.expectEqualStrings("caf\u{e9}", (try m.parts[7].textOf(a, "Subject")).?);
    try t.expectEqualStrings("8bit", mail.text.trim(m.root().field("content-transfer-encoding").?.value));
}
