//! Damaged signatures, keys and records. Messages and records lie directly before unreadable
//! pages, so that one byte read too far ends the run.

const std = @import("std");
const t = std.testing;
const mail = @import("zig_mail");
const Guarded = @import("guarded.zig").Guarded;

fn cases(comptime n: usize) usize {
    return n * @import("settings").fuzz_share / 100;
}

const seeds = @embedFile("rfc_auth.txt");

fn piece(name: []const u8) []const u8 {
    const start = std.mem.indexOf(u8, seeds, name).? + name.len + 1;
    return seeds[start .. std.mem.indexOfPos(u8, seeds, start, "%% ") orelse seeds.len];
}

/// Answers every TXT question with the same record and counts.
const Everywhere = struct {
    record: []const u8,
    questions: usize = 0,

    fn query(ctx: ?*anyopaque, a: std.mem.Allocator, _: []const u8, kind: mail.dns.Type) mail.dns.Error!mail.dns.Answer {
        const me: *Everywhere = @ptrCast(@alignCast(ctx.?));
        me.questions += 1;
        const n: usize = if (kind == .txt) 1 else 12;
        const out = try a.alloc(mail.dns.Record, n);
        for (out, 0..) |*r, i| r.* = switch (kind) {
            .txt => .{ .txt = me.record },
            .a => .{ .a = .{ 192, 0, 2, @intCast(i) } },
            .aaaa => .{ .aaaa = @splat(@intCast(i)) },
            .mx => .{ .mx = .{ .preference = 0, .host = "m.example" } },
            .ptr => .{ .ptr = "p.example." },
        };
        return .{ .records = out[0..if (kind == .mx) 10 else n] };
    }
};

const pieces = [_][]const u8{
    "v=spf1 ",    "include:",   "a",   "mx",       "ptr",                     "exists:", "redirect=",        "exp=",       "ip4:",   "ip6:",       "-all", " ",   "/",         "//",   "24",   "128", "%{",   "}",  "%",  "s", "l1r-", "d", "i",    "p",                "h",          "example.com",             ".",                            ":",     "=",     "192.0.2.1", "2001:db8::",
    "v=DMARC1; ", "p=reject; ", "sp=", "np=none;", "psd=y;",                  "t=y;",    "rua=mailto:x@y;",  "v=DKIM1;",   "k=rsa;", "k=ed25519;", "p=",   "MIG", "h=sha256;", "\x00", "\xff", "\t",  "\r\n", "\r", "\n", ";", "\"",   "(", "from", "DKIM-Signature: ", "ARC-Seal: ", "ARC-Message-Signature: ", "ARC-Authentication-Results: ", "i=1; ", "i=2; ", "i=50;",     "cv=none;",
    "cv=pass;",   "b=",         "bh=", "l=1;",     "l=18446744073709551615;", "x=1;",    "c=simple/simple;", "c=relaxed;",
};

fn damage(a: std.mem.Allocator, r: std.Random, seed: []const u8) !std.ArrayList(u8) {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, seed);
    for (0..r.uintLessThan(usize, 5)) |_| {
        const at = r.uintAtMost(usize, s.items.len);
        const cut = @min(r.uintLessThan(usize, 8), s.items.len - at);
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
    return s;
}

