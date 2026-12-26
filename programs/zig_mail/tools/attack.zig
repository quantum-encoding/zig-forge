//! Attacks, to be built in ReleaseSafe:
//!
//!     attack cost                         time and memory for messages made to be expensive
//!     attack signed|received|written SECONDS SEED
//!
//! `signed` changes signed messages and compares every verdict with a second canonical form,
//! written from RFC 6376 section 3.4 another way. `received` gives the SMTP receiver random
//! conversations and compares the messages it hands on with a reading of all the bytes at once.
//! `written` composes messages from hostile strings: only the fields asked for may be there.

const std = @import("std");
const mail = @import("zig_mail");
const Allocator = std.mem.Allocator;
const dkim = mail.dkim;

fn milliseconds() f64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(f64, @floatFromInt(ts.sec)) * 1e3 + @as(f64, @floatFromInt(ts.nsec)) / 1e6;
}

/// Counts what is held, and the most that was.
const Counter = struct {
    under: Allocator,
    held: usize = 0,
    most: usize = 0,

    fn allocator(c: *Counter) Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn add(c: *Counter, old: usize, new: usize) void {
        c.held = c.held - old + new;
        c.most = @max(c.most, c.held);
    }
    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        const p = c.under.rawAlloc(n, alignment, ra) orelse return null;
        c.add(0, n);
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        if (!c.under.rawResize(m, alignment, n, ra)) return false;
        c.add(m.len, n);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        const p = c.under.rawRemap(m, alignment, n, ra) orelse return null;
        c.add(m.len, n);
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        c.under.rawFree(m, alignment, ra);
        c.add(m.len, 0);
    }
};

/// One key under every name.
const Keys = struct {
    record: []const u8,

    fn of(a: Allocator, key: *const dkim.PrivateKey) !Keys {
        return .{ .record = try std.fmt.allocPrint(a, "v=DKIM1; k=ed25519; p={b64}", .{&key.ed25519.public_key.toBytes()}) };
    }
    fn resolver(k: *Keys) mail.dns.Resolver {
        return .{ .ctx = k, .queryFn = query };
    }
    fn query(ctx: ?*anyopaque, a: Allocator, _: []const u8, _: mail.dns.Type) mail.dns.Error!mail.dns.Answer {
        const k: *Keys = @ptrCast(@alignCast(ctx.?));
        const out = try a.alloc(mail.dns.Record, 1);
        out[0] = .{ .txt = k.record };
        return .{ .records = out };
    }
};

const What = enum { parse, parse_all, dkim, arc };

fn measure(gpa: Allocator, name: []const u8, what: What, message: []const u8, keys: *Keys) !void {
    var counter: Counter = .{ .under = gpa };
    var arena: std.heap.ArenaAllocator = .init(counter.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const start = milliseconds();
    var said: []const u8 = "";
    switch (what) {
        .dkim => if (dkim.verify(a, message, keys.resolver(), .{ .now = 1 })) |r| {
            said = if (r.len == 0) "none" else @tagName(r[r.len - 1].status);
        } else |e| {
            said = @errorName(e);
        },
        .arc => if (mail.arc.verify(a, message, keys.resolver())) |r| {
            said = @tagName(r.status);
        } else |e| {
            said = @errorName(e);
        },
        .parse, .parse_all => if (mail.Message.parse(a, message, .{})) |m| {
            said = try std.fmt.allocPrint(gpa, "{d} parts", .{m.parts.len});
            if (what == .parse_all) for (m.parts) |*p| {
                for (p.fields) |f| {
                    _ = mail.address.parseMailboxes(a, f.value) catch {};
                    _ = try mail.encoded_word.decode(a, try mail.header.unfold(a, f.value));
                    _ = try mail.param.parse(a, f.value, .media_type);
                    _ = try mail.address.parseMessageIds(a, f.value);
                    _ = mail.date.parse(f.value) catch {};
                }
                _ = try p.fileName(a);
                if (p.first_child == null) _ = p.textBody(a) catch {};
            };
        } else |e| {
            said = @errorName(e);
        },
    }
    const took = milliseconds() - start;
    std.debug.print("{s:<44} {d:>6.1} MiB {d:>9.1} ms {d:>8.1} MiB of memory   {s}\n", .{ name, @as(f64, @floatFromInt(message.len)) / (1 << 20), took, @as(f64, @floatFromInt(counter.most)) / (1 << 20), said });
}

fn repeated(a: Allocator, before: []const u8, part: []const u8, size: usize, after: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, before);
    while (out.items.len + part.len + after.len <= size) try out.appendSlice(a, part);
    try out.appendSlice(a, after);
    return out.items;
}

