//! DKIM, SPF, DMARC, ARC and Authentication-Results against the RFCs' own examples.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const mail = @import("zig_mail");
const t = std.testing;
const dkim = mail.dkim;
const Entry = mail.zone.Entry;
const Zone = mail.zone.Zone;

/// From tools/extract_auth.py.
fn piece(comptime name: []const u8) []const u8 {
    @setEvalBranchQuota(20_000);
    const all = @embedFile("rfc_auth.txt");
    const head = "%% " ++ name ++ "\n";
    const start = std.mem.indexOf(u8, all, head).? + head.len;
    return all[start .. std.mem.indexOfPos(u8, all, start, "%% ") orelse all.len];
}

fn txt(name: []const u8, value: []const u8) Entry {
    return .{ .name = name, .data = .{ .record = .{ .txt = value } } };
}

const rfc_zone = zone: {
    @setEvalBranchQuota(20_000);
    break :zone [_]Entry{
        txt("brisbane._domainkey.football.example.com", std.mem.trimEnd(u8, piece("brisbane._domainkey.football.example.com"), "\n")),
        txt("test._domainkey.football.example.com", std.mem.trimEnd(u8, piece("test._domainkey.football.example.com"), "\n")),
    };
};

test "RFC 8463 appendix A" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var zone: Zone = .{ .entries = &rfc_zone };
    const r = try dkim.verify(a, piece("message"), zone.resolver(), .{ .now = 1528637909 });
    try t.expectEqual(2, r.len);
    for (r, [_]dkim.Algorithm{ .ed25519, .rsa }) |x, algorithm| {
        try t.expectEqual(dkim.Reason.none, x.reason);
        try t.expectEqual(dkim.Status.pass, x.status);
        try t.expectEqual(algorithm, x.algorithm.?);
        try t.expectEqualStrings("football.example.com", x.domain);
        try t.expectEqualStrings("@football.example.com", x.identity);
    }
}

fn change(a: std.mem.Allocator, s: []const u8, from: []const u8, to: []const u8) []const u8 {
    std.debug.assert(std.mem.indexOf(u8, s, from) != null);
    return std.mem.replaceOwned(u8, a, s, from, to) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE a test's arena
}

test "RFC 8463: changed messages and keys" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = piece("message");
    const crlf = change(a, m, "\n", "\r\n");
    const Want = struct { []const u8, dkim.Status, dkim.Reason };
    for ([_]Want{
        .{ crlf, .pass, .none },
        // What relaxed forgives.
        .{ change(a, m, "Subject: Is dinner", "SUBJECT  :\tIs \n  dinner"), .pass, .none },
        .{ change(a, m, "game.  Are", "game. Are"), .pass, .none },
        .{ change(a, m, "Joe.\n", "Joe. \t\n\n \n\n"), .pass, .none },
        // And what not.
        .{ change(a, m, "Is dinner", "is dinner"), .fail, .signature },
        .{ change(a, m, "\nHi.", "\n Hi."), .fail, .body_changed },
        .{ change(a, m, "Joe.\n", "Joe.\nPS\n"), .fail, .body_changed },
        // from, subject and date are signed twice: a second one shows.
        .{ change(a, m, "\n\nHi.", "\nFrom: x@y.example\n\nHi."), .fail, .signature },
        .{ change(a, m, "Subject: ", "Subject: x\nSubject: "), .fail, .signature },
        .{ change(a, m, "Subject: Is dinner", "Subject: Is\r dinner"), .fail, .signature },
        .{ change(a, m, "v=1;", "v=2;"), .permerror, .version },
        .{ change(a, m, "v=1;", "v=1; v=1;"), .permerror, .syntax },
        .{ change(a, m, "-sha256;", "-sha1;"), .permerror, .algorithm },
        .{ change(a, m, "i=@football", "i=@xfootball"), .permerror, .domain_mismatch },
        .{ change(a, m, "i=@football.example.com", "i=@example.com"), .permerror, .domain_mismatch },
        .{ change(a, change(a, m, "h=from : to :", "h=to :"), "from : ", ""), .permerror, .from_not_signed },
        .{ change(a, m, "t=1528637909;", "t=1528637909; x=1528637910;"), .policy, .expired },
        .{ change(a, m, "t=1528637909;", "t=1528637909; x=1528637909;"), .permerror, .syntax },
        .{ change(a, m, "t=1528637909;", "t=x;"), .permerror, .syntax },
        .{ change(a, m, "bh=2jUS", "bh=2jUT"), .fail, .body_changed },
        .{ change(a, m, "bh=2jUS", "bh="), .permerror, .syntax },
        .{ change(a, m, "c=relaxed/relaxed", "c=relaxed/loose"), .permerror, .syntax },
        .{ change(a, m, "q=dns/txt", "q=carrier/pigeon"), .permerror, .syntax },
        .{ change(a, m, "s=", "s=no"), .permerror, .no_key },
        .{ change(a, m, "t=1528637909;", "t=1528637909; l=9999;"), .permerror, .body_changed },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var zone: Zone = .{ .entries = &rfc_zone };
        const r = try dkim.verify(a, c[0], zone.resolver(), .{ .now = 1528637911 });
        try t.expectEqual(2, r.len);
        for (r) |x| {
            try t.expectEqual(c[2], x.reason);
            try t.expectEqual(c[1], x.status);
        }
    }
    // The signatures by themselves.
    for ([_][2][]const u8{ .{ "b=/gCr", "b=/gCs" }, .{ "b=F45d", "b=F45e" } }, 0..) |c, i| {
        var zone: Zone = .{ .entries = &rfc_zone };
        const r = try dkim.verify(a, change(a, m, c[0], c[1]), zone.resolver(), .{ .now = 0 });
        try t.expectEqual(dkim.Reason.signature, r[i].reason);
        try t.expectEqual(dkim.Status.pass, r[1 - i].status);
    }

    const good = rfc_zone[1].data.record.txt;
    const KeyCase = struct { []const u8, dkim.Status, dkim.Reason };
    for ([_]KeyCase{
        .{ good, .pass, .none },
        .{ change(a, good, "v=DKIM1; k=rsa; ", ""), .pass, .none },
        .{ change(a, good, "k=rsa;", "k=rsa; h=sha1:sha256; s=email; t=s; n=x;"), .pass, .none },
        .{ "v=DKIM1; p=", .permerror, .key_revoked },
        .{ "v=DKIM1", .permerror, .bad_key },
        .{ change(a, good, "v=DKIM1", "v=DKIM2"), .permerror, .bad_key },
        .{ change(a, good, "v=DKIM1; k=rsa;", "k=rsa; v=DKIM1;"), .permerror, .bad_key },
        .{ change(a, good, "k=rsa", "k=ed25519"), .permerror, .bad_key },
        .{ change(a, good, "k=rsa;", "k=rsa; h=sha1;"), .permerror, .key_restricted },
        .{ change(a, good, "k=rsa;", "k=rsa; s=tlsrpt;"), .permerror, .key_restricted },
        .{ change(a, good, "p=MIG", "p=MIH"), .permerror, .bad_key },
        .{ change(a, good, "QAB", "Q=="), .permerror, .bad_key },
        // RFC 8301: 512 bits (from the ARC suite) are too few.
        .{ "k=rsa; p=MFwwDQYJKoZIhvcNAQEBBQADSwAwSAJBAIWmlgix/84GJ+dfgjm7LTc9EPdfkftlgiPpCq4/kbDAZmU0VvYKDljjleJ1dfvS+CGy9U/kk1tG3EeEvb82xAcCAwEAAQ==", .policy, .weak_key },
    }, 0..) |c, i| {
        errdefer std.debug.print("key {d}\n", .{i});
        var zone: Zone = .{ .entries = &.{ rfc_zone[0], txt(rfc_zone[1].name, c[0]) } };
        const r = try dkim.verify(a, m, zone.resolver(), .{ .now = 0 });
        try t.expectEqual(c[2], r[1].reason);
        try t.expectEqual(c[1], r[1].status);
    }
    var zone: Zone = .{ .entries = &.{ rfc_zone[0], rfc_zone[1], rfc_zone[1] } };
    try t.expectEqual(dkim.Reason.bad_key, (try dkim.verify(a, m, zone.resolver(), .{ .now = 0 }))[1].reason);
    zone = .{ .entries = &.{.{ .name = rfc_zone[1].name, .data = .failure }} };
    try t.expectEqual(dkim.Status.temperror, (try dkim.verify(a, m, zone.resolver(), .{ .now = 0 }))[1].status);
    zone = .{ .entries = &.{txt(rfc_zone[1].name, change(a, good, "k=rsa;", "k=rsa; t=y:s;"))} };
    const r = (try dkim.verify(a, change(a, m, "i=@football", "i=@x.football"), zone.resolver(), .{ .now = 0 }))[1];
    try t.expectEqual(dkim.Reason.key_restricted, r.reason);
    try t.expect(r.testing);
}