fn exercise(a: std.mem.Allocator, message: []const u8, record: []const u8, keys: *const [2]mail.dkim.PrivateKey) !void {
    var dns: Everywhere = .{ .record = record };
    const resolver: mail.dns.Resolver = .{ .ctx = &dns, .queryFn = Everywhere.query };
    const found = try mail.dkim.verify(a, message, resolver, .{ .now = 1, .allow_partial_body = true });
    try t.expect(found.len <= 8);
    const chain = try mail.arc.verify(a, message, resolver);
    try t.expect(dns.questions <= 8 + 1 + 50 + 49);

    dns.questions = 0;
    for ([_][]const u8{ "192.0.2.1", "2001:db8::1" }, keys) |ip, *key| {
        const q: mail.spf.Query = .{ .ip = try .parse(ip), .helo = "h.example", .mail_from = "a.b-c@example.com" };
        const spf = try mail.spf.check(a, resolver, q);
        if (spf.explanation) |e| for (e) |c| try t.expect(c >= ' ' and c < 0x7f);
        const m = try mail.Message.parse(a, message, .{});
        const author = mail.dmarc.authorDomain(a, m.root()) catch "a.b.example.com";
        const dmarc = try mail.dmarc.check(a, resolver, .{ .author = author, .spf = spf.domain, .dkim = &.{"x.example.com"} });
        const list = try mail.authres.items(a, .{ .spf = .{ .result = spf, .query = q }, .dkim = found, .dmarc = .{ .result = dmarc, .author = author }, .arc = chain });
        const results = try mail.authres.write(a, "mx.example", list);
        try t.expect(try mail.authres.claims(a, results, "mx.example"));
        const line = try mail.header.unfold(a, results);
        try t.expect(!mail.text.hasControl(try std.mem.replaceOwned(u8, a, line, "\t", " ")));

        // What is signed here has to hold here.
        const o: mail.dkim.SignOptions = .{ .domain = "example.com", .selector = "s", .key = key, .now = 1 };
        const f = mail.dkim.sign(a, message, o) catch |e| switch (e) {
            error.NoFrom => continue,
            else => return e,
        };
        const sealed = try std.mem.concat(a, u8, &.{ f, message });
        var own: Everywhere = .{ .record = std.mem.trimEnd(u8, piece(if (key.* == .rsa) "test._domainkey.football.example.com" else "brisbane._domainkey.football.example.com"), "\n") };
        const r = try mail.dkim.verify(a, sealed, .{ .ctx = &own, .queryFn = Everywhere.query }, .{ .now = 1 });
        try t.expectEqual(mail.dkim.Status.pass, r[0].status);
    }
    // For each address: 11 records, 10 terms, 10 hosts for each, the names of the client and
    // their hosts, an explanation; then two walks and a question whether the name is there.
    try t.expect(dns.questions <= 2 * (11 + 10 + 100 + 1 + 10 + 1 + 3 * 8 + 1));
    _ = try mail.authres.claims(a, record, "mx.example");
    _ = mail.spf.Ip.parse(record) catch {};
    _ = mail.dkim.PrivateKey.fromPem(record) catch {};
}

fn privateKeys() ![2]mail.dkim.PrivateKey {
    return .{ try .fromSeed(@splat(1)), try .fromPem(piece("rsa key")) };
}

test "damaged messages and records" {
    const g = try Guarded.init(8192);
    defer g.deinit();
    const h = try Guarded.init(8192);
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var seed: [32]u8 = undefined;
    try std.base64.standard.Decoder.decode(&seed, std.mem.trimEnd(u8, piece("ed25519 seed"), "\n"));
    const keys = [_]mail.dkim.PrivateKey{ try .fromSeed(seed), try .fromPem(piece("rsa key")) };
    const records = [_][]const u8{
        std.mem.trimEnd(u8, piece("brisbane._domainkey.football.example.com"), "\n"),                            std.mem.trimEnd(u8, piece("test._domainkey.football.example.com"), "\n"),
        "v=spf1 a mx:%{d2} include:%{ir}.x.example ptr exists:%{l1r-}.%{h} ip4:192.0.2.0/28 -all exp=e.example", "v=spf1 mx mx mx mx mx mx mx mx mx redirect=example.com",
        "v=DMARC1; p=reject; sp=quarantine; np=none; rua=mailto:a@b.example",                                    "%{s} is not %{c} of %{r} at %{t}",
        "",
    };
    // A message with a chain of two, sealed with the key that the first record holds.
    var setup: std.heap.ArenaAllocator = .init(t.allocator);
    defer setup.deinit();
    var chain = piece("message");
    for (0..2) |_| {
        var dns: Everywhere = .{ .record = records[0] };
        const o = try mail.arc.verify(setup.allocator(), chain, .{ .ctx = &dns, .queryFn = Everywhere.query });
        chain = try std.mem.concat(setup.allocator(), u8, &.{ try mail.arc.seal(setup.allocator(), chain, .{ .domain = "e.example", .selector = "s", .key = &keys[0], .now = 1, .results = "mx; none", .chain = o }), chain });
    }
    var prng = std.Random.DefaultPrng.init(6);
    const r = prng.random();
    for (0..cases(5_000)) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const m = try damage(a, r, if (r.boolean()) chain else piece("message"));
        const record = try damage(a, r, records[r.uintLessThan(usize, records.len)]);
        if (m.items.len > 8192 or record.items.len > 8192) continue;
        try exercise(a, g.put(m.items), h.put(record.items), &keys);
    }
}

test "running out of memory" {
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn f(gpa: std.mem.Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const keys = try privateKeys();
            exercise(arena.allocator(), piece("message"), "v=spf1 a mx ptr exists:%{ir}.%{p} -all exp=%{d}", &.{ keys[1], keys[1] }) catch |e| return if (e == error.OutOfMemory) e else error.Wrong;
        }
    }.f, .{});
}
