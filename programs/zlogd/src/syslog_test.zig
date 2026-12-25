//! The parsers against text their author did not write: the examples in RFC 5424, RFC 3164 and
//! the kernel's /dev/kmsg document, and datagrams captured from logger(1) and glibc syslog(3)
//! (vectors/README.md).
const std = @import("std");
const zlog = @import("zlog");
const syslog = zlog.syslog;
const time = zlog.time;
const kmsg = zlog.kmsg;
const testing = std.testing;
const eqs = testing.expectEqualStrings;

fn expectField(want: ?[]const u8, got: ?[]const u8) !void {
    if (want == null or got == null) return testing.expectEqual(want == null, got == null);
    try eqs(want.?, got.?);
}

fn repeat(comptime c: *const [1]u8, comptime n: usize) *const [n]u8 {
    const all: [n]u8 = @splat(c[0]);
    return &all;
}

/// "id name=value" lines, for comparing.
fn flatten(buf: []u8, structured: []const u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var it: syslog.SdIterator = .{ .rest = structured };
    while (it.next()) |i| {
        if (i.param) |p| {
            try w.print("{s} {s}=", .{ i.id, p.name });
            var u: syslog.Unescape = .{ .rest = p.escaped };
            while (u.next()) |piece| try w.writeAll(piece);
            try w.writeByte('\n');
        } else try w.print("{s}\n", .{i.id});
    }
    return w.buffered();
}

test "RFC 5424 §6.5 example 1" {
    const m = syslog.parse("<34>1 2003-10-11T22:14:15.003Z mymachine.example.com su - ID47 - \xef\xbb\xbf'su root' failed for lonvick on /dev/pts/8");
    try testing.expectEqual(.rfc5424, m.form);
    try testing.expectEqual(syslog.Priority{ .facility = .auth, .severity = .crit }, m.priority);
    try expectField("2003-10-11T22:14:15.003Z", m.timestamp);
    try expectField("mymachine.example.com", m.hostname);
    try expectField("su", m.tag);
    try expectField(null, m.procid);
    try expectField("ID47", m.msgid);
    try eqs("", m.structured);
    try eqs("'su root' failed for lonvick on /dev/pts/8", m.text);
}

test "RFC 5424 §6.5 example 2" {
    const m = syslog.parse("<165>1 2003-08-24T05:14:15.000003-07:00 192.0.2.1 myproc 8710 - - %% It's time to make the do-nuts.");
    try testing.expectEqual(syslog.Priority{ .facility = .local4, .severity = .notice }, m.priority);
    try expectField("192.0.2.1", m.hostname);
    try expectField("myproc", m.tag);
    try expectField("8710", m.procid);
    try expectField(null, m.msgid);
    try eqs("%% It's time to make the do-nuts.", m.text);
}

test "RFC 5424 §6.5 examples 3 and 4: structured data, with and without a message" {
    const sd = "[exampleSDID@32473 iut=\"3\" eventSource=\"Application\" eventID=\"1011\"]";
    var buf: [512]u8 = undefined;
    const three = syslog.parse("<165>1 2003-10-11T22:14:15.003Z mymachine.example.com evntslog - ID47 " ++ sd ++ " \xef\xbb\xbfAn application event log entry...");
    try eqs("An application event log entry...", three.text);
    try eqs("exampleSDID@32473\nexampleSDID@32473 iut=3\nexampleSDID@32473 eventSource=Application\nexampleSDID@32473 eventID=1011\n", try flatten(&buf, three.structured));
    const four = syslog.parse("<165>1 2003-10-11T22:14:15.003Z mymachine.example.com evntslog - ID47 " ++ sd ++ "[examplePriority@32473 class=\"high\"]");
    try testing.expectEqual(.rfc5424, four.form);
    try eqs("", four.text);
    try eqs("exampleSDID@32473\nexampleSDID@32473 iut=3\nexampleSDID@32473 eventSource=Application\nexampleSDID@32473 eventID=1011\nexamplePriority@32473\nexamplePriority@32473 class=high\n", try flatten(&buf, four.structured));
}