test "RFC 6376 section 3.4.5" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try dkim.Source.init(a, "A: X\r\nB : Y\t\r\n\tZ  \r\n\r\n C \r\nD \t E\r\n\r\n\r\n");
    const h = struct {
        fn of(s: []const u8) [32]u8 {
            var out: [32]u8 = undefined;
            Sha256.hash(s, &out, .{});
            return out;
        }
    }.of;
    for ([_]dkim.Canon{ .relaxed, .simple }, [_][]const u8{ "a:X\r\nb:Y Z\r\n", "A: X\r\nB : Y\t\r\n\tZ  \r\n" }) |canon, want| {
        var hash: Sha256 = .init(.{});
        for (src.fields) |f| {
            dkim.hashField(&hash, f, canon);
            hash.update("\r\n");
        }
        try t.expectEqual(h(want), hash.finalResult());
    }
    try t.expectEqual(h(" C\r\nD E\r\n"), dkim.hashBody(src.body, .relaxed, null).?);
    try t.expectEqual(h(" C \r\nD \t E\r\n"), dkim.hashBody(src.body, .simple, null).?);
    try t.expectEqual(h(" C"), dkim.hashBody(src.body, .relaxed, 2).?);
    try t.expectEqual(null, dkim.hashBody(src.body, .relaxed, 10));
    // Sections 3.4.3 and 3.4.4 print these two for an empty body.
    var b64: [44]u8 = undefined;
    try t.expectEqualStrings("frcCV1k9oG9oKj3dpUqdJg1PxRT2RSN/XKdLCPjaYaY=", std.base64.standard.Encoder.encode(&b64, &dkim.hashBody("", .simple, null).?));
    try t.expectEqualStrings("47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=", std.base64.standard.Encoder.encode(&b64, &dkim.hashBody("", .relaxed, null).?));
}