fn cost(gpa: Allocator, a: Allocator) !void {
    const key: dkim.PrivateKey = try .fromSeed(@splat(7));
    var keys: Keys = try .of(a, &key);
    const from = "From: a@a.example\r\n";
    for ([_]usize{ 1 << 19, 24 << 20 }) |size| {
        // Eight signatures over a large header.
        var m = try repeated(a, from ++ "Subject: x", "\r\n xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", size, "\r\n\r\nbody\r\n");
        const src = dkim.Source.init(a, m) catch null;
        if (src) |s| {
            for (0..8) |_| m = try std.mem.concat(a, u8, &.{ try dkim.signFields(a, s, "from:subject", "DKIM-Signature", "v=1", .{ .domain = "a.example", .selector = "s", .key = &key, .now = 1 }), m });
        }
        try measure(gpa, "DKIM: 8 signatures over a large header", .dkim, m, &keys);
        // A chain as long as allowed whose first set is large.
        m = from ++ "\r\nbody\r\n";
        const sets: usize = 50;
        for (0..sets) |i| {
            const chain: mail.arc.Result = .{ .status = if (i == 0) .none else .pass, .sets = i };
            const results = if (i == 0) try repeated(a, "mx; none (", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\r\n ", size, ")") else "mx; none";
            m = try std.mem.concat(a, u8, &.{ mail.arc.seal(a, m, .{ .domain = "a.example", .selector = "s", .key = &key, .now = 1, .results = results, .chain = chain }) catch break, m });
        }
        try measure(gpa, "ARC: 50 sets over a large first one", .arc, m, &keys);
    }
    // Names without end in every signature, and fields to look through for each.
    {
        var names: std.ArrayList(u8) = .empty;
        try names.appendSlice(a, "from");
        for (0..499) |_| try names.appendSlice(a, ":x");
        var m = try repeated(a, from, "y:\r\n", from.len + 4 * 1990, "\r\nbody\r\n");
        const src = try dkim.Source.init(a, m);
        for (0..8) |_| m = try std.mem.concat(a, u8, &.{ try dkim.signFields(a, src, names.items, "DKIM-Signature", "v=1", .{ .domain = "a.example", .selector = "s", .key = &key, .now = 1 }), m });
        try measure(gpa, "DKIM: 500 names in 2000 fields, 8 times", .dkim, m, &keys);
    }
    const large = 24 << 20;
    const small = 1 << 20;
    const mixed = "Content-Type: multipart/mixed; boundary=b\r\n\r\n";
    const shapes = [_]struct { []const u8, What, []const u8, []const u8, usize, []const u8 }{
        .{ "body of blank lines", .dkim, from ++ "DKIM-Signature: v=1; a=ed25519-sha256; c=relaxed/relaxed; d=a.example; s=s; h=from; bh=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=; b=AAAA\r\n\r\n", "\r\n", large, "x" },
        .{ "parts without end", .parse, mixed, "--b\r\n\r\n", large, "" },
        .{ "lines that begin like a boundary", .parse, mixed, "\r\n--", large, "" },
        .{ "lines that are nearly the boundary", .parse, mixed, "--bb\r\n", large, "" },
        .{ "base64", .parse_all, "Content-Transfer-Encoding: base64\r\n\r\n", "QUJD\r\n", large, "" },
        .{ "quoted-printable", .parse_all, "Content-Transfer-Encoding: quoted-printable\r\n\r\n", "=20 \t\r\n", large, "" },
        .{ "ill-formed text", .parse_all, "Content-Type: text/plain; charset=utf-8\r\n\r\n", "\xff", large, "" },
        .{ "fields", .parse_all, "", "a:\r\n", small, "" },
        .{ "addresses", .parse_all, "From: ", "a@b,", small, "\r\n\r\n" },
        .{ "names", .parse_all, "From: ", "a b c <d@e>,", small, "\r\n\r\n" },
        .{ "comments in comments", .parse_all, "From: ", "(", small, "\r\n\r\n" },
        .{ "comments", .parse_all, "From: a@b", "(x)", small, "\r\n\r\n" },
        .{ "routes", .parse_all, "From: <", "@a,", small, "\r\n\r\n" },
        .{ "quotes", .parse_all, "From: ", "\"\"", small, "\r\n\r\n" },
        .{ "encoded words", .parse_all, "Subject: ", "=?utf-8?q?=41?= ", small, "\r\n\r\n" },
        .{ "encoded words cut off", .parse_all, "Subject: ", "=?utf-8?q?", small, "\r\n\r\n" },
        .{ "question marks", .parse_all, "Subject: ", "=?", small, "\r\n\r\n" },
        .{ "parameters", .parse_all, "Content-Type: text/plain", ";a=b", small, "\r\n\r\n" },
        .{ "pieces of a parameter", .parse_all, "Content-Type: text/plain", ";a*1=b", small, "\r\n\r\n" },
        .{ "identifiers", .parse_all, "References: ", "<a@b>", small, "\r\n\r\n" },
        .{ "identifiers not closed", .parse_all, "References: ", "<", small, "\r\n\r\n" },
        .{ "folds", .parse_all, "Subject: x", "\n ", small, "\r\n\r\n" },
    };
    for (shapes) |s| try measure(gpa, s[0], s[1], try repeated(a, s[2], s[3], s[4], s[5]), &keys);
}