test "RFC 5424 §6.3.5: a space between elements ends the data; a space after '[' is invalid" {
    var buf: [512]u8 = undefined;
    const three = syslog.parse("<165>1 - - - - - [exampleSDID@32473 iut=\"3\" eventSource=\"Application\" eventID=\"1011\"] [examplePriority@32473 class=\"high\"]");
    try eqs("exampleSDID@32473\nexampleSDID@32473 iut=3\nexampleSDID@32473 eventSource=Application\nexampleSDID@32473 eventID=1011\n", try flatten(&buf, three.structured));
    try eqs("[examplePriority@32473 class=\"high\"]", three.text);
    const raw = "1 - - - - - [ exampleSDID@32473 iut=\"3\" eventSource=\"Application\" eventID=\"1011\"][examplePriority@32473 class=\"high\"]";
    const four = syslog.parse("<165>" ++ raw);
    try testing.expectEqual(.bsd, four.form);
    try eqs(raw, four.text);
}

test "RFC 5424 §6.3.3: escapes, and a backslash that escapes nothing stays" {
    var buf: [512]u8 = undefined;
    const m = syslog.parse("<13>1 - - - - - [x a=\"\\\"\\\\\\]\" b=\"c:\\dir\\\\\" c=\"\"] t");
    try eqs("x\nx a=\"\\]\nx b=c:\\dir\\\nx c=\n", try flatten(&buf, m.structured));
    try eqs("t", m.text);
}

test "RFC 5424 grammar: messages that break it are kept whole" {
    for ([_][]const u8{
        "1 2003-08-24T05:14:15.000000003-07:00 h a p m - text", // §6.2.3.1 example 5
        "1 2003-13-24T05:14:15Z h a p m - text", // month 13
        "1 yesterday h a p m - text",
        "1 - - - - -", // no STRUCTURED-DATA
        "1 -  a p m - text", // empty HOSTNAME
        "1 - h a p " ++ repeat("m", 33) ++ " - text",
        "1 - h " ++ repeat("a", 49) ++ " p m - text",
        "1 - h a p m [x a=\"b]\"] text", // ']' MUST be escaped
        "1 - h a p m [x a=\"b\" text",
        "1 - h a p m [x a=b] text",
        "1 - h a p m [x" ++ repeat("y", 32) ++ "] text",
        "1 - h a p m [x]text",
        "1 - h\x01 a p m - text",
        "2 - h a p m - text",
    }) |raw| {
        var b: [256]u8 = undefined;
        const m = syslog.parse(try std.fmt.bufPrint(&b, "<14>{s}", .{raw}));
        try testing.expectEqual(.bsd, m.form);
        try testing.expectEqual(.info, m.priority.severity);
        try eqs(raw, m.text);
    }
}

test "RFC 5424 §6.2.3.1 timestamps" {
    const one = try time.parse5424("1985-04-12T23:20:50.52Z");
    try testing.expectEqual(one, try time.parse5424("1985-04-12T19:20:50.52-04:00"));
    // 482196050 is `date -u -d 1985-04-12T23:20:50Z +%s` (GNU coreutils).
    try testing.expectEqual(482196050_520_000_000, one);
    try testing.expectEqual(1065910455_003_000_000, try time.parse5424("2003-10-11T22:14:15.003Z"));
    try testing.expectEqual(1061727255_000_003_000, try time.parse5424("2003-08-24T05:14:15.000003-07:00"));
    for ([_][]const u8{
        "2003-08-24T05:14:15.000000003-07:00", "2003-08-24t05:14:15Z", "2003-08-24T05:14:15z",  "2003-08-24T05:14:60Z",
        "2003-02-29T00:00:00Z",                "2003-13-01T00:00:00Z", "2003-08-24T24:00:00Z",  "2003-08-24T05:14:15.Z",
        "2003-08-24T05:14:15",                 "9999-01-01T00:00:00Z", "2003-08-24T05:14:15Z ", "",
    }) |bad| try testing.expectError(error.InvalidTime, time.parse5424(bad));
}