test "RFC 7208 section 7.4" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "%{s}", "strong-bad@email.example.com" },
        .{ "%{o}", "email.example.com" },
        .{ "%{d}", "email.example.com" },
        .{ "%{d4}", "email.example.com" },
        .{ "%{d3}", "email.example.com" },
        .{ "%{d2}", "example.com" },
        .{ "%{d1}", "com" },
        .{ "%{dr}", "com.example.email" },
        .{ "%{d2r}", "example.email" },
        .{ "%{l}", "strong-bad" },
        .{ "%{l-}", "strong.bad" },
        .{ "%{lr}", "strong-bad" },
        .{ "%{lr-}", "bad.strong" },
        .{ "%{l1r-}", "strong" },
        .{ "%{ir}.%{v}._spf.%{d2}", "3.2.0.192.in-addr._spf.example.com" },
        .{ "%{lr-}.lp._spf.%{d2}", "bad.strong.lp._spf.example.com" },
        .{ "%{lr-}.lp.%{ir}.%{v}._spf.%{d2}", "bad.strong.lp.3.2.0.192.in-addr._spf.example.com" },
        .{ "%{ir}.%{v}.%{l1r-}.lp._spf.%{d2}", "3.2.0.192.in-addr.strong.lp._spf.example.com" },
        .{ "%{d2}.trusted-domains.example.net", "example.com.trusted-domains.example.net" },
        .{ "%{ir}.%{v}._spf.%{d2}", "1.0.b.c.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.8.b.d.0.1.0.0.2.ip6._spf.example.com" },
    }) |c| {
        var zone: Zone = .{ .entries = &.{ txt("email.example.com", "v=spf1 -all exp=why.example.com"), txt("why.example.com", c[0]) } };
        const r = try mail.spf.check(a, zone.resolver(), .{ .ip = try .parse(if (std.mem.indexOf(u8, c[1], "ip6") != null) "2001:db8::cb01" else "192.0.2.3"), .helo = "h.example", .mail_from = "strong-bad@email.example.com" });
        try t.expectEqual(mail.spf.Status.fail, r.status);
        try t.expectEqualStrings(c[1], r.explanation.?);
    }
}

fn mx(name: []const u8, hosts: []const []const u8) []const Entry {
    var out: [16]Entry = undefined;
    for (hosts, 0..) |h, i| out[i] = .{ .name = name, .data = .{ .record = .{ .mx = .{ .preference = 0, .host = h } } } };
    const all = out[0..hosts.len].*;
    return &all;
}

test "SPF: the rules of RFC 7208" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const shared = [_]Entry{
        txt("i.example", "v=spf1 -all exp=e.example"),                                              txt("e.example", "Not from %{i}"),
        txt("p.example", "v=spf1 +all"),                                                            .{ .name = "h.example", .data = .{ .record = .{ .a = .{ 192, 0, 2, 1 } } } },
        // The client says it is p.example; p.example has no such address. h.example has.
        .{ .name = "1.2.0.192.in-addr.arpa", .data = .{ .record = .{ .ptr = "liar.p.example" } } }, .{ .name = "1.2.0.192.in-addr.arpa", .data = .{ .record = .{ .ptr = "h.example" } } },
        .{ .name = "liar.p.example", .data = .{ .record = .{ .a = .{ 192, 0, 2, 99 } } } },
    };
    const none = [_]Entry{};
    const eleven = comptime mx("many.example", &@as([11][]const u8, @splat("x.example")));
    const ten = comptime mx("many.example", &@as([10][]const u8, @splat("x.example")));
    const Case = struct { []const u8, []const Entry, mail.spf.Status, ?[]const u8 };
    for ([_]Case{
        .{ "v=spf1 -all exp=e.example", &none, .fail, "Not from 192.0.2.1" },
        .{ "v=spf1 redirect=i.example", &none, .fail, "Not from 192.0.2.1" }, // 6.2
        .{ "v=spf1 include:i.example -all", &none, .fail, null }, // 6.2: not that of the included
        .{ "v=spf1 include:i.example ?all", &none, .neutral, null }, // 5.2
        .{ "v=spf1 include:p.example -all", &none, .pass, null },
        .{ "v=spf1 include:h.example ?all", &none, .permerror, null }, // 5.2: no record there
        .{ "v=spf1 redirect=h.example", &none, .permerror, null }, // 6.1
        .{ "v=spf10 -all", &none, .none, null }, // 4.5
        .{ "v=spf1", &none, .neutral, null },
        .{ "v=spf1 -all", &.{txt("a.example", "v=spf1 +all")}, .permerror, null }, // 4.5
        .{ "v=spf1 a:n1.example a:n2.example -all", &none, .fail, null }, // 4.6.4: two may be empty
        .{ "v=spf1 a:n1.example a:n2.example a:n3.example -all", &none, .permerror, null },
        .{ "v=spf1 mx:many.example -all", ten, .fail, null }, // 4.6.4
        .{ "v=spf1 mx:many.example -all", eleven, .permerror, null },
        .{ "v=spf1 ptr:p.example -all", &none, .fail, null }, // 5.5
        .{ "v=spf1 ptr:h.example -all", &none, .pass, null },
        .{ "v=spf1 ip4:192.0.2.0/31 -all", &none, .pass, null },
        .{ "v=spf1 ip4:192.0.2.2/31 -all", &none, .fail, null },
        .{ "v=spf1 ip4:192.0.2.2/30 -all", &none, .pass, null },
        .{ "v=spf1 ip4:192.0.2.1/33 -all", &none, .permerror, null },
        .{ "v=spf1 a:h.example.1 ?all", &none, .permerror, null }, // 7.1: toplabel
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}: {s}\n", .{ i, c[0] });
        const a = arena.allocator();
        var zone: Zone = .{ .entries = try std.mem.concat(a, Entry, &.{ &.{txt("a.example", c[0])}, &shared, c[1] }) };
        // An IPv4 address in an IPv6 one is an IPv4 address (section 5).
        for ([_][]const u8{ "192.0.2.1", "::ffff:192.0.2.1" }) |ip| {
            const r = try mail.spf.check(a, zone.resolver(), .{ .ip = try .parse(ip), .helo = "h.example", .mail_from = "x@a.example" });
            try t.expectEqual(c[2], r.status);
            if (c[3]) |want| try t.expectEqualStrings(want, r.explanation.?) else try t.expectEqual(null, r.explanation);
        }
    }
}