const Sha256 = std.crypto.hash.sha2.Sha256;

fn soup(a: Allocator, r: std.Random, pieces: []const []const u8, most: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..r.uintAtMost(usize, most)) |_| try out.appendSlice(a, pieces[r.uintLessThan(usize, pieces.len)]);
    return out.items;
}

fn dump(name: []const u8, s: []const u8) void {
    std.debug.print("{s}: \"{f}\"\n", .{ name, std.ascii.hexEscape(s, .lower) });
}

/// `s` with every line end written CRLF.
fn crlf(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s, 0..) |c, i| {
        if (c == '\n' and (i == 0 or s[i - 1] != '\r')) try out.append(a, '\r');
        try out.append(a, c);
    }
    return out.items;
}

fn swap(a: Allocator, s: []const u8, old: []const u8, new: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, a, s, old, new);
}

/// Spaces and tabs in a row made one space, in the whole of `s`.
fn squeeze(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try swap(a, s, "\t", " ")) |c| if (c != ' ' or out.items.len == 0 or out.items[out.items.len - 1] != ' ') try out.append(a, c);
    return out.items;
}

/// Section 3.4.2 by its steps, over a whole field with CRLF line ends and without the last one.
fn relaxedField(a: Allocator, field: []const u8) ![]const u8 {
    const colon = std.mem.indexOfScalar(u8, field, ':').?;
    const name = std.mem.trimEnd(u8, field[0..colon], " \t");
    const value = std.mem.trim(u8, try squeeze(a, try swap(a, field[colon + 1 ..], "\r\n", "")), " ");
    return std.mem.concat(a, u8, &.{ try std.ascii.allocLowerString(a, name), ":", value });
}