test "times agree with CPython's datetime" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("times.txt"), '\n');
    var n: usize = 0;
    var buf: [30]u8 = undefined;
    while (lines.next()) |l| : (n += 1) {
        const sp = std.mem.findScalar(u8, l, ' ').?;
        const ns = try std.fmt.parseInt(i64, l[0..sp], 10);
        try eqs(l[sp + 1 ..], time.format(&buf, ns, .micros));
        try testing.expectEqual(ns, try time.parse5424(l[sp + 1 ..]));
    }
    try testing.expectEqual(511, n);
    // The ends of the range format without a crash.
    try eqs("1677-09-21T00:12:43.145224192Z", time.format(&buf, std.math.minInt(i64), .nanos));
    try eqs("2262-04-11T23:47:16.854775807Z", time.format(&buf, std.math.maxInt(i64), .nanos));
}

test "times people type" {
    const now: i64 = 1_000_000_000 * time.ns_per_s;
    try testing.expectEqual(now - 90 * time.ns_per_s, try time.parseUser("90s", now));
    try testing.expectEqual(now - 2 * 86400 * time.ns_per_s, try time.parseUser("2d", now));
    try testing.expectEqual(now, try time.parseUser("now", now));
    try testing.expectEqual(try time.parse5424("2024-02-29T00:00:00Z"), try time.parseUser("2024-02-29", now));
    try testing.expectEqual(try time.parse5424("2024-02-29T07:08:00Z"), try time.parseUser("2024-02-29 07:08", now));
    try testing.expectEqual(try time.parse5424("2024-02-29T07:08:09Z"), try time.parseUser("2024-02-29 07:08:09", now));
    for ([_][]const u8{ "", "s", "-1s", "+1s", "999999999d", "yesterday", "2024-02-30", "2024-02-29 7:08", "2024-02-29 07:08:09x" }) |bad|
        try testing.expectError(error.InvalidTime, time.parseUser(bad, now));
}

test "RFC 3164 §5.4 examples" {
    const one = syslog.parse("<34>Oct 11 22:14:15 mymachine su: 'su root' failed for lonvick on /dev/pts/8");
    try testing.expectEqual(syslog.Priority{ .facility = .auth, .severity = .crit }, one.priority);
    try expectField("Oct 11 22:14:15", one.timestamp);
    try expectField("mymachine", one.hostname);
    try expectField("su", one.tag);
    try eqs("'su root' failed for lonvick on /dev/pts/8", one.text);

    const two = syslog.parse("Use the BFG!");
    try testing.expectEqual(false, two.has_priority);
    try testing.expectEqual(13, @as(u32, @backingInt(two.priority.facility)) * 8 + @backingInt(two.priority.severity));
    try eqs("Use the BFG!", two.text);
    const relayed = syslog.parse("<13>Feb  5 17:32:18 10.0.0.99 Use the BFG!");
    try expectField("Feb  5 17:32:18", relayed.timestamp);
    try expectField("10.0.0.99", relayed.hostname);
    try expectField(null, relayed.tag);
    try eqs("Use the BFG!", relayed.text);

    // "The HOSTNAME field would be construed to be CST": here, where local senders send no
    // hostname, a word followed by no tag is left in the text instead.
    const three = syslog.parse("<165>Aug 24 05:34:00 CST 1987 mymachine myproc[10]: %% It's time to make the do-nuts.  %%");
    try testing.expectEqual(syslog.Priority{ .facility = .local4, .severity = .notice }, three.priority);
    try expectField("Aug 24 05:34:00", three.timestamp);
    try expectField(null, three.hostname);
    try eqs("CST 1987 mymachine myproc[10]: %% It's time to make the do-nuts.  %%", three.text);

    const four = syslog.parse("<0>1990 Oct 22 10:52:01 TZ-6 scapegoat.dmz.example.org 10.1.2.3 sched[0]: That's All Folks!");
    try testing.expectEqual(syslog.Priority{ .facility = .kern, .severity = .emerg }, four.priority);
    try expectField(null, four.timestamp);
    try eqs("1990 Oct 22 10:52:01 TZ-6 scapegoat.dmz.example.org 10.1.2.3 sched[0]: That's All Folks!", four.text);
    const relayed4 = syslog.parse("<0>Oct 22 10:52:12 scapegoat 1990 Oct 22 10:52:01 TZ-6 scapegoat.dmz.example.org 10.1.2.3 sched[0]: That's All Folks!");
    try expectField("Oct 22 10:52:12", relayed4.timestamp);
}