test "SPF: work is bounded" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A record that includes itself, ten times.
    var zone: Zone = .{ .entries = &.{txt("a.example", "v=spf1" ++ repeat(" include:a.example", 10) ++ " -all")} };
    const q: mail.spf.Query = .{ .ip = try .parse("192.0.2.1"), .helo = "h.example", .mail_from = "x@a.example" };
    try t.expectEqual(mail.spf.Status.permerror, (try mail.spf.check(a, zone.resolver(), q)).status);
    try t.expectEqual(11, zone.questions);
    // Macros that grow.
    zone = .{ .entries = &.{txt("a.example", "v=spf1 a:" ++ repeat("%{l}", 5000) ++ ".example ?all")} };
    var long = q;
    long.mail_from = repeat("x", 5000) ++ "@a.example";
    try t.expectEqual(mail.spf.Status.permerror, (try mail.spf.check(a, zone.resolver(), long)).status);
    // An explanation cannot smuggle a line into an SMTP reply.
    zone = .{ .entries = &.{ txt("a.example", "v=spf1 -all exp=e.example"), txt("e.example", "%{l}") } };
    long.mail_from = "a\r\n250 ok@a.example";
    const r = try mail.spf.check(a, zone.resolver(), long);
    try t.expect(r.status == .fail and r.explanation == null);
}

fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    return &struct {
        const all = make: {
            @setEvalBranchQuota(100_000);
            var out: [s.len * n]u8 = undefined;
            for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
            break :make out;
        };
    }.all;
}

fn dmarc(zone: []const Entry, author: []const u8, spf: ?[]const u8, signed: []const []const u8) !mail.dmarc.Result {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var z: Zone = .{ .entries = zone };
    return mail.dmarc.check(arena.allocator(), z.resolver(), .{ .author = author, .spf = spf, .dkim = signed });
}