/// Sections 3.4.3 and 3.4.4 by their steps.
fn canonicalBody(a: Allocator, body: []const u8, canon: dkim.Canon) ![]const u8 {
    var s = try crlf(a, body);
    if (s.len != 0 and !std.mem.endsWith(u8, s, "\r\n")) s = try std.mem.concat(a, u8, &.{ s, "\r\n" });
    if (canon == .relaxed) s = try swap(a, try squeeze(a, s), " \r\n", "\r\n");
    while (std.mem.endsWith(u8, s, "\r\n\r\n")) s = s[0 .. s.len - 2];
    if (std.mem.eql(u8, s, "\r\n")) s = "";
    return if (s.len == 0 and canon == .simple) "\r\n" else s;
}

fn sha(s: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(s, &out, .{});
    return out;
}

const bytes = [_][]const u8{ " ", " ", "\t", "\r\n", "\r\n", "\n", "\r", "a", "B", ":", ";", "=", "b=", "\x00", "\xff", ".", "word" };

fn signed(a: Allocator, r: std.Random, key: *const dkim.PrivateKey, keys: *Keys) !bool {
    // The forms, for anything.
    const body = try soup(a, r, &bytes, 30);
    for ([_]dkim.Canon{ .simple, .relaxed }) |canon| {
        const mine = try canonicalBody(a, body, canon);
        const limit = r.uintAtMost(usize, 40);
        if (!std.mem.eql(u8, &sha(mine), &dkim.hashBody(body, canon, null).?) or
            !std.meta.eql(if (limit > mine.len) null else @as(?[32]u8, sha(mine[0..limit])), dkim.hashBody(body, canon, limit)))
        {
            dump("body", body);
            return false;
        }
    }
    var head: std.ArrayList(u8) = .empty;
    var want: std.ArrayList([]const u8) = .empty;
    for (0..1 + r.uintLessThan(usize, 6)) |_| {
        const names = [_][]const u8{ "From", "from", "SUBJECT", "To ", "X-a\t" };
        var field: std.ArrayList(u8) = .empty;
        try field.appendSlice(a, names[r.uintLessThan(usize, names.len)]);
        try field.append(a, ':');
        for (try soup(a, r, &bytes, 12)) |c| {
            try field.append(a, c);
            if (c == '\n') try field.append(a, if (r.boolean()) ' ' else '\t');
        }
        // A last line of white space alone would be read as the end of the header by some.
        try field.append(a, 'x');
        try head.appendSlice(a, field.items);
        try head.appendSlice(a, if (r.boolean()) "\r\n" else "\n");
        try want.append(a, try crlf(a, field.items));
    }
    const m = try std.mem.concat(a, u8, &.{ head.items, "\r\n", body });
    const src = try dkim.Source.init(a, m);
    if (src.fields.len != want.items.len or !std.mem.eql(u8, src.body, body)) {
        dump("message", m);
        return false;
    }
    for (src.fields, want.items) |f, w| for ([_]dkim.Canon{ .simple, .relaxed }) |canon| {
        var hash: Sha256 = .init(.{});
        dkim.hashField(&hash, f, canon);
        if (!std.mem.eql(u8, &sha(if (canon == .simple) w else try relaxedField(a, w)), &hash.finalResult())) {
            dump("field", w);
            return false;
        }
    };
    // A signature holds after a change if, and only if, what it covers has the same form.
    const o: dkim.SignOptions = .{ .domain = "a.example", .selector = "s", .key = key, .now = 1, .header_canon = if (r.boolean()) .simple else .relaxed, .body_canon = if (r.boolean()) .simple else .relaxed };
    const names = "from:from:subject:to";
    const one = try dkim.signFields(a, src, names, "DKIM-Signature", "v=1", o);
    var other = try std.mem.concat(a, u8, &.{ m, "" });
    const change = r.uintLessThan(usize, other.len);
    other = switch (r.uintLessThan(u8, 3)) {
        0 => try std.mem.concat(a, u8, &.{ other[0..change], bytes[r.uintLessThan(usize, bytes.len)], other[change..] }),
        1 => try std.mem.concat(a, u8, &.{ other[0..change], other[change + 1 ..] }),
        else => other,
    };
    const covered = struct {
        fn of(al: Allocator, x: []const u8, opt: dkim.SignOptions) !?[]const u8 {
            const got = dkim.Source.init(al, x) catch return null;
            var out: std.ArrayList(u8) = .empty;
            var from: usize = 0;
            var once = [_]bool{ false, false };
            var i = got.fields.len;
            // The names are signed in the order of `names`, the lowest field first.
            var lists: [4]?[]const u8 = @splat(null);
            while (i > 0) {
                i -= 1;
                const raw = try crlf(al, got.fields[i].raw);
                const name = std.mem.trimEnd(u8, raw[0..std.mem.indexOfScalar(u8, raw, ':').?], " \t");
                const form = if (opt.header_canon == .simple) raw else try relaxedField(al, raw);
                if (std.ascii.eqlIgnoreCase(name, "from") and from < 2) {
                    lists[from] = form;
                    from += 1;
                } else for ([_][]const u8{ "subject", "to" }, &once, lists[2..]) |n, *seen, *place| {
                    if (!seen.* and std.ascii.eqlIgnoreCase(name, n)) {
                        seen.* = true;
                        place.* = form;
                    }
                }
            }
            for (lists) |l| if (l) |form| {
                try out.appendSlice(al, form);
                try out.appendSlice(al, "\r\n");
            };
            try out.appendSlice(al, "\x00body\x00");
            try out.appendSlice(al, try canonicalBody(al, got.body, opt.body_canon));
            return out.items;
        }
    }.of;
    const before = (try covered(a, m, o)).?;
    const whole = try std.mem.concat(a, u8, &.{ one, other });
    const after = try covered(a, other, o);
    // What was changed may have become a line of the signature.
    if (other.len != 0 and (other[0] == ' ' or other[0] == '\t')) return true;
    const results = dkim.verify(a, whole, keys.resolver(), .{ .now = 1 }) catch return after == null;
    const holds = results.len != 0 and results[0].status == .pass;
    if (results.len != 1 or holds != (after != null and std.mem.eql(u8, before, after.?))) {
        dump("signed", m);
        dump("changed", whole);
        return false;
    }
    return true;
}