test "a tag of 64 bytes and a pid of 32 are the longest" {
    const pid = repeat("p", 32);
    try expectField(pid, syslog.parse("<13>" ++ repeat("t", 64) ++ "[" ++ pid ++ "]: x").procid);
    try expectField(null, syslog.parse("<13>t[" ++ pid ++ "p]: x").tag);
    try expectField(null, syslog.parse("<13>" ++ repeat("t", 65) ++ ": x").tag);
}

test "priorities: RFC 5424 §6.2.1" {
    try testing.expectEqual(syslog.Priority{ .facility = .kern, .severity = .emerg }, syslog.parsePriority("<0>").?.priority);
    try testing.expectEqual(syslog.Priority{ .facility = .local4, .severity = .notice }, syslog.parsePriority("<165>").?.priority);
    try testing.expectEqual(syslog.Priority{ .facility = .local7, .severity = .debug }, syslog.parsePriority("<191>").?.priority);
    for ([_][]const u8{ "<192>", "<999>", "<00>", "<013>", "<>", "<1", "<-1>", "<1a>", "<0000>", "1>", "", "< 1>" }) |bad|
        try testing.expectEqual(null, syslog.parsePriority(bad));
}

test "datagrams captured from util-linux logger" {
    const def = syslog.parse(@embedFile("logger-default.bin"));
    try expectField(null, def.hostname);
    try expectField("uuuuuuu", def.tag);
    try eqs("hello from logger", def.text);

    const id = syslog.parse(@embedFile("logger-tag-id.bin"));
    try testing.expectEqual(syslog.Priority{ .facility = .auth, .severity = .err }, id.priority);
    try expectField("myapp", id.tag);
    try expectField("4321", id.procid);
    try eqs("failed login for bob", id.text);

    const old = syslog.parse(@embedFile("logger-3164.bin"));
    try testing.expectEqual(syslog.Priority{ .facility = .local3, .severity = .warning }, old.priority);
    try testing.expect(old.hostname != null);
    try expectField("myapp", old.tag);
    try eqs("old style", old.text);

    var buf: [512]u8 = undefined;
    const new = syslog.parse(@embedFile("logger-5424.bin"));
    try testing.expectEqual(.rfc5424, new.form);
    try testing.expectEqual(syslog.Priority{ .facility = .mail, .severity = .info }, new.priority);
    try expectField("ID47", new.msgid);
    try testing.expect(std.mem.startsWith(u8, try flatten(&buf, new.structured), "timeQuality\ntimeQuality tzKnown=1\n"));
    try eqs("new style", new.text);

    const bare = syslog.parse(@embedFile("logger-5424-notime.bin"));
    try expectField(null, bare.timestamp);
    try expectField(null, bare.hostname);
    try expectField("myapp", bare.tag);
    try eqs("bare", bare.text);

    // Written on the command line as say="a \"b\" \\ \]".
    const sd = syslog.parse(@embedFile("logger-5424-sd.bin"));
    try testing.expect(std.mem.endsWith(u8, try flatten(&buf, sd.structured), "zoo@32473\nzoo@32473 tiger=hungry\nzoo@32473 say=a \"b\" \\ ]\nmanager@32473\nmanager@32473 onMeeting=yes\n"));
    try eqs("structured", sd.text);
}