test "RFC 9989 appendix B.4" {
    const simple = [_]Entry{ txt("_dmarc.example.com", "v=DMARC1; p=reject"), txt("_dmarc.signing.example.com", "v=DMARC1; p=none") };
    // B.4.1 and B.4.2.
    for ([_][]const u8{ "example.com", "a.b.c.d.e.f.g.h.i.j.k.example.com" }) |author| {
        var r = try dmarc(&simple, author, "example.com", &.{"signing.example.com"});
        try t.expect(r.status == .pass and r.spf_aligned and r.dkim_aligned);
        try t.expectEqualStrings("example.com", r.organizational_domain);
        try t.expectEqualStrings("example.com", r.policy_domain);
        r = try dmarc(&simple, author, null, &.{"example.org"});
        try t.expect(r.status == .fail and r.disposition == .reject);
    }
    // The questions the RFC lists, and no other.
    const Asked = struct {
        list: std.ArrayList([]const u8) = .empty,
        fn query(ctx: ?*anyopaque, a: std.mem.Allocator, name: []const u8, _: mail.dns.Type) mail.dns.Error!mail.dns.Answer {
            const me: *@This() = @ptrCast(@alignCast(ctx.?));
            try me.list.append(a, name);
            return .no_name;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var asked: Asked = .{};
    _ = try mail.dmarc.walk(arena.allocator(), .{ .ctx = &asked, .queryFn = Asked.query }, "a.b.c.d.e.f.g.h.i.j.mail.example.com");
    const want = [_][]const u8{ "a.b.c.d.e.f.g.h.i.j.mail.example.com", "g.h.i.j.mail.example.com", "h.i.j.mail.example.com", "i.j.mail.example.com", "j.mail.example.com", "mail.example.com", "example.com", "com" };
    try t.expectEqual(want.len, asked.list.items.len);
    for (want, asked.list.items) |w, g| try t.expectEqualStrings(w, g["_dmarc.".len..]);

    // Section 4.10: a record with psd= ends the walk.
    var ends: Zone = .{ .entries = &.{ txt("_dmarc.b.example.com", "v=DMARC1; psd=n"), txt("_dmarc.example.com", "v=DMARC1; p=reject") } };
    try t.expectEqual(1, (try mail.dmarc.walk(arena.allocator(), ends.resolver(), "a.b.example.com")).len);
    try t.expectEqual(2, ends.questions);

    // B.4.3.
    const bank = [_]Entry{ txt("_dmarc.bank.example", "v=DMARC1; p=reject; psd=y"), txt("_dmarc.giant.bank.example", "v=DMARC1; p=quarantine") };
    const r = try dmarc(&bank, "giant.bank.example", "mail.giant.bank.example", &.{"mail.mega.bank.example"});
    try t.expect(r.status == .pass and r.spf_aligned and !r.dkim_aligned);
    try t.expectEqualStrings("giant.bank.example", r.organizational_domain);
    try t.expectEqualStrings("giant.bank.example", r.policy_domain);
    // No record of its own: that of the suffix, and mega is not giant.
    const mega = try dmarc(&bank, "mega.bank.example", "giant.bank.example", &.{});
    try t.expect(mega.status == .fail and mega.disposition == .reject);
    try t.expectEqualStrings("bank.example", mega.policy_domain);

    // The three examples of section 4.10.2.
    for ([_][]const Entry{
        &.{ txt("_dmarc.mail.example.com", "v=DMARC1"), txt("_dmarc.example.com", "v=DMARC1") },
        &.{ txt("_dmarc.mail.example.com", "v=DMARC1; psd=n"), txt("_dmarc.example.com", "v=DMARC1") },
        &.{txt("_dmarc.com", "v=DMARC1; psd=y")},
    }, [_][]const u8{ "example.com", "mail.example.com", "example.com" }) |zone, org| {
        try t.expectEqualStrings(org, (try dmarc(zone, "a.mail.example.com", null, &.{})).organizational_domain);
    }
}

test "DMARC policies" {
    const P = mail.dmarc.Policy;
    const Case = struct { []const u8, []const u8, P };
    const exists: Entry = .{ .name = "sub.example.com", .data = .{ .record = .{ .a = .{ 192, 0, 2, 1 } } } };
    for ([_]Case{
        .{ "v=DMARC1; p=reject", "example.com", .reject },
        .{ "v=DMARC1; p=reject; t=y", "example.com", .quarantine },
        .{ "v=DMARC1; p=quarantine; t=y", "example.com", .none },
        .{ "v=DMARC1; p=reject; sp=none", "example.com", .reject },
        .{ "v=DMARC1; p=reject; sp=none", "sub.example.com", .none },
        .{ "v=DMARC1; p=none; sp=quarantine; np=reject", "sub.example.com", .quarantine },
        .{ "v=DMARC1; p=none; sp=quarantine; np=reject", "gone.example.com", .reject },
        .{ "v=DMARC1; p=none; np=reject", "sub.example.com", .none },
        .{ "v=DMARC1; p=quarantine", "gone.example.com", .quarantine },
        .{ "v = DMARC1 ;p = REJECT ;; x ; unknown=1; pct=0", "example.com", .reject },
        .{ "v=DMARC1", "example.com", .none },
        .{ "v=DMARC1; p=rejct; rua=mailto:a@example.com", "example.com", .none },
        .{ "v=DMARC1; p=reject; sp=x; rua=mailto:a@example.com", "example.com", .none },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const r = try dmarc(&.{ txt("_dmarc.example.com", c[0]), exists }, c[1], null, &.{});
        try t.expectEqual(mail.dmarc.Status.fail, r.status);
        try t.expectEqual(c[2], r.disposition);
    }
    for ([_][]const u8{ "v=DMARC1; p=rejct", "v=DMARC1; p=reject; np=x; rua=nobody", "v=dmarc1; p=reject", "p=reject; v=DMARC1", "v=DMARC12; p=reject", "" }) |bad| {
        try t.expectEqual(mail.dmarc.Status.none, (try dmarc(&.{txt("_dmarc.example.com", bad)}, "example.com", "example.com", &.{})).status);
    }
    const one = txt("_dmarc.example.com", "v=DMARC1; p=reject");
    try t.expectEqual(mail.dmarc.Status.none, (try dmarc(&.{ one, one }, "example.com", null, &.{})).status);
    const strict = [_]Entry{txt("_dmarc.example.com", "v=DMARC1; p=reject; adkim=s; aspf=s")};
    try t.expectEqual(mail.dmarc.Status.fail, (try dmarc(&strict, "example.com", "m.example.com", &.{"m.example.com"})).status);
    try t.expectEqual(mail.dmarc.Status.pass, (try dmarc(&strict, "example.com", null, &.{ "m.example.com", "EXAMPLE.com" })).status);
    try t.expectEqual(mail.dmarc.Status.fail, (try dmarc(&.{one}, "example.com", "notexample.com", &.{ "com", "" })).status);
    // Below the author's organization, and one of its own.
    const apart = [_]Entry{ one, txt("_dmarc.m.example.com", "v=DMARC1; p=none; psd=n") };
    try t.expectEqual(mail.dmarc.Status.fail, (try dmarc(&apart, "example.com", "m.example.com", &.{"x.m.example.com"})).status);
    try t.expectEqual(mail.dmarc.Status.pass, (try dmarc(&apart, "example.com", "n.example.com", &.{})).status);
    // A failing DNS is neither pass nor fail.
    try t.expectEqual(mail.dmarc.Status.temperror, (try dmarc(&.{.{ .name = "_dmarc.example.com", .data = .failure }}, "example.com", "example.com", &.{})).status);
    const half = [_]Entry{ one, .{ .name = "_dmarc.m.example.com", .data = .failure } };
    try t.expectEqual(mail.dmarc.Status.temperror, (try dmarc(&half, "example.com", "m.example.com", &.{})).status);
    try t.expectEqual(mail.dmarc.Status.pass, (try dmarc(&half, "example.com", "m.example.com", &.{"example.com"})).status);
}

test "the author's domain" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const E = mail.dmarc.AuthorError;
    for ([_]struct { []const u8, E![]const u8 }{
        .{ "From: \"x@evil.example\" <a@Good.example>\n\n", "Good.example" },
        .{ "From: a@b.example, c@B.EXAMPLE\n\n", "B.EXAMPLE" },
        .{ "From: a@b.example, c@d.example\n\n", error.ManyAuthors },
        .{ "From: a@b.example\nFrom: a@b.example\n\n", error.ManyAuthors },
        .{ "To: a@b.example\n\n", error.NoAuthor },
        .{ "From: g:;\n\n", error.NoAuthor },
        .{ "From: a@b.example c@d.example\n\n", error.BadAuthor },
        .{ "From: a@[192.0.2.1]\n\n", error.BadAuthor },
        .{ "X: y\rFrom: a@b.example\nFrom: a@b.example\n\n", error.BadAuthor },
        .{ "From: a@b\u{fc}.example\n\n", error.NeedsALabels },
    }) |c| {
        const m = try mail.Message.parse(a, c[0], .{});
        if (c[1]) |want| try t.expectEqualStrings(want, try mail.dmarc.authorDomain(a, m.root())) else |e| try t.expectError(e, mail.dmarc.authorDomain(a, m.root()));
    }
}

const unsigned_message = "From: Joe <joe@football.example.com>\nTo: suzie@shopping.example.net\nSubject: Is dinner\n ready?\n\nHi.\n\nJoe.\n\n";

/// A signature with the tags the caller likes, relaxed, by RFC 8463's Ed25519 key.
fn signByHand(a: std.mem.Allocator, m: []const u8, names: []const u8, body: []const u8, more: []const u8) ![]const u8 {
    var seed: [32]u8 = undefined;
    try std.base64.standard.Decoder.decode(&seed, std.mem.trimEnd(u8, piece("ed25519 seed"), "\n"));
    const key: dkim.PrivateKey = try .fromSeed(seed);
    const src = try dkim.Source.init(a, m);
    var out: mail.text.List = .empty;
    try out.print(a, "DKIM-Signature: v=1; a=ed25519-sha256; c=relaxed/relaxed; d=football.example.com; s=brisbane; h={s}; bh={b64};{s} b=", .{ names, &dkim.hashBody(body, .relaxed, null).?, more });
    return std.mem.concat(a, u8, &.{ try dkim.finish(a, &out, &key, try dkim.headerHash(a, src.fields, names, dkim.fieldOf("DKIM-Signature", out.items), .relaxed)), m });
}

test "signatures as others make them" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var zone: Zone = .{ .entries = &rfc_zone };
    const resolver = zone.resolver();

    // Of two fields the lower one is signed (RFC 6376 section 5.4.2).
    const two = try signByHand(a, "Subject: upper\r\nSubject: lower\r\nFrom: a@b.example\r\n\r\nHi\r\n", "from:subject", "Hi\r\n", "");
    for ([_]struct { []const u8, dkim.Status }{ .{ two, .pass }, .{ change(a, two, "upper", "other"), .pass }, .{ change(a, two, "lower", "other"), .fail } }) |c|
        try t.expectEqual(c[1], (try dkim.verify(a, c[0], resolver, .{ .now = 0 }))[0].status);

    // Over a part of the body, and what somebody put behind it.
    const partial = try signByHand(a, "From: a@b.example\r\n\r\nHi\r\nBuy!\r\n", "from", "Hi\r\n", " l=4;");
    const strict = (try dkim.verify(a, partial, resolver, .{ .now = 0 }))[0];
    try t.expectEqual(dkim.Status.policy, strict.status);
    try t.expectEqual(dkim.Reason.partial_body, strict.reason);
    try t.expectEqual(dkim.Status.pass, (try dkim.verify(a, partial, resolver, .{ .now = 0, .allow_partial_body = true }))[0].status);

    var many = two;
    for (0..9) |_| many = try std.mem.concat(a, u8, &.{ "DKIM-Signature: x\r\n", many });
    try t.expectEqual(8, (try dkim.verify(a, many, resolver, .{ .now = 0 })).len);
    try t.expectEqual(dkim.Status.pass, (try dkim.verify(a, many, resolver, .{ .now = 0, .max_signatures = 10 }))[9].status);
}

test "signed, sealed and verified" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var seed: [32]u8 = undefined;
    try std.base64.standard.Decoder.decode(&seed, std.mem.trimEnd(u8, piece("ed25519 seed"), "\n"));
    const keys = [_]dkim.PrivateKey{ try .fromSeed(seed), try .fromPem(piece("rsa key")) };
    for (&keys, [_][]const u8{ "brisbane", "test" }) |*key, selector| {
        for ([_]dkim.Canon{ .simple, .relaxed }) |hc| for ([_]dkim.Canon{ .simple, .relaxed }) |bc| {
            const f = try dkim.sign(a, unsigned_message, .{ .domain = "football.example.com", .selector = selector, .key = key, .now = 1000, .lifetime_s = 60, .header_canon = hc, .body_canon = bc });
            var lines = std.mem.splitSequence(u8, f, "\r\n");
            while (lines.next()) |l| try t.expect(l.len <= 78);
            const m = try std.mem.concat(a, u8, &.{ f, unsigned_message });
            for ([_]struct { []const u8, i64, dkim.Reason }{
                .{ m, 1060, .none },
                .{ m, 1061, .expired },
                .{ change(a, m, "\nTo:", "\nFrom: e@evil.example\nTo:"), 1000, .signature },
                .{ change(a, m, "\nTo:", "\nReply-To: e@evil.example\nTo:"), 1000, .signature },
            }) |c| {
                var zone: Zone = .{ .entries = &rfc_zone };
                const r = try dkim.verify(a, c[0], zone.resolver(), .{ .now = c[1] });
                try t.expectEqual(1, r.len);
                try t.expectEqual(c[2], r[0].reason);
            }
        };

        // A chain of three.
        var m: []const u8 = unsigned_message;
        for (0..3) |i| {
            var zone: Zone = .{ .entries = &rfc_zone };
            const chain = try mail.arc.verify(a, m, zone.resolver());
            try t.expectEqual(i, chain.sets);
            try t.expectEqual(if (i == 0) mail.arc.Status.none else .pass, chain.status);
            const set = try mail.arc.seal(a, m, .{ .domain = "football.example.com", .selector = selector, .key = key, .now = 1000, .results = "mx.example; none", .chain = chain });
            // The second host changes the body before it sends the message on.
            const changed = if (i == 1) try std.mem.concat(a, u8, &.{ m, "list footer\n" }) else m;
            m = try std.mem.concat(a, u8, &.{ if (i == 1) try mail.arc.seal(a, changed, .{ .domain = "football.example.com", .selector = selector, .key = key, .now = 1000, .results = "mx.example; none", .chain = chain }) else set, changed });
        }
        var zone: Zone = .{ .entries = &rfc_zone };
        const r = try mail.arc.verify(a, m, zone.resolver());
        try t.expectEqual(mail.arc.Status.pass, r.status);
        try t.expectEqual(2, r.oldest_pass);
        try t.expectEqualStrings("football.example.com", r.sealers[2]);
        for ([_][]const u8{
            change(a, m, "list footer", "list foot"), change(a, m, "i=1; mx.example; none", "i=1; mx.example; dkim=pass"),
            change(a, m, "i=1;", "i=4;"),             change(a, m, "i=3; mx", "i=0; mx"),
            change(a, m, "i=1; mx", "i=51; mx"),      change(a, m, "cv=none", "cv=pass"),
        }) |bad| try t.expectEqual(mail.arc.Status.fail, (try mail.arc.verify(a, bad, zone.resolver())).status);
        // A broken chain is closed with one more set, and then nobody adds to it.
        const broken = change(a, m, "list footer", "list foot");
        const o: mail.arc.SealOptions = .{ .domain = "football.example.com", .selector = selector, .key = key, .now = 1000, .results = "mx.example; arc=fail", .chain = try mail.arc.verify(a, broken, zone.resolver()) };
        const closed = try std.mem.concat(a, u8, &.{ try mail.arc.seal(a, broken, o), broken });
        try t.expect(std.mem.indexOf(u8, closed, "i=4; a=") != null and std.mem.indexOf(u8, closed, "cv=fail") != null);
        var again = o;
        again.chain = try mail.arc.verify(a, closed, zone.resolver());
        try t.expect(again.chain.closed);
        try t.expectError(error.ChainClosed, mail.arc.seal(a, closed, again));
        for ([_][]const u8{ "x\r\nBcc: y", "x\n\nbody", "x\ry", "x\x00" }) |bad| {
            again = o;
            again.results = bad;
            try t.expectError(error.BadResults, mail.arc.seal(a, broken, again));
        }
    }
    const o: dkim.SignOptions = .{ .domain = "a.example", .selector = "s", .key = &keys[0], .now = 0 };
    try t.expectError(error.NoFrom, dkim.sign(a, "To: x\n\n", o));
    for ([_][]const u8{ "", "a;b", "a\r\nb.example", "a b", "a..b" }) |bad| {
        var x = o;
        x.domain = bad;
        try t.expectError(error.BadDomain, dkim.sign(a, unsigned_message, x));
    }
    for ([_][]const u8{ "", "-----BEGIN PRIVATE KEY-----\n-----END PRIVATE KEY-----", "-----BEGIN RSA PRIVATE KEY-----\nMAA=\n-----END RSA PRIVATE KEY-----" }) |bad| try t.expectError(error.BadKey, dkim.PrivateKey.fromPem(bad));
}