const Took = struct {
    a: Allocator,
    all: std.ArrayList([]const u8) = .empty,

    fn recipient(_: *anyopaque, _: *const mail.smtp_server.Session, to: []const u8) ?mail.smtp_server.Refusal {
        return if (std.mem.startsWith(u8, to, "no")) .{ .code = 550, .text = "no" } else null;
    }
    fn message(ctx: *anyopaque, _: *const mail.smtp_server.Session, e: mail.smtp_server.Envelope, m: []const u8) ?mail.smtp_server.Refusal {
        const x: *Took = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, m, "spam") != null) return .{ .code = 550, .text = "no" };
        x.all.append(x.a, std.fmt.allocPrint(x.a, "{s}>{d}>{s}", .{ e.from, e.to.len, m }) catch return .{ .code = 451, .text = "" }) catch return .{ .code = 451, .text = "" };
        return null;
    }
};

fn received(a: Allocator, r: std.Random) !bool {
    const lines = [_][]const u8{ "MAIL FROM:<a@a.example>\r\n", "RCPT TO:<b@b.example>\r\n", "DATA\r\n", "RCPT TO:<no@b.example>\r\n", "RSET\r\n", "NOOP\r\n", "HELP\r\n", "EHLO c.example\r\n" };
    const text = [_][]const u8{ "\r\n", "\r\n", "\r\n", ".", ".", "\r\n.\r\n", "x", "spam", "\r", "\n", "\r\n.\n", "\n.\r\n", "DATA\r\n", "MAIL FROM:<evil@a.example>\r\n", "RCPT TO:<b@b.example>\r\n" };
    // Bare line ends are rare in half of the conversations, so that these go on for longer.
    const calm = r.boolean();
    var peer: std.ArrayList(u8) = .empty;
    if (r.uintLessThan(u8, 10) != 0) try peer.appendSlice(a, "EHLO c.example\r\n");
    for (0..r.uintAtMost(usize, 30)) |_| {
        if (r.boolean()) try peer.appendSlice(a, lines[r.uintLessThan(usize, lines.len)]) else {
            try peer.appendSlice(a, "MAIL FROM:<a@a.example>\r\nRCPT TO:<b@b.example>\r\nDATA\r\n");
            try peer.appendSlice(a, try soup(a, r, text[0..if (calm) 8 else text.len], 12));
            try peer.appendSlice(a, "\r\n.\r\n");
        }
    }
    const config: mail.smtp_server.Config = .{ .name = "mx.example", .max_message = r.uintAtMost(usize, 60), .max_recipients = 1 + r.uintLessThan(usize, 3), .max_errors = 1 + r.uintLessThan(usize, 10), .max_idle_commands = 5 + r.uintLessThan(usize, 20) };

    // The second reading.
    var want: std.ArrayList([]const u8) = .empty;
    var rest: []const u8 = peer.items;
    var hello = false;
    var from: ?[]const u8 = null;
    var to: usize = 0;
    var errors: usize = 0;
    var idle: usize = 0;
    const end: []const u8 = while (true) {
        const stop = std.mem.indexOfAny(u8, rest, "\r\n") orelse break "Closed";
        if (stop + 1 == rest.len and rest[stop] == '\r') break "Closed";
        if (!std.mem.startsWith(u8, rest[stop..], "\r\n")) break "closed";
        const l = rest[0..stop];
        rest = rest[stop + 2 ..];
        const is = struct {
            fn of(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.of;
        idle += 1;
        if (is(l, "EHLO c.example")) {
            hello = true;
            from = null;
            to = 0;
        } else if (is(l, "RSET")) {
            from = null;
            to = 0;
        } else if (is(l, "NOOP")) {} else if (std.mem.startsWith(u8, l, "MAIL FROM:<") and hello and from == null) {
            from = l["MAIL FROM:<".len .. l.len - 1];
        } else if (is(l, "RCPT TO:<b@b.example>") and from != null) {
            if (to < config.max_recipients) to += 1;
        } else if (is(l, "RCPT TO:<no@b.example>") and from != null) {
            if (to < config.max_recipients) errors += 1;
        } else if (is(l, "DATA") and to != 0) {
            idle = 0;
            const all = if (std.mem.startsWith(u8, rest, ".\r\n")) "" else rest[0 .. (std.mem.indexOf(u8, rest, "\r\n.\r\n") orelse break "Closed") + 2];
            rest = rest[all.len + 3 ..];
            var m: std.ArrayList(u8) = .empty;
            var bad = false;
            var it = std.mem.splitSequence(u8, all, "\r\n");
            while (it.next()) |x| {
                if (std.mem.indexOfAny(u8, x, "\r\n") != null) bad = true;
                if (it.peek() == null) break;
                try m.appendSlice(a, if (x.len != 0 and x[0] == '.') x[1..] else x);
                try m.appendSlice(a, "\r\n");
            }
            if (bad or m.items.len > config.max_message or std.mem.indexOf(u8, m.items, "spam") != null) errors += 1 else {
                errors = 0;
                try want.append(a, try std.fmt.allocPrint(a, "{s}>{d}>{s}", .{ from.?, to, m.items }));
            }
            from = null;
            to = 0;
        } else {
            const known = for ([_][]const u8{ "MAIL ", "RCPT ", "DATA" }) |k| {
                if (std.mem.startsWith(u8, l, k)) break true;
            } else false;
            if (!known) idle -= 1;
            errors += 1;
        }
        if (errors >= config.max_errors or idle >= config.max_idle_commands) break "closed";
    };

    var took: Took = .{ .a = a };
    var script: mail.line.Script = .{ .peer = peer.items, .piece = 1 + r.uintLessThan(usize, 40), .by_line = true };
    var s: mail.smtp_server.Session = .init(a, &config, .{ .ctx = &took, .recipientFn = Took.recipient, .messageFn = Took.message }, script.transport());
    defer s.deinit();
    const got: []const u8 = if (s.run()) |e| @tagName(e) else |e| @errorName(e);
    const same = took.all.items.len == want.items.len and std.mem.eql(u8, got, end) and for (took.all.items, want.items) |x, y| {
        if (!std.mem.eql(u8, x, y)) break false;
    } else true;
    if (!same) {
        dump("conversation", peer.items);
        std.debug.print("{any}\n{s} with {d} messages, not {s} with {d}\n", .{ config, got, took.all.items.len, end, want.items.len });
    }
    return same;
}

const tame = [_][]const u8{ "a", "b c", " ", "  ", "\t", "\"", "\\", "<", ">", "@", ",", ";", ":", "(", ")", "=?utf-8?q?=0ABcc:x?=", "=?", "?=", "\u{e9}", "\u{4e2d}", "'", "%0a", "*", "=", ".", "wwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwww" };
const hostile = tame ++ [_][]const u8{ "\r\n", "\n", "\r", "\r\nBcc: evil@x.example", "\r\n\r\n", "\u{85}", "\x00", "\xff" };

/// The reader puts U+FFFD in the place of controls.
fn shown(a: Allocator, s: []const u8) ![]const u8 {
    return swap(a, s, "\u{85}", "\u{FFFD}");
}

fn random(ctx: ?*anyopaque, out: []u8) void {
    const r: *std.Random.DefaultPrng = @ptrCast(@alignCast(ctx.?));
    r.random().bytes(out);
}

fn written(a: Allocator, r: std.Random, prng: *std.Random.DefaultPrng) !bool {
    // One value is hostile and the others are not, or most messages would be refused.
    const bad = r.uintLessThan(usize, 12);
    const pick = struct {
        fn of(al: Allocator, x: std.Random, yes: bool, most: usize) ![]const u8 {
            return soup(al, x, if (yes) &hostile else &tame, most);
        }
    }.of;
    const subject = try pick(a, r, bad == 0, 8);
    const name = try pick(a, r, bad == 1, 4);
    const local = if (bad == 2) try pick(a, r, true, 4) else "ann";
    const domain = if (bad == 3) try pick(a, r, true, 3) else "a.example";
    const extra = try pick(a, r, bad == 4, 6);
    const extra_name = if (bad == 5) try pick(a, r, true, 2) else "X-Extra";
    const file = try pick(a, r, bad == 6, 6);
    const content = try pick(a, r, true, 12);
    const value = try pick(a, r, bad == 7, 4);
    const id = if (bad == 8) try pick(a, r, true, 3) else "1@a.example";
    const media = if (bad == 9) try std.mem.concat(a, u8, &.{ "application/", try pick(a, r, true, 2) }) else "application/x";
    const key = if (bad == 10) try pick(a, r, true, 2) else "key";
    const box: mail.Mailbox = .{ .name = name, .local = local, .domain = domain };
    const draft: mail.Draft = .{
        .from = &.{box},
        .to = &.{ box, .{ .local = "bob", .domain = "b.example" } },
        .subject = subject,
        .date = .{ .unix = r.int(u31) },
        .message_id = id,
        .extra = &.{.{ .name = extra_name, .value = extra, .kind = if (r.boolean()) .text else .structured }},
        .body = .{ .multipart = .{ .parts = &.{
            .{ .text = .{ .text = content } },
            .{ .data = .{ .bytes = content, .media_type = media, .params = &.{.{ .name = key, .value = value }}, .disposition = .{ .file_name = file } } },
        } } },
    };
    var out: std.Io.Writer.Allocating = .init(a);
    mail.compose.write(&out.writer, &draft, .{ .utf8 = r.boolean(), .entropy = .{ .ctx = prng, .fillFn = random } }) catch |e| return e != error.WriteFailed;
    const m = out.written();
    const why: []const u8 = why: {
        var it = std.mem.splitSequence(u8, m, "\r\n");
        while (it.next()) |l| {
            if (l.len > 998) break :why "a long line";
            if (std.mem.indexOfAny(u8, l, "\r\n\x00") != null) break :why "a line end alone";
        }
        const got = try mail.Message.parse(a, m, .{});
        if (got.parts.len != 3) break :why "parts";
        var names: [10][]const u8 = .{ "Date", "From", "To", "Message-ID", "Subject", extra_name, "MIME-Version", "Content-Type", "", "" };
        var n: usize = 8;
        if (subject.len == 0) {
            std.mem.copyForwards([]const u8, names[4..7], names[5..8]);
            n = 7;
        }
        if (got.root().fields.len != n) break :why "fields";
        for (got.root().fields, names[0..n]) |f, x| if (!std.mem.eql(u8, f.name, x)) break :why "names of fields";
        if (!std.mem.eql(u8, (try got.root().textOf(a, "Subject")) orelse "", try shown(a, subject))) break :why "subject";
        const from = mail.address.parseMailboxes(a, got.root().field("From").?.value) catch break :why "From";
        const to = mail.address.parseMailboxes(a, got.root().field("To").?.value) catch break :why "To";
        if (from.len != 1 or to.len != 2) break :why "number of addresses";
        for ([_]mail.Mailbox{ from[0], to[0] }) |x| {
            if (!std.mem.eql(u8, x.local, local) or !std.mem.eql(u8, x.domain, domain)) break :why "address";
            if (!std.mem.eql(u8, x.name, try shown(a, std.mem.trim(u8, name, " \t")))) break :why "name";
        }
        const text = &got.parts[1];
        const data = &got.parts[2];
        if (text.fields.len > 2 or data.fields.len != 3) break :why "fields of a part";
        if (!std.mem.eql(u8, try crlf(a, try text.textBody(a)), try crlf(a, content))) break :why "text";
        if (!std.mem.eql(u8, (try data.decoded(a)).bytes, content)) break :why "data";
        // `fileName` decodes encoded words wherever they stand.
        if (std.mem.indexOf(u8, file, "=?") == null and !std.mem.eql(u8, (try data.fileName(a)) orelse "?", try shown(a, file))) break :why "file name";
        if (!std.mem.eql(u8, data.content_type.get(key) orelse "?", try shown(a, value))) break :why "parameter";
        return true;
    };
    std.debug.print("{s}\n", .{why});
    dump("subject", subject);
    dump("name", name);
    dump("extra", extra);
    dump("file", file);
    dump("value", value);
    dump("message", m);
    return false;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "cost")) return cost(std.heap.smp_allocator, init.arena.allocator());
    if (args.len != 4) return error.Usage;
    const what = std.meta.stringToEnum(enum { signed, received, written }, args[1]) orelse return error.Usage;
    const until = milliseconds() + 1e3 * @as(f64, @floatFromInt(try std.fmt.parseInt(u32, args[2], 10)));
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    const key: dkim.PrivateKey = try .fromSeed(@splat(7));
    var keys: Keys = try .of(init.arena.allocator(), &key);
    var seed = try std.fmt.parseInt(u64, args[3], 10) << 32;
    var n: usize = 0;
    while (milliseconds() < until) : (seed += 1) {
        _ = arena.reset(.{ .retain_with_limit = 1 << 20 });
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        const ok = switch (what) {
            .signed => try signed(arena.allocator(), r, &key, &keys),
            .received => try received(arena.allocator(), r),
            .written => try written(arena.allocator(), r, &prng),
        };
        if (!ok) {
            std.debug.print("{s}: seed {d}\n", .{ args[1], seed });
            std.process.exit(1);
        }
        n += 1;
    }
    std.debug.print("{s} {s}: {d} alike\n", .{ args[1], args[3], n });
}