test "an address after the timestamp is the sender's host" {
    const lead = "<13>Oct 11 22:14:15 ";
    inline for (.{ "10.0.0.99", "fe80::1", "::", "1:2:3:4:5:6:7:8", "::2:3:4:5:6:7:8", "::ffff:1.2.3.4", "::ffff:1", "64:ff9b::1.2.3.4", "1:2:3:4:5:6:1.2.3.4", "1::" }) |good|
        try expectField(good, syslog.parse(lead ++ good ++ " text").hostname);
    inline for (.{ "10.0.0.999", "1:2:3:4:5:6:7:8:9", "::1:2:3:4:5:6:7:8", "1::2::3", "host", ":", "1:", "1.2.3", "1.2.3.04", "1.2.3.4::", "1:2:3:4:5:6:7:1.2.3.4", "fe80::1%lo", "12345::" }) |bad|
        try expectField(null, syslog.parse(lead ++ bad ++ " text").hostname);
}

test "the NUL and newlines a message ends with are not part of it" {
    // glibc sends the NUL when its socket is a stream (misc/syslog.c).
    const m = syslog.parse("<13>Oct 11 22:14:15 su: one\ntwo\n\x00");
    try eqs("one\ntwo", m.text);
    try eqs("\x00x", syslog.parse("\x00x\n\n").text);
}

test "datagrams captured from glibc syslog(3)" {
    const pid = syslog.parse(@embedFile("glibc-pid.bin"));
    try testing.expectEqual(syslog.Priority{ .facility = .daemon, .severity = .err }, pid.priority);
    try expectField("glibc-test", pid.tag);
    try testing.expect((try std.fmt.parseInt(u32, pid.procid.?, 10)) > 0);
    try eqs("plain error", pid.text);

    const nl = syslog.parse(@embedFile("glibc-newline.bin"));
    try eqs("two\nlines <0>Jan  1 00:00:00 root: forged", nl.text);

    const nopid = syslog.parse(@embedFile("glibc-nopid.bin"));
    try expectField("no-pid", nopid.tag);
    try expectField(null, nopid.procid);
    try eqs("tag: looks like a tag", nopid.text);
}

test "/dev/kmsg: the example in Documentation/ABI/testing/dev-kmsg" {
    const r = kmsg.parse("7,160,424069,-;pci_root PNP0A03:00: host bridge window [io  0x0000-0x0cf7] (ignored)\n SUBSYSTEM=acpi\n DEVICE=+acpi:PNP0A03:00\n").?;
    try testing.expectEqual(syslog.Priority{ .facility = .kern, .severity = .debug }, r.priority);
    try testing.expectEqual(160, r.seq);
    try testing.expectEqual(424069, r.monotonic_us);
    try eqs("pci_root PNP0A03:00: host bridge window [io  0x0000-0x0cf7] (ignored)", r.text);
    var it = r.dictIterator();
    const a = it.next().?;
    try eqs("SUBSYSTEM", a.key);
    try eqs("acpi", a.value);
    const b = it.next().?;
    try eqs("DEVICE", b.key);
    try eqs("+acpi:PNP0A03:00", b.value);
    try testing.expectEqual(null, it.next());
    try eqs("NET: Registered protocol family 10", kmsg.parse("6,339,5140900,-;NET: Registered protocol family 10\n").?.text);
    const u = kmsg.parse("30,340,5690716,-;udevd[80]: starting version 181\n").?;
    try testing.expectEqual(syslog.Priority{ .facility = .daemon, .severity = .info }, u.priority);
    // "Future extensions might add more comma separated values before the terminating ';'."
    try eqs("x", kmsg.parse("6,1,2,-,caller=T1;x\n").?.text);
    // "all non-printable characters and '\' itself are escaped by \x00 C-style hex encoding"
    var out: [64]u8 = undefined;
    try eqs("a\nb\\c\\x4", kmsg.unescape("a\\x0ab\\x5cc\\x4", &out));
    for ([_][]const u8{ "", ";", "6;x", "6,1;x", "6,1,2;x", "a,1,2,-;x", "6,,2,-;x", "6,99999999999999999999,2,-;x", "6,1,2,-" }) |bad|
        try testing.expectEqual(null, kmsg.parse(bad));
}