/// One more ARC set, with a cv=, signed names and further tags of the caller's choice. `signed` keeps what the
/// seals sign (RFC 8617 section 5.1.1).
fn sealByHand(a: std.mem.Allocator, signed: *Sha256, m: []const u8, n: usize, cv: []const u8, names: []const u8, more: []const u8) ![]const u8 {
    var seed: [32]u8 = undefined;
    try std.base64.standard.Decoder.decode(&seed, std.mem.trimEnd(u8, piece("ed25519 seed"), "\n"));
    const key: dkim.PrivateKey = try .fromSeed(seed);
    const first = try std.fmt.allocPrint(a, "i={d}", .{n});
    const results = try std.fmt.allocPrint(a, "ARC-Authentication-Results: {s}; mx.example; none\r\n", .{first});
    const signature = try dkim.signFields(a, try .init(a, m), names, "ARC-Message-Signature", try std.mem.concat(a, u8, &.{ first, more }), .{ .domain = "football.example.com", .selector = "brisbane", .key = &key, .now = 1 });
    var out: mail.text.List = .empty;
    try out.print(a, "ARC-Seal: {s}; a=ed25519-sha256; cv={s}; d=football.example.com; s=brisbane; b=", .{ first, cv });
    for ([_][]const u8{ "ARC-Authentication-Results", "ARC-Message-Signature" }, [_][]const u8{ results, signature }) |name, raw| {
        dkim.hashField(signed, dkim.fieldOf(name, raw[0 .. raw.len - 2]), .relaxed);
        signed.update("\r\n");
    }
    var own = signed.*;
    dkim.hashField(&own, dkim.fieldOf("ARC-Seal", out.items), .relaxed);
    const seal = try dkim.finish(a, &out, &key, own.finalResult());
    dkim.hashField(signed, dkim.fieldOf("ARC-Seal", seal[0 .. seal.len - 2]), .relaxed);
    signed.update("\r\n");
    return std.mem.concat(a, u8, &.{ seal, signature, results, m });
}