fn check(s: []const u8) !void {
    const m = syslog.parse(s);
    // Every slice lies inside the datagram.
    const lo = @intFromPtr(s.ptr);
    for ([_]?[]const u8{ m.timestamp, m.hostname, m.tag, m.procid, m.msgid, m.text }) |f| if (f) |v| if (v.len > 0) {
        try testing.expect(@intFromPtr(v.ptr) >= lo and @intFromPtr(v.ptr) + v.len <= lo + s.len);
    };
    var it: syslog.SdIterator = .{ .rest = m.structured };
    var n: usize = 0;
    while (it.next()) |i| : (n += 1) {
        try testing.expect(n <= s.len and i.id.len > 0 and i.id.len <= 32);
        if (i.param) |p| {
            var u: syslog.Unescape = .{ .rest = p.escaped };
            var len: usize = 0;
            while (u.next()) |piece| {
                try testing.expect(piece.len > 0);
                len += piece.len;
            }
            try testing.expect(len <= p.escaped.len);
        }
    }
    if (kmsg.parse(s)) |r| {
        var out: [4096]u8 = undefined;
        _ = kmsg.unescape(r.text, &out);
        var d = r.dictIterator();
        while (d.next()) |e| std.mem.doNotOptimizeAway(e);
    }
}

fn fuzzOne(_: void, smith: *testing.Smith) !void {
    var buf: [4096]u8 = undefined;
    try check(buf[0..smith.slice(&buf)]);
}

test "fuzz: message parsers" {
    const seeds = [_][]const u8{
        "<165>1 2003-10-11T22:14:15.003Z mymachine.example.com evntslog - ID47 [exampleSDID@32473 iut=\"3\" eventSource=\"App\\\"\\\\\\]\" eventID=\"1011\"][b x=\"\"] \xef\xbb\xbfAn application",
        "<34>Oct 11 22:14:15 mymachine su[12]: 'su root' failed for lonvick on /dev/pts/8",
        "7,160,424069,-;pci_root PNP0A03:00: \\x0a window\n SUBSYSTEM=acpi\n DEVICE=+acpi:PNP0A03:00\n",
        "<13>1 - - - - - - ",
    };
    try testing.fuzz({}, fuzzOne, .{ .corpus = &seeds });
    var prng = std.Random.DefaultPrng.init(17);
    const rng = prng.random();
    const alphabet = "<>[]\"\\= -:;,01:9T.Z\n\x00\xefx+";
    var buf: [512]u8 = undefined;
    for (0..400_000) |i| {
        const seed = seeds[i % seeds.len];
        @memcpy(buf[0..seed.len], seed);
        for (0..rng.intRangeAtMost(usize, 1, 6)) |_|
            buf[rng.uintLessThan(usize, seed.len)] = if (rng.boolean()) alphabet[rng.uintLessThan(usize, alphabet.len)] else rng.int(u8);
        const from = if (rng.uintLessThan(u8, 8) == 0) rng.uintLessThan(usize, seed.len) else 0;
        const to = if (rng.boolean()) seed.len else rng.intRangeAtMost(usize, from, seed.len);
        try check(buf[from..to]);
    }
}