test "chains that are well signed and still wrong" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, []const u8, []const u8, mail.arc.Status }{
        .{ "none", "pass", "from", .pass },
        .{ "none", "none", "from", .fail },
        .{ "none", "fail", "from", .fail },
        .{ "pass", "pass", "from", .fail },
        .{ "none", "pass", "from:arc-seal", .fail },
        .{ "none; h=from", "pass", "from", .fail },
        .{ "none", "pass", "from:arc-authentication-results", .pass },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var zone: Zone = .{ .entries = &rfc_zone };
        var signed: Sha256 = .init(.{});
        const one = try sealByHand(a, &signed, unsigned_message, 1, c[0], "from", "");
        const two = try sealByHand(a, &signed, one, 2, c[1], c[2], "");
        try t.expectEqual(c[3], (try mail.arc.verify(a, two, zone.resolver())).status);
        // A second seal of the same set, above the good one.
        const twice = try std.mem.concat(a, u8, &.{ "ARC-Seal: i=1; cv=none\r\n", two });
        try t.expectEqual(mail.arc.Status.fail, (try mail.arc.verify(a, twice, zone.resolver())).status);
    }
    var zone: Zone = .{ .entries = &rfc_zone };
    for ([_]mail.arc.Status{ .fail, .pass }, 0..) |want, n| {
        var signed: Sha256 = .init(.{});
        try t.expectEqual(want, (try mail.arc.verify(a, try sealByHand(a, &signed, unsigned_message, n, "none", "from", ""), zone.resolver())).status);
    }
}

test "a large header costs its size once, however many signatures cover it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key: dkim.PrivateKey = try .fromSeed(@splat(1));
    var zone: Zone = .{ .entries = &.{txt("s._domainkey.a.example", try std.fmt.allocPrint(a, "k=ed25519; p={b64}", .{&key.ed25519.public_key.toBytes()}))} };
    const o: dkim.SignOptions = .{ .domain = "a.example", .selector = "s", .key = &key, .now = 0 };
    const long: [400_000]u8 = @splat('x');
    var m: []const u8 = "From: a@a.example\r\nSubject: " ++ long ++ "\r\n x\r\n\r\nHi.\r\n";
    const src = try dkim.Source.init(a, m);
    for (0..8) |_| m = try std.mem.concat(a, u8, &.{ try dkim.signFields(a, src, "from:subject", "DKIM-Signature", "v=1", o), m });
    for (0..50) |i| m = try std.mem.concat(a, u8, &.{ try mail.arc.seal(a, m, .{
        .domain = o.domain,
        .selector = o.selector,
        .key = o.key,
        .now = 0,
        .results = if (i == 0) "mx; none (" ++ long ++ "\r\n )" else "mx; none",
        .chain = .{ .status = if (i == 0) .none else .pass, .sets = i },
    }), m });
    var fixed: std.heap.FixedBufferAllocator = .init(try a.alloc(u8, 2 * m.len));
    const r = try dkim.verify(fixed.allocator(), m, zone.resolver(), .{ .now = 0 });
    for (r) |x| try t.expectEqual(dkim.Status.pass, x.status);
    try t.expectEqual(8, r.len);
    fixed.reset();
    const chain = try mail.arc.verify(fixed.allocator(), m, zone.resolver());
    try t.expectEqual(mail.arc.Status.pass, chain.status);
    try t.expectEqual(50, chain.sets);
}

test "a header over 1 MiB is not looked at" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: [1 << 20]u8 = @splat('x');
    var zone: Zone = .{ .entries = &.{} };
    try t.expectError(error.HeaderTooLarge, dkim.verify(a, "Subject: " ++ long ++ "\r\n\r\n", zone.resolver(), .{ .now = 0 }));
    try t.expectError(error.HeaderTooLarge, mail.arc.verify(a, "Subject: " ++ long ++ "\r\n\r\n", zone.resolver()));
    try t.expectEqual(0, (try dkim.verify(a, "\r\n" ++ long, zone.resolver(), .{ .now = 0 })).len);
}

test "an older signature over a part of the body does not count" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = (try dkim.Source.init(a, unsigned_message)).body;
    var whole: u64 = 0;
    while (dkim.hashBody(body, .relaxed, whole + 1) != null) whole += 1;
    for ([_][]const u8{ "", try std.fmt.allocPrint(a, "; l={d}", .{whole}) }, [_]usize{ 0, 2 }) |more, oldest| {
        var zone: Zone = .{ .entries = &rfc_zone };
        var signed: Sha256 = .init(.{});
        const one = try sealByHand(a, &signed, unsigned_message, 1, "none", "from", more);
        try t.expectEqual(mail.arc.Status.pass, (try mail.arc.verify(a, one, zone.resolver())).status);
        const r = try mail.arc.verify(a, try sealByHand(a, &signed, one, 2, "pass", "from", ""), zone.resolver());
        try t.expectEqual(mail.arc.Status.pass, r.status);
        try t.expectEqual(oldest, r.oldest_pass);
    }
}

test "Authentication-Results" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ar = mail.authres;
    try t.expectEqualStrings("mx.example; none", try ar.write(a, "mx.example", &.{}));
    const list = try ar.items(a, .{
        .spf = .{ .result = .{ .status = .fail }, .query = .{ .ip = .{ .v4 = .{ 192, 0, 2, 1 } }, .helo = "h", .mail_from = "a\r\nX: y; dkim=pass@b.example" } },
        .dkim = &.{.{ .status = .fail, .reason = .body_changed, .domain = "b.example", .identity = "@b.example", .algorithm = .rsa, .signature = "ab/c+=" }},
        .dmarc = .{ .result = .{ .status = .pass }, .author = "b.example" },
        .arc = .{ .status = .none },
    });
    try t.expectEqualStrings("mx.example;\r\n\tspf=fail\r\n\t smtp.mailfrom=\"a??X: y; dkim=pass@b.example\"" ++
        ";\r\n\tdkim=fail reason=\"body changed\"\r\n\t header.d=b.example\r\n\t header.i=@b.example\r\n\t header.b=\"ab/c+=\"\r\n\t header.a=rsa-sha256" ++
        ";\r\n\tdmarc=pass\r\n\t header.from=b.example;\r\n\tarc=none", try ar.write(a, "mx.example", list));
    for ([_]ar.Item{ .{ .method = "a b", .result = "pass" }, .{ .method = "a", .result = "pass;x" }, .{ .method = "a", .result = "x", .properties = &.{.{ .name = "x", .value = "" }} } }) |bad| try t.expectError(error.BadValue, ar.write(a, "mx", &.{bad}));
    // RFC 8601 appendix B, and forms made to get past a border.
    for ([_][]const u8{ " example.com 1; none", " example.com;\r\n spf=pass smtp.mailfrom=example.net", "Example.COM", " (a) \"example.com\" (b); x", "\r\n example.com\r\n ;x", "(", " \"example.com" }) |s| try t.expect(try ar.claims(a, s, "example.com"));
    for ([_][]const u8{ " example.org 1; none", "xexample.com; none", " \"a;example.com\"; none" }) |s| try t.expect(!try ar.claims(a, s, "example.com"));
}
