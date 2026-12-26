const std = @import("std");
const mdns = @import("zig_mdns");
const testing = std.testing;
const name = mdns.name;
const Address = mdns.Address;
const Engine = mdns.Engine;
const Message = mdns.Message;
const Type = mdns.Type;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

fn printed(buf: []u8, n: []const u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try name.print(&w, n);
    return w.buffered();
}

// ---- names, attributes, addresses ----

test "RFC 6763: names with spaces, dots and backslashes" {
    var buf: [1024]u8 = undefined;
    // Section 7.1, the zone file example.
    const page = try name.parse("A\\032web\\032page._http._tcp.local.");
    try testing.expectEqualStrings("\x0aA web page\x05_http\x04_tcp\x05local\x00", page.wireFormat());
    // Section 4.3: "." becomes "\." and "\" becomes "\\".
    const t = try mdns.ServiceType.parse("_ipp._tcp");
    const odd = try t.instance("Dr. Pepper\\7");
    try testing.expectEqualStrings("Dr\\. Pepper\\\\7._ipp._tcp.local", try printed(&buf, odd.wireFormat()));
    try expect(name.eql((try name.parse(try printed(&buf, odd.wireFormat()))).wireFormat(), odd.wireFormat()));
}

test "names: limits and bad escapes" {
    const label: [63]u8 = @splat('a');
    try expectEqual(@as(u8, 65), (try name.parse(&label)).len);
    try testing.expectError(error.LabelTooLong, name.parse(label ++ "a"));
    const most = label ++ "." ++ label ++ "." ++ label ++ "." ++ @as([61]u8, @splat('b'));
    try expectEqual(@as(u8, 255), (try name.parse(most)).len);
    try testing.expectError(error.NameTooLong, name.parse(most ++ "b"));
    try testing.expectError(error.NameTooLong, name.parse(most ++ ".b"));
    try testing.expectError(error.NameTooLong, name.join(&.{ &label, &label, &label, &label }, name.local));
    for ([_][]const u8{ "\\", "a\\25", "\\999", "\\1x3" }) |bad| try testing.expectError(error.BadEscape, name.parse(bad));
    for ([_][]const u8{ "", "..", "a..b", ".a" }) |bad| try testing.expectError(error.EmptyLabel, name.parse(bad));
    try expectEqual(@as(u8, 1), (try name.parse(".")).len);
}

test "names cannot drive a terminal" {
    var buf: [1024]u8 = undefined;
    const n = try name.join(&.{"\x1b[2J\x07\r\n\x7f\xc2\x9bü\xff\xe2\x80\xae\xf0\x9f\x96\xa8"}, name.local);
    try testing.expectEqualStrings("\\027[2J\\007\\013\\010\\127\\194\\155ü\\255\\226\\128\\174🖨.local", try printed(&buf, n.wireFormat()));
}

test "RFC 6763 section 7 and RFC 6335 section 5.1: service names" {
    for ([_][]const u8{ "_http._tcp", "_a._udp", "_abcdefghijklmno._tcp", "_x-1._TCP" }) |good| _ = try mdns.ServiceType.parse(good);
    for ([_][]const u8{ "http._tcp", "_http", "_http._sctp", "_http._tcp.local", "_._tcp", "_abcdefghijklmnop._tcp", "_-a._tcp", "_a-._tcp", "_a--b._tcp", "_123._tcp", "_a b._tcp" }) |bad|
        try testing.expectError(error.BadServiceType, mdns.ServiceType.parse(bad));
}

test "RFC 6763 section 6: attributes" {
    // The example of section 6.6.
    const example = "\x09key=value\x08paper=A4\x07passreq";
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(example, try mdns.txt.build(&buf, &.{ "key=value", "paper=A4", "passreq" }));
    try testing.expectEqualStrings("A4", mdns.txt.get(example, "PAPER").?.value.?);
    try expectEqual(@as(?[]const u8, null), mdns.txt.get(example, "passreq").?.value);
    try expect(mdns.txt.get(example, "absent") == null);
    // Section 6.4: no key, a repeated key, an empty value, "=" in the value.
    const odd = "\x02=x\x03a=1\x00\x03A=2\x02b=\x05c=d=e";
    try testing.expectEqualStrings("1", mdns.txt.get(odd, "a").?.value.?);
    try testing.expectEqualStrings("", mdns.txt.get(odd, "b").?.value.?);
    try testing.expectEqualStrings("d=e", mdns.txt.get(odd, "c").?.value.?);
    var it = mdns.txt.pairs(odd);
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    try expectEqual(@as(usize, 4), n);
    // Section 6.1: never empty.
    try testing.expectEqualStrings("\x00", try mdns.txt.build(&buf, &.{}));
    try testing.expectError(error.BadKey, mdns.txt.build(&buf, &.{"=x"}));
    try testing.expectError(error.BadKey, mdns.txt.build(&buf, &.{"k\x01=x"}));
    try testing.expectError(error.DuplicateKey, mdns.txt.build(&buf, &.{ "k=1", "K=2" }));
    try testing.expectError(error.StringTooLong, mdns.txt.build(&buf, &.{&@as([256]u8, @splat('a'))}));
    try testing.expectError(error.NoSpaceLeft, mdns.txt.build(buf[0..3], &.{"abc"}));
    // One that lies about its length.
    var bad = mdns.txt.pairs("\x03a=1\x09b=2");
    try testing.expectEqualStrings("a", bad.next().?.key);
    try expect(bad.next() == null);
    try expect(!mdns.txt.valid("\x03a=1\x09b=2") and !mdns.txt.valid("") and mdns.txt.valid(odd));
}

test "RFC 5952: IPv6 addresses as text" {
    var buf: [64]u8 = undefined;
    const cases = [_]struct { [16]u8, []const u8 }{
        .{ "\x20\x01\x0d\xb8\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x01".*, "2001:db8::2:1" },
        // Section 4.2.2: a single zero group is not shortened. Section 4.2.3: the first of equal runs is.
        .{ "\x20\x01\x0d\xb8\x00\x00\x00\x01\x00\x01\x00\x01\x00\x01\x00\x01".*, "2001:db8:0:1:1:1:1:1" },
        .{ "\x20\x01\x0d\xb8\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x01".*, "2001:db8::1:0:0:1" },
        .{ "\x20\x01\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x01".*, "2001:0:0:1::1" },
        .{ @splat(0), "::" },
        .{ "\xfe\x80\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00".*, "fe80::" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[1], try std.fmt.bufPrint(&buf, "{f}", .{Address{ .ip6 = c[0] }}));
}

test "RFC 6762 section 9: a new name after a conflict" {
    var l = try name.Label.from("Bob's Music");
    for ([_][]const u8{ "Bob's Music (2)", "Bob's Music (3)" }) |want| {
        Engine.nextLabel(&l, .instance);
        try testing.expectEqualStrings(want, l.slice());
    }
    const cases = [_]struct { []const u8, Engine.Style, []const u8 }{
        .{ "host", .host, "host-2" },                         .{ "host-2", .host, "host-3" },
        .{ "host-9", .host, "host-10" },                      .{ "host-1", .host, "host-1-2" },
        .{ "host-02", .host, "host-02-2" },                   .{ "-2", .host, "-2-2" },
        .{ " (2)", .instance, " (2) (2)" },                   .{ "a (99999999)", .instance, "a (100000000)" },
        .{ "a (100000000)", .instance, "a (100000000) (2)" },
        .{ "é€€€€€€€€€€€€€€€€€€€€", .instance, "é€€€€€€€€€€€€€€€€€€€ (2)" },
    };
    for (cases) |c| {
        l = try .from(c[0]);
        Engine.nextLabel(&l, c[1]);
        try testing.expectEqualStrings(c[2], l.slice());
    }
}

// ---- messages ----

fn hex(buf: []u8, text: []const u8) ![]u8 {
    return std.fmt.hexToBytes(buf, if (std.mem.eql(u8, text, "-")) "" else text);
}

test "messages of Avahi and python-zeroconf read as dnspython reads them" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("messages.txt"), '\n');
    var bytes: [9000]u8 = undefined;
    var a: [1500]u8 = undefined;
    var b: [9000]u8 = undefined;
    var out: [9000]u8 = undefined;
    var messages: usize = 0;
    while (lines.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        try testing.expectEqualStrings("m", f.next().?);
        const label = f.next().?;
        const m = try Message.parse(try hex(&bytes, f.next().?));
        messages += 1;
        var questions = m.questions();
        var records = m.records();
        var s: mdns.message.Scratch = .{};
        var w: mdns.message.Writer = .init(&out);
        while (lines.peek()) |next| {
            var g = std.mem.tokenizeScalar(u8, next, ' ');
            const kind = g.next().?;
            if (kind[0] == 'm') break;
            _ = lines.next();
            if (kind[0] == 'q') {
                const q = questions.next().?;
                try testing.expectEqualSlices(u8, try hex(&a, g.next().?), q.name.wireFormat());
                try expectEqual(try std.fmt.parseInt(u16, g.next().?, 10), @backingInt(q.type));
                try expectEqual(try std.fmt.parseInt(u16, g.next().?, 10), q.class | if (q.unicast) @as(u16, 0x8000) else 0);
                try w.question(q.name.wireFormat(), q.type, q.unicast);
                continue;
            }
            const i = records.next(&s).?;
            try expectEqual(try std.fmt.parseInt(u2, g.next().?, 10), @backingInt(i.section));
            try testing.expectEqualSlices(u8, try hex(&a, g.next().?), i.record.name);
            try expectEqual(try std.fmt.parseInt(u16, g.next().?, 10), @backingInt(i.record.type));
            try expectEqual(try std.fmt.parseInt(u16, g.next().?, 10), i.record.class | if (i.record.flush) @as(u16, 0x8000) else 0);
            try expectEqual(try std.fmt.parseInt(u32, g.next().?, 10), i.record.ttl);
            try testing.expectEqualSlices(u8, try hex(&b, g.next().?), i.record.rdata);
            try w.record(i.section, i.record);
        }
        try expect(questions.next() == null and records.next(&s) == null);
        // Avahi compresses all that can be, so what it wrote is what we write from its records.
        // Not the flags: it leaves out the AA bit that section 18.4 asks for.
        if (std.mem.eql(u8, label, "avahi")) {
            const flags = m.header.flags;
            const again = w.finish(.{ .id = m.header.id, .response = flags.qr, .truncated = flags.tc });
            try testing.expectEqualSlices(u8, m.bytes[4..], again[4..]);
        }
    }
    try expect(messages > 20);
}

test "damaged messages are refused as a whole" {
    const head = "\x00\x00\x84\x00\x00\x00\x00\x01\x00\x00\x00\x00";
    const cases = [_][]const u8{
        "", head[0..11],
        head, // a record short
        head ++ "\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x01\x00\x00", // the name points to itself
        head ++ "\xc0\x0e\x00\x01\x00\x01\x00\x00\x00\x01\x00\x00", // or forwards
        head ++ "\x01a\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x01\x00\x00", // or to its own start
        head ++ "\x40a\x00\x01\x00\x01\x00\x00\x00\x01\x00\x00", // a reserved kind of label
        head ++ "\x00\x00\x01\x00\x01\x00\x00\x00\x01\x00\x05\x01\x02\x03\x04", // data one byte short
    };
    for (cases) |c| try testing.expectError(error.Malformed, Message.parse(c));
    const long: [mdns.message.max_message + 1]u8 = @splat(0);
    try testing.expectError(error.TooLong, Message.parse(&long));
}

test "a record with unfit data is left out, and those after it are read" {
    const end = "\x00\x00\x01\x00\x01\x00\x00\x00\x01\x00\x04\x01\x02\x03\x04";
    const cases = [_][]const u8{
        "\x00\x00\x01\x00\x01\x00\x00\x00\x01\x00\x03\x01\x02\x03", // A of three bytes
        "\x00\x00\x1c\x00\x01\x00\x00\x00\x01\x00\x04\x01\x02\x03\x04", // AAAA of four
        "\x00\x00\x0c\x00\x01\x00\x00\x00\x01\x00\x02\x03a", // PTR that runs into the next record
        "\x00\x00\x0c\x00\x01\x00\x00\x00\x01\x00\x02\x00\x00", // PTR with a byte behind it
        "\x00\x00\x21\x00\x01\x00\x00\x00\x01\x00\x05\x00\x00\x00\x00\x00", // SRV without a target
    };
    for (cases) |c| {
        var buf: [128]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&buf, "\x00\x00\x84\x00\x00\x00\x00\x02\x00\x00\x00\x00{s}{s}", .{ c, end });
        const m = try Message.parse(bytes);
        var it = m.records();
        var s: mdns.message.Scratch = .{};
        try testing.expectEqualStrings("\x01\x02\x03\x04", it.next(&s).?.record.rdata);
        try expect(it.next(&s) == null);
    }
}

test "NSEC data: the restricted form of RFC 6762 section 6.1" {
    const has = mdns.message.nsecHas;
    const both = "\x01h\x00\x00\x04\x40\x00\x00\x08";
    try expectEqual(@as(?bool, true), has(both, .A));
    try expectEqual(@as(?bool, true), has(both, .AAAA));
    try expectEqual(@as(?bool, false), has(both, .TXT));
    try expectEqual(@as(?bool, false), has(both, .SRV));
    // The example of RFC 4034 section 4.3 has a second block, for TYPE1234.
    const rfc4034 = "\x04host\x07example\x03com\x00\x00\x06\x40\x01\x00\x00\x00\x03\x04\x1b" ++ @as([26]u8, @splat(0)) ++ "\x20";
    try expectEqual(@as(?bool, null), has(rfc4034, .A));
    try expectEqual(@as(?bool, true), has(rfc4034[0 .. 18 + 8], .MX));
    for ([_][]const u8{ "", "\x00", "\x00\x00\x00", "\x00\x00\x21\x40", "\x00\x01\x01\x40", "\x00\x00\x02\x40" }) |bad| try expectEqual(@as(?bool, null), has(bad, .A));
}

test "a writer that is full leaves the message as it was" {
    var buf: [60]u8 = undefined;
    var w: mdns.message.Writer = .init(&buf);
    const n = try name.parse("a.local");
    try w.question(n.wireFormat(), .A, false);
    const before = w.len;
    try testing.expectError(error.Full, w.record(.answer, .{ .name = n.wireFormat(), .type = .TXT, .ttl = 1, .rdata = &@as([40]u8, @splat(7)) }));
    try expectEqual(before, w.len);
    try w.record(.answer, .{ .name = n.wireFormat(), .type = .A, .ttl = 1, .rdata = "\x01\x02\x03\x04" });
    const m = try Message.parse(w.finish(.{}));
    try expectEqual(@as(u16, 1), m.header.an_count);
}

// ---- a simulated link ----

const Sent = struct { at: i64, from: usize, to: ?Address, port: u16, bytes: []const u8 };

const World = struct {
    arena: std.heap.ArenaAllocator,
    prng: std.Random.DefaultPrng,
    now: i64 = 1_000_000,
    nodes: [4]?*Engine = @splat(null),
    log: std.ArrayList(Sent) = .empty,
    /// Packets from this node are lost.
    deaf: ?usize = null,

    fn init(seed: u64) !*World {
        const w = try testing.allocator.create(World);
        w.* = .{ .arena = .init(testing.allocator), .prng = .init(seed) };
        return w;
    }

    fn deinit(w: *World) void {
        for (w.nodes) |n| if (n) |e| {
            e.deinit();
            testing.allocator.destroy(e);
        };
        w.arena.deinit();
        testing.allocator.destroy(w);
    }

    fn address(i: usize) Address {
        return .{ .ip4 = .{ 192, 0, 2, @intCast(10 + i) } };
    }

    fn node(w: *World, i: usize, host: ?[]const u8, options: mdns.Options) !*Engine {
        const e = try testing.allocator.create(Engine);
        errdefer testing.allocator.destroy(e);
        e.* = try .init(testing.allocator, w.prng.random(), options);
        errdefer e.deinit();
        try e.setHost(w.now, host, &.{.{ .address = address(i), .prefix = 24 }});
        w.nodes[i] = e;
        return e;
    }

    fn deliver(w: *World, from: usize, to: ?Address, to_port: u16, bytes: []const u8) !void {
        try w.log.append(w.arena.allocator(), .{ .at = w.now, .from = from, .to = to, .port = to_port, .bytes = try w.arena.allocator().dupe(u8, bytes) });
        if (w.deaf == from) return;
        for (w.nodes, 0..) |n, i| if (n) |e| {
            if (to) |t| if (!t.eql(address(i))) continue;
            e.receive(w.now, .{ .source = address(from), .source_port = 5353, .multicast = to == null, .hops = 255, .bytes = bytes });
        };
    }

    /// Let time pass; every engine is asked exactly when it wants to be.
    fn run(w: *World, milliseconds: i64) !void {
        const end = w.now + milliseconds;
        var buf: [9000]u8 = undefined;
        while (true) {
            for (w.nodes, 0..) |n, i| if (n) |e| {
                var count: usize = 0;
                while (e.poll(w.now, &buf)) |o| : (count += 1) {
                    try expect(count < 1000);
                    try w.deliver(i, if (o.to) |t| t.address else null, if (o.to) |t| t.port else 5353, o.bytes);
                }
            };
            var next = end;
            for (w.nodes) |n| if (n) |e| if (e.nextWake()) |t| {
                next = @min(next, t);
            };
            if (next <= w.now and w.now < end) {
                // Something that arrived just now wants an answer at once.
                continue;
            }
            if (w.now >= end) return;
            w.now = next;
        }
    }

    const Match = struct { from: usize = 0, response: ?bool = null, type: ?Type = null, section: ?mdns.message.Section = null };

    /// Times at which messages of one kind were sent, from the start of the log.
    fn times(w: *World, m: Match) ![]i64 {
        var list: std.ArrayList(i64) = .empty;
        for (w.log.items) |s| {
            if (s.from != m.from) continue;
            const msg = try Message.parse(s.bytes);
            // Section 18.4: every response is authoritative, and no query is.
            try expectEqual(msg.header.flags.qr, msg.header.flags.aa);
            if (m.response) |r| if (msg.header.flags.qr != r) continue;
            if (m.type) |t| {
                var it = msg.records();
                var scratch: mdns.message.Scratch = .{};
                while (it.next(&scratch)) |x| {
                    if (x.record.type == t and (m.section == null or m.section == x.section)) break;
                } else continue;
            }
            try list.append(w.arena.allocator(), s.at);
        }
        return list.items;
    }

    fn forget(w: *World) void {
        w.log.clearRetainingCapacity();
    }
};

const http = mdns.ServiceType.parse("_http._tcp") catch unreachable;
const http_name = "\x05_http\x04_tcp\x05local\x00";

fn wire(comptime text: []const u8) []const u8 {
    const S = struct {
        const n = name.parse(text) catch unreachable;
    };
    return S.n.wireFormat();
}

/// A message by somebody else.
fn say(w: *World, from: usize, response: bool, questions: []const mdns.message.Question, records: []const struct { mdns.message.Section, mdns.Record }) !void {
    var buf: [9000]u8 = undefined;
    try w.deliver(from, null, 5353, try compose(&buf, response, questions, records));
}

fn compose(buf: []u8, response: bool, questions: []const mdns.message.Question, records: []const struct { mdns.message.Section, mdns.Record }) ![]u8 {
    var m: mdns.message.Writer = .init(buf);
    for (questions) |q| try m.question(q.name.wireFormat(), q.type, q.unicast);
    for (records) |r| try m.record(r[0], r[1]);
    return m.finish(.{ .response = response });
}

fn ask(comptime text: []const u8, t: Type) mdns.message.Question {
    return .{ .name = name.parse(text) catch unreachable, .type = t, .class = 1, .unicast = false };
}

fn drain(e: *Engine, now: i64) struct { added: usize, removed: usize, claimed: usize, renamed: usize } {
    var n: @TypeOf(drain(e, now)) = .{ .added = 0, .removed = 0, .claimed = 0, .renamed = 0 };
    while (e.nextEvent(now)) |x| switch (x) {
        .added => n.added += 1,
        .removed => n.removed += 1,
        .claimed => n.claimed += 1,
        .renamed => n.renamed += 1,
        .overflow => {},
    };
    return n;
}

test "RFC 6762 section 8: three probes 250 ms apart, then announcements a second apart" {
    for (0..20) |seed| {
        const w = try World.init(seed);
        defer w.deinit();
        const start = w.now;
        const e = try w.node(0, "box", .{ .announcements = 4 });
        try w.run(20_000);
        const probes = try w.times(.{ .response = false });
        try expectEqual(@as(usize, 3), probes.len);
        try expect(probes[0] - start <= 250);
        try expectEqual(@as(i64, 250), probes[1] - probes[0]);
        try expectEqual(@as(i64, 250), probes[2] - probes[1]);
        const said = try w.times(.{ .response = true });
        try expectEqual(@as(usize, 4), said.len);
        for ([_]i64{ 250, 1250, 3250, 7250 }, said) |after, t| try expectEqual(after, t - probes[2]);
        try expectEqual(@as(usize, 1), drain(e, w.now).claimed);
        // A question of type ANY that asks for unicast, with the address as authority, not marked unique.
        const m = try Message.parse(w.log.items[0].bytes);
        var q = m.questions();
        const asked = q.next().?;
        try expect(asked.type == .ANY and asked.unicast);
        var s: mdns.message.Scratch = .{};
        var it = m.records();
        const r = it.next(&s).?;
        try expect(r.section == .authority and r.record.type == .A and !r.record.flush);
    }
}

test "RFC 6762 section 8.2: of two hosts probing at once, 169.254.200.50 beats 169.254.99.200" {
    for (0..40) |seed| {
        const w = try World.init(seed);
        defer w.deinit();
        const a = try w.node(0, null, .{});
        const b = try w.node(1, null, .{});
        try a.setHost(w.now, "MyPrinter", &.{.{ .address = .{ .ip4 = .{ 169, 254, 99, 200 } }, .prefix = 16 }});
        try b.setHost(w.now, "myprinter", &.{.{ .address = .{ .ip4 = .{ 169, 254, 200, 50 } }, .prefix = 16 }});
        try w.run(10_000);
        try testing.expectEqualStrings("MyPrinter-2", a.label(.host));
        try testing.expectEqualStrings("myprinter", b.label(.host));
    }
}

test "the tiebreak compares whole sets in order" {
    // Ours are TXT, then SRV. Theirs differ in one thing at a time.
    const n = comptime wire("x._http._tcp.local");
    const srv = "\x00\x00\x00\x00\x00\x50\x03box\x05local\x00";
    const Case = struct { bool, []const mdns.Record };
    const cases = [_]Case{
        // Equal, in the other order: no conflict.
        .{ false, &.{ .{ .name = n, .type = .SRV, .ttl = 120, .rdata = srv }, .{ .name = n, .type = .TXT, .ttl = 4500, .rdata = "\x01m" } } },
        .{ true, &.{ .{ .name = n, .type = .SRV, .ttl = 120, .rdata = srv }, .{ .name = n, .type = .TXT, .ttl = 4500, .rdata = "\x01n" } } },
        .{ false, &.{ .{ .name = n, .type = .SRV, .ttl = 120, .rdata = srv }, .{ .name = n, .type = .TXT, .ttl = 4500, .rdata = "\x01l" } } },
        // Bytes are unsigned.
        .{ true, &.{ .{ .name = n, .type = .SRV, .ttl = 120, .rdata = srv }, .{ .name = n, .type = .TXT, .ttl = 4500, .rdata = "\x01\xe0" } } },
        // Theirs run out first, or last.
        .{ false, &.{.{ .name = n, .type = .TXT, .ttl = 4500, .rdata = "\x01m" }} },
        .{ true, &.{ .{ .name = n, .type = .SRV, .ttl = 120, .rdata = srv }, .{ .name = n, .type = .TXT, .ttl = 4500, .rdata = "\x01m" }, .{ .name = n, .type = .SRV, .ttl = 120, .rdata = "\x00\x01" ++ srv[2..] } } },
        // The type counts before the data.
        .{ true, &.{.{ .name = n, .type = .AAAA, .ttl = 120, .rdata = &@as([16]u8, @splat(0)) }} },
        .{ false, &.{.{ .name = n, .type = .A, .ttl = 120, .rdata = "\xff\xff\xff\xff" }} },
        // Another class does not answer the question.
        .{ false, &.{ .{ .name = n, .type = .TXT, .ttl = 4500, .rdata = "\x01m" }, .{ .name = n, .type = @fromBackingInt(@intCast(99)), .class = 3, .ttl = 120, .rdata = "\x00" } } },
        .{ true, &.{ .{ .name = n, .type = .TXT, .ttl = 4500, .rdata = "\x01m" }, .{ .name = n, .type = @fromBackingInt(@intCast(99)), .ttl = 120, .rdata = "\x00" } } },
    };
    for (cases, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const w = try World.init(1);
        defer w.deinit();
        const e = try w.node(0, "box", .{});
        try w.run(3000);
        _ = try e.offer(w.now, .{ .instance = "x", .type = http, .port = 80, .txt = "\x01m" });
        try w.run(300);
        w.forget();
        var buf: [1000]u8 = undefined;
        var m: mdns.message.Writer = .init(&buf);
        try m.question(n, .ANY, true);
        for (c[1]) |r| try m.record(.authority, r);
        const at = w.now;
        try w.deliver(1, null, 5353, m.finish(.{}));
        w.forget();
        try w.run(5000);
        const probes = try w.times(.{ .response = false });
        // The loser starts again with three probes, a second later.
        try expect(probes.len != 0);
        try expectEqual(c[0], probes[0] - at == 1000);
        if (c[0]) try expectEqual(@as(usize, 3), probes.len) else try expect(probes[0] - at <= 250);
        try testing.expectEqualStrings("x", e.label(@fromBackingInt(@intCast(1))));
    }
}

test "a name in use is found, defended at once, and the newcomer takes another" {
    for (0..20) |seed| {
        const w = try World.init(seed);
        defer w.deinit();
        const a = try w.node(0, "box", .{});
        const first = try a.offer(w.now, .{ .instance = "Files", .type = http, .port = 80 });
        try w.run(5000);
        try expectEqual(@as(usize, 2), drain(a, w.now).claimed);
        const b = try w.node(1, "BOX", .{});
        const second = try b.offer(w.now, .{ .instance = "files", .type = http, .port = 81 });
        try w.run(8000);
        try testing.expectEqualStrings("box", a.label(.host));
        try testing.expectEqualStrings("BOX-2", b.label(.host));
        try testing.expectEqualStrings("Files", a.label(first));
        try testing.expectEqualStrings("files (2)", b.label(second));
        const events = drain(b, w.now);
        try expectEqual(@as(usize, 2), events.renamed);
        try expectEqual(@as(usize, 2), events.claimed);
        try expectEqual(@as(usize, 0), drain(a, w.now).renamed);
    }
}

test "two that both hold a name when their links join: one keeps it" {
    const w = try World.init(3);
    defer w.deinit();
    w.deaf = 1;
    const a = try w.node(0, "box", .{});
    try w.run(3000);
    w.nodes[0] = null;
    const b = try w.node(1, "box", .{});
    try w.run(3000);
    try expectEqual(@as(usize, 1), drain(b, w.now).claimed);
    w.nodes[0] = a;
    w.deaf = null;
    // An address question makes both speak.
    try say(w, 2, false, &.{ask("box.local", .A)}, &.{});
    try w.run(10_000);
    const names = [_][]const u8{ a.label(.host), b.label(.host) };
    try expect(std.mem.eql(u8, names[0], "box") != std.mem.eql(u8, names[1], "box"));
}

test "what is not a conflict" {
    const w = try World.init(4);
    defer w.deinit();
    const e = try w.node(0, "box", .{});
    e.setElsewhere(&.{.{ .ip4 = .{ 198, 51, 100, 7 } }});
    const s = try e.offer(w.now, .{ .instance = "x", .type = http, .port = 80 });
    try w.run(4000);
    w.forget();
    const n = comptime wire("box.local");
    try say(w, 1, true, &.{}, &.{
        // The same data, from another host; an address of ours on another link; a goodbye.
        .{ .answer, .{ .name = n, .type = .A, .flush = true, .ttl = 120, .rdata = &.{ 192, 0, 2, 10 } } },
        .{ .answer, .{ .name = n, .type = .A, .flush = true, .ttl = 120, .rdata = &.{ 198, 51, 100, 7 } } },
        .{ .answer, .{ .name = n, .type = .A, .flush = true, .ttl = 0, .rdata = &.{ 9, 9, 9, 9 } } },
        // Our shared name with other data; another class.
        .{ .answer, .{ .name = http_name, .type = .PTR, .ttl = 4500, .rdata = n } },
        .{ .answer, .{ .name = n, .type = .A, .class = 3, .ttl = 120, .rdata = &.{ 9, 9, 9, 9 } } },
    });
    try w.run(2000);
    try expectEqual(@as(usize, 0), (try w.times(.{ .response = false })).len);
    // This one is.
    try say(w, 1, true, &.{}, &.{.{ .additional, .{ .name = n, .type = .A, .flush = true, .ttl = 120, .rdata = &.{ 9, 9, 9, 9 } } }});
    try w.run(2000);
    try expectEqual(@as(usize, 3), (try w.times(.{ .response = false })).len);
    try testing.expectEqualStrings("box", e.label(.host));
    try testing.expectEqualStrings("x", e.label(s));
}

test "fifteen conflicts in ten seconds slow it down to one attempt in five" {
    const w = try World.init(5);
    defer w.deinit();
    const e = try w.node(0, "box", .{});
    // Somebody has every name.
    var attempts: std.ArrayList(i64) = .empty;
    var seen: usize = 0;
    const start = w.now;
    while (w.now - start < 60_000) {
        try w.run(10);
        const probes = try w.times(.{ .response = false });
        if (probes.len == seen) continue;
        seen = probes.len;
        try attempts.append(w.arena.allocator(), w.now);
        const n = try name.join(&.{e.label(.host)}, name.local);
        try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = n.wireFormat(), .type = .A, .flush = true, .ttl = 120, .rdata = &.{ 9, 9, 9, 9 } } }});
    }
    try expect(attempts.items.len >= 15 + 8 and attempts.items.len <= 15 + 13);
    for (attempts.items[15..], attempts.items[14 .. attempts.items.len - 1]) |b, a| try expect(b - a >= 4980);
}

test "RFC 6762 section 5.2: queries after 1, 2, 4 seconds and so on, at most every hour" {
    const w = try World.init(6);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    const start = w.now;
    _ = try e.ask(w.now, try name.parse("_http._tcp.local"), .PTR);
    try w.run(5 * 3600_000);
    const t = try w.times(.{ .response = false });
    try expect(t[0] - start >= 20 and t[0] - start <= 120);
    var gap: i64 = 1000;
    for (t[1..], t[0 .. t.len - 1]) |b, a| {
        try expectEqual(gap, b - a);
        gap = @min(2 * gap, 3600_000);
    }
    try expect(t.len >= 15);
}

test "RFC 6762 section 5.2: a record is asked for again at 80, 85, 90 and 95 percent, then removed" {
    for ([_]bool{ true, false }) |unique| for (0..10) |seed| {
        const w = try World.init(seed);
        defer w.deinit();
        const e = try w.node(0, null, .{});
        _ = try e.ask(w.now, try name.parse("a.local"), .TXT);
        try w.run(200);
        const start = w.now;
        try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = comptime wire("a.local"), .type = .TXT, .flush = unique, .ttl = 1000, .rdata = "\x00" } }});
        try expectEqual(@as(usize, 1), drain(e, w.now).added);
        w.forget();
        try w.run(999_999);
        try expectEqual(@as(usize, 0), drain(e, w.now).removed);
        const all = try w.times(.{ .response = false });
        if (unique) {
            // Nothing else was asked: the answer was the whole answer.
            try expectEqual(@as(usize, 4), all.len);
            for ([_]i64{ 800, 850, 900, 950 }, all) |at, t| try expect(t - start >= at * 1000 and t - start <= (at + 20) * 1000);
        } else for ([_]i64{ 800, 850, 900, 950 }) |at| {
            for (all) |t| {
                if (t - start >= at * 1000 and t - start <= (at + 20) * 1000) break;
            } else return error.TestUnexpectedResult;
        }
        try w.run(1);
        try expectEqual(@as(usize, 1), drain(e, w.now).removed);
        w.forget();
        // Then it is asked for as at first.
        try w.run(5000);
        if (unique) try expectEqual(@as(usize, 3), (try w.times(.{ .response = false })).len);
    };
}

test "after a pause one query makes up for all the missed ones" {
    const w = try World.init(29);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    _ = try e.ask(w.now, try name.parse("a.local"), .TXT);
    try w.run(200);
    try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = comptime wire("a.local"), .type = .TXT, .flush = true, .ttl = 1000, .rdata = "\x00" } }});
    _ = drain(e, w.now);
    w.now += 930_000;
    w.forget();
    var buf: [1452]u8 = undefined;
    try expect(e.poll(w.now, &buf) != null);
    try expect(e.poll(w.now, &buf) == null);
    try expect(e.nextWake().? > w.now);
}

test "word that there is no such record ends the asking too" {
    const w = try World.init(7);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    _ = try w.node(1, "box", .{});
    try w.run(4000);
    w.forget();
    _ = try e.ask(w.now, try name.parse("box.local"), .AAAA);
    _ = try e.ask(w.now, try name.parse("box.local"), .A);
    try w.run(60_000);
    // Each question once.
    try expect((try w.times(.{ .response = false })).len <= 2);
    // The address, and the NSEC record.
    try expectEqual(@as(usize, 2), drain(e, w.now).added);
}

test "nobody is asked about records that no one here wants" {
    const w = try World.init(8);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    const q = try e.ask(w.now, try name.parse("a.local"), .TXT);
    const r: mdns.Record = .{ .name = comptime wire("a.local"), .type = .TXT, .flush = true, .ttl = 100, .rdata = "\x00" };
    try say(w, 1, true, &.{}, &.{.{ .answer, r }});
    e.stop(q);
    w.forget();
    try w.run(50_000);
    try expectEqual(@as(usize, 0), w.log.items.len);
    // It is still known, so an early question needs no query, only the event.
    _ = try e.ask(w.now, try name.parse("a.local"), .TXT);
    try w.run(10_000);
    try expectEqual(@as(usize, 0), w.log.items.len);
    try expectEqual(@as(usize, 1), drain(e, w.now).added);
}

test "RFC 6762 section 10.1: goodbye takes effect after a second, unless somebody objects" {
    const w = try World.init(9);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    _ = try e.ask(w.now, try name.parse("_http._tcp.local"), .PTR);
    var r: mdns.Record = .{ .name = http_name, .type = .PTR, .ttl = 4500, .rdata = comptime wire("x._http._tcp.local") };
    try say(w, 1, true, &.{}, &.{.{ .answer, r }});
    try w.run(5000);
    try expectEqual(@as(usize, 1), drain(e, w.now).added);
    r.ttl = 0;
    try say(w, 1, true, &.{}, &.{.{ .answer, r }});
    try w.run(999);
    try expectEqual(@as(usize, 0), drain(e, w.now).removed);
    r.ttl = 4500;
    try say(w, 2, true, &.{}, &.{.{ .answer, r }});
    try w.run(5000);
    try expectEqual(@as(usize, 0), drain(e, w.now).removed);
    r.ttl = 0;
    try say(w, 1, true, &.{}, &.{.{ .answer, r }});
    try w.run(1000);
    try expectEqual(@as(usize, 1), drain(e, w.now).removed);
}

test "RFC 6762 section 6.6: our record outlives a goodbye or a short lifetime from others" {
    for ([_]u32{ 0, 59 }) |ttl| {
        const w = try World.init(10);
        defer w.deinit();
        _ = try w.node(0, "box", .{});
        try w.run(5000);
        w.forget();
        const r: mdns.Record = .{ .name = comptime wire("box.local"), .type = .A, .flush = true, .ttl = ttl, .rdata = &.{ 192, 0, 2, 10 } };
        try say(w, 1, true, &.{}, &.{.{ .answer, r }});
        try w.run(1000);
        try expectEqual(@as(usize, 1), (try w.times(.{ .response = true, .type = .A })).len);
        w.forget();
        var half = r;
        half.ttl = 60;
        try say(w, 1, true, &.{}, &.{.{ .answer, half }});
        try w.run(3000);
        try expectEqual(@as(usize, 0), (try w.times(.{})).len);
    }
}

test "RFC 6762 section 10.2: cache-flush removes what is older than a second" {
    const w = try World.init(11);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    const n = comptime wire("a.local");
    _ = try e.ask(w.now, try name.parse("a.local"), .A);
    try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = n, .type = .A, .flush = true, .ttl = 120, .rdata = "\x01\x01\x01\x01" } }});
    try w.run(1500);
    // A burst of two packets: both new ones stay, the old one goes a second later.
    try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = n, .type = .A, .flush = true, .ttl = 120, .rdata = "\x02\x02\x02\x02" } }});
    try w.run(900);
    try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = n, .type = .A, .flush = true, .ttl = 120, .rdata = "\x03\x03\x03\x03" } }});
    var events = drain(e, w.now);
    try expectEqual(@as(usize, 3), events.added);
    try expectEqual(@as(usize, 0), events.removed);
    try w.run(3000);
    events = drain(e, w.now);
    try expectEqual(@as(usize, 1), events.removed);
    var it = e.answers(n, .A);
    var left: usize = 0;
    while (it.next()) |r| : (left += 1) try expect(r.rdata[0] != 1);
    try expectEqual(@as(usize, 2), left);
}

test "RFC 6762 section 7.2: a long list of known answers goes out in several packets" {
    const w = try World.init(12);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    _ = try e.ask(w.now, try name.parse("_http._tcp.local"), .PTR);
    try w.run(200);
    for (0..100) |i| {
        var label: [40]u8 = undefined;
        const n = try http.instance(try std.fmt.bufPrint(&label, "an instance with a rather long name {d}", .{i}));
        try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = http_name, .type = .PTR, .ttl = 4500, .rdata = n.wireFormat() } }});
    }
    w.forget();
    try w.run(1100);
    var records: usize = 0;
    try expect(w.log.items.len >= 4);
    for (w.log.items, 0..) |s, i| {
        const m = try Message.parse(s.bytes);
        try expectEqual(@as(u16, if (i == 0) 1 else 0), m.header.qd_count);
        try expectEqual(i + 1 != w.log.items.len, m.header.flags.tc);
        try expectEqual(w.log.items[0].at, s.at);
        try expect(s.bytes.len <= 1452);
        records += m.header.an_count;
    }
    try expectEqual(@as(usize, 100), records);
    // Another engine that has one of them, the last, understands.
    const b = try w.node(1, "box", .{});
    _ = try b.offer(w.now, .{ .instance = "an instance with a rather long name 99", .type = http, .port = 1 });
    try w.run(5000);
    w.forget();
    try w.run(8000);
    try expect((try w.times(.{ .from = 0 })).len >= 4);
    try expectEqual(@as(usize, 0), (try w.times(.{ .from = 1 })).len);
}

test "RFC 6762 section 7.3: the same question by another host counts as ours, once" {
    const w = try World.init(13);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    _ = try e.ask(w.now, try name.parse("_http._tcp.local"), .PTR);
    const known: mdns.Record = .{ .name = http_name, .type = .PTR, .ttl = 4500, .rdata = comptime wire("x._http._tcp.local") };
    try w.run(10);
    // It knows something that we do not: ours goes out.
    try say(w, 1, false, &.{ask("_http._tcp.local", .PTR)}, &.{.{ .answer, known }});
    try w.run(200);
    const first = try w.times(.{});
    try expectEqual(@as(usize, 1), first.len);
    try w.run(first[0] + 990 - w.now);
    try say(w, 1, false, &.{ask("_http._tcp.local", .PTR)}, &.{});
    try w.run(1990);
    try expectEqual(@as(usize, 1), (try w.times(.{})).len);
    // The next one is not given up as well.
    try say(w, 1, false, &.{ask("_http._tcp.local", .PTR)}, &.{});
    try w.run(100);
    try expectEqual(@as(usize, 2), (try w.times(.{})).len);
}

test "RFC 6762 section 7.4: the same answer by another host is not repeated" {
    const w = try World.init(14);
    defer w.deinit();
    const e = try w.node(0, "box", .{});
    _ = try e.offer(w.now, .{ .instance = "x", .type = http, .port = 80 });
    try w.run(5000);
    w.forget();
    const listed: mdns.Record = .{ .name = name.service_types, .type = .PTR, .ttl = 4500, .rdata = http_name };
    for ([_]u32{ 4500, 4499 }, [_]usize{ 0, 1 }) |ttl, answers| {
        try say(w, 1, false, &.{ask("_services._dns-sd._udp.local", .PTR)}, &.{});
        var r = listed;
        r.ttl = ttl;
        try say(w, 1, true, &.{}, &.{.{ .answer, r }});
        try w.run(1500);
        try expectEqual(answers, (try w.times(.{ .response = true })).len);
    }
}

test "RFC 6762 section 7.1: an answer the querier has is left out, unless it is about to expire" {
    const w = try World.init(36);
    defer w.deinit();
    const e = try w.node(0, "box", .{});
    _ = try e.offer(w.now, .{ .instance = "x", .type = http, .port = 80 });
    try w.run(5000);
    for ([_]u32{ 4500, 2250, 2249, 1 }, [_]usize{ 0, 0, 1, 1 }) |ttl, answers| {
        w.forget();
        try say(w, 1, false, &.{ask("_http._tcp.local", .PTR)}, &.{.{ .answer, .{ .name = http_name, .type = .PTR, .ttl = ttl, .rdata = comptime wire("x._http._tcp.local") } }});
        try w.run(2000);
        try expectEqual(answers, (try w.times(.{ .response = true })).len);
    }
    // Known data of another instance is no reason to be silent.
    w.forget();
    try say(w, 1, false, &.{ask("_http._tcp.local", .PTR)}, &.{.{ .answer, .{ .name = http_name, .type = .PTR, .ttl = 4500, .rdata = comptime wire("y._http._tcp.local") } }});
    try w.run(2000);
    try expectEqual(@as(usize, 1), (try w.times(.{ .response = true })).len);
}

test "RFC 6762 section 6.7: what a legacy resolver gets" {
    const w = try World.init(37);
    defer w.deinit();
    const e = try w.node(0, "box", .{});
    _ = try e.offer(w.now, .{ .instance = "x", .type = http, .port = 80 });
    try w.run(5000);
    w.forget();
    var buf: [100]u8 = undefined;
    const q = try compose(&buf, false, &.{ask("x._http._tcp.local", .SRV)}, &.{});
    q[0..2].* = .{ 0xab, 0xcd };
    receiveFrom(e, w.now, World.address(1), 4000, true, 255, q);
    try w.run(1000);
    try expectEqual(@as(usize, 1), w.log.items.len);
    const m = try Message.parse(w.log.items[0].bytes);
    try expectEqual(@as(u16, 0xabcd), m.header.id);
    var questions = m.questions();
    try expect(name.eql(questions.next().?.name.wireFormat(), comptime wire("x._http._tcp.local")));
    var it = m.records();
    var s: mdns.message.Scratch = .{};
    var seen: usize = 0;
    while (it.next(&s)) |x| : (seen += 1) {
        try expect(x.record.ttl <= 10 and !x.record.flush);
        // The target is written out: 6 bytes and 11 for box.local.
        if (x.record.type == .SRV) try expect(std.mem.indexOf(u8, m.bytes, "\x00\x11\x00\x00\x00\x00\x00\x50\x03box\x05local\x00") != null);
    }
    // SRV, the address, and that there is no other.
    try expectEqual(@as(usize, 3), seen);
}

test "an answer that had to give way is asked for again" {
    const w = try World.init(38);
    defer w.deinit();
    const e = try w.node(0, null, .{ .cache = .{ .entries = 3 } });
    _ = try e.ask(w.now, try name.parse("a.local"), .A);
    _ = try e.ask(w.now, try name.parse("b.local"), .TXT);
    try w.run(200);
    const b = comptime wire("b.local");
    try say(w, 1, true, &.{}, &.{
        .{ .answer, .{ .name = comptime wire("a.local"), .type = .A, .flush = true, .ttl = 120, .rdata = "\x01\x02\x03\x04" } },
        .{ .answer, .{ .name = b, .type = .TXT, .ttl = 4500, .rdata = "\x01a" } },
        .{ .answer, .{ .name = b, .type = .TXT, .ttl = 4500, .rdata = "\x01b" } },
    });
    for ([_]bool{ false, true }) |again| {
        try w.run(3000);
        w.forget();
        if (again) try say(w, 2, true, &.{}, &.{.{ .answer, .{ .name = b, .type = .TXT, .ttl = 4500, .rdata = "\x01c" } }});
        try w.run(3000);
        var asked = false;
        for (w.log.items) |s| {
            var it = (try Message.parse(s.bytes)).questions();
            while (it.next()) |q| asked = asked or q.type == .A;
        }
        try expectEqual(again, asked);
    }
}

test "services of one type share its entry in the list of types" {
    const w = try World.init(15);
    defer w.deinit();
    const e = try w.node(0, "box", .{});
    const a = try e.offer(w.now, .{ .instance = "a", .type = http, .port = 80, .subtypes = &.{ "_p", "_q" } });
    _ = try e.offer(w.now, .{ .instance = "b", .type = http, .port = 81 });
    try testing.expectError(error.Exists, e.offer(w.now, .{ .instance = "B", .type = http, .port = 82 }));
    const viewer = try w.node(1, null, .{});
    _ = try viewer.ask(w.now, try name.join(&.{}, name.service_types), .PTR);
    _ = try viewer.ask(w.now, try name.parse("_http._tcp.local"), .PTR);
    _ = try viewer.ask(w.now, try name.parse("_q._sub._http._tcp.local"), .PTR);
    try w.run(6000);
    try expectEqual(@as(usize, 1 + 2 + 1), drain(viewer, w.now).added);
    e.withdraw(a);
    try w.run(1500);
    // Both pointers to it go; the type stays, as others may have it.
    try expectEqual(@as(usize, 2), drain(viewer, w.now).removed);
    w.forget();
    try say(w, 2, false, &.{ask("_services._dns-sd._udp.local", .PTR)}, &.{});
    try w.run(1000);
    try expectEqual(@as(usize, 1), (try w.times(.{ .response = true, .type = .PTR, .section = .answer })).len);
}

test "new attributes and new addresses are announced without probing" {
    const w = try World.init(16);
    defer w.deinit();
    const e = try w.node(0, "box", .{});
    const s = try e.offer(w.now, .{ .instance = "x", .type = http, .port = 80 });
    const viewer = try w.node(1, null, .{});
    _ = try viewer.ask(w.now, try name.parse("x._http._tcp.local"), .TXT);
    _ = try viewer.ask(w.now, try name.parse("box.local"), .A);
    try w.run(6000);
    _ = drain(viewer, w.now);
    w.forget();
    try e.updateTxt(w.now, s, "\x03a=b");
    try testing.expectError(error.BadTxt, e.updateTxt(w.now, s, "\x04a=b"));
    try testing.expectError(error.TooLarge, e.updateTxt(w.now, s, &@as([1400]u8, @splat(0))));
    try e.setHost(w.now, "box", &.{.{ .address = .{ .ip4 = .{ 192, 0, 2, 99 } }, .prefix = 24 }});
    try w.run(5000);
    try expectEqual(@as(usize, 0), (try w.times(.{ .response = false })).len);
    const events = drain(viewer, w.now);
    try expectEqual(@as(usize, 2), events.added);
    try expectEqual(@as(usize, 2), events.removed);
    var it = viewer.answers(comptime wire("box.local"), .A);
    try testing.expectEqualSlices(u8, &.{ 192, 0, 2, 99 }, it.next().?.rdata);
    try expect(it.next() == null);
}

test "RFC 6762 section 10.4: a doubted record is asked for twice and dropped after ten seconds" {
    const w = try World.init(17);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    const n = comptime wire("a.local");
    _ = try e.ask(w.now, try name.parse("a.local"), .A);
    try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = n, .type = .A, .flush = true, .ttl = 120, .rdata = "\x01\x01\x01\x01" } }});
    try w.run(5000);
    _ = drain(e, w.now);
    w.forget();
    e.reconfirm(w.now, n, .A);
    try w.run(9999);
    try expectEqual(@as(usize, 2), (try w.times(.{})).len);
    try expectEqual(@as(usize, 0), drain(e, w.now).removed);
    try w.run(1);
    try expectEqual(@as(usize, 1), drain(e, w.now).removed);
}

test "after the link was down, names are probed again and the cache is empty" {
    const w = try World.init(18);
    defer w.deinit();
    const e = try w.node(0, "box", .{});
    const s = try e.offer(w.now, .{ .instance = "x", .type = http, .port = 80 });
    _ = try e.ask(w.now, try name.parse("a.local"), .A);
    try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = comptime wire("a.local"), .type = .A, .flush = true, .ttl = 120, .rdata = "\x01\x01\x01\x01" } }});
    try w.run(5000);
    _ = drain(e, w.now);
    w.forget();
    e.restart(w.now);
    try w.run(5000);
    try expect((try w.times(.{ .response = false })).len >= 6);
    const events = drain(e, w.now);
    try expectEqual(@as(usize, 1), events.removed);
    try expectEqual(@as(usize, 2), events.claimed);
    try testing.expectEqualStrings("x", e.label(s));
}

// ---- strangers and floods ----

fn receiveFrom(e: *Engine, now: i64, source: Address, source_port: u16, multicast: bool, hops: ?u8, bytes: []const u8) void {
    e.receive(now, .{ .source = source, .source_port = source_port, .multicast = multicast, .hops = hops, .bytes = bytes });
}

test "RFC 6762 sections 6 and 11: which responses are believed" {
    const near: Address = .{ .ip4 = .{ 192, 0, 2, 77 } };
    const far: Address = .{ .ip4 = .{ 198, 51, 100, 1 } };
    const link_local: Address = .{ .ip6 = "\xfe\x80\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x07".* };
    const Case = struct { bool, Address, u16, bool, ?u8 };
    const cases = [_]Case{
        .{ true, near, 5353, true, 255 },
        // To the group: from the link, whatever the source says.
        .{ true, far, 5353, true, 1 },
        .{ false, near, 5354, true, 255 },
        .{ true, near, 5353, false, 255 },
        .{ true, near, 5353, false, null },
        .{ true, link_local, 5353, false, 255 },
        .{ false, far, 5353, false, 255 },
        // It has passed a router.
        .{ false, near, 5353, false, 254 },
        .{ false, .{ .ip6 = @splat(0x20) }, 5353, false, 255 },
    };
    for ([_]bool{ true, false }) |soon| for (cases, 0..) |c, i| {
        errdefer std.debug.print("case {d} {}\n", .{ i, soon });
        const w = try World.init(19);
        defer w.deinit();
        const e = try w.node(0, null, .{});
        _ = try e.ask(w.now, try name.parse("a.local"), .A);
        try w.run(120);
        // Unicast only within two seconds of a question that asked for it.
        if (!soon) try w.run(2100);
        var buf: [100]u8 = undefined;
        receiveFrom(e, w.now, c[1], c[2], c[3], c[4], try compose(&buf, true, &.{}, &.{.{ .answer, .{ .name = comptime wire("a.local"), .type = .A, .ttl = 9, .rdata = "\x01\x02\x03\x04" } }}));
        try expectEqual(c[0] and (soon or c[3]), drain(e, w.now).added == 1);
    };
}

test "a unicast response has to be about what was asked" {
    const w = try World.init(20);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    _ = try e.ask(w.now, try name.parse("a.local"), .A);
    try w.run(3000);
    _ = try e.ask(w.now, try name.parse("b.local"), .A);
    try w.run(150);
    var buf: [100]u8 = undefined;
    for ([_][]const u8{ comptime wire("a.local"), comptime wire("b.local") }, [_]usize{ 0, 1 }) |n, count| {
        receiveFrom(e, w.now, .{ .ip4 = .{ 192, 0, 2, 9 } }, 5353, false, 255, try compose(&buf, true, &.{}, &.{.{ .answer, .{ .name = n, .type = .A, .ttl = 9, .rdata = "\x01\x02\x03\x04" } }}));
        try expectEqual(count, drain(e, w.now).added);
    }
}

test "RFC 6762 sections 5.5 and 11: which questions are answered, and how" {
    const near: Address = .{ .ip4 = .{ 192, 0, 2, 77 } };
    const far: Address = .{ .ip4 = .{ 198, 51, 100, 1 } };
    const How = enum { silence, unicast, multicast };
    const Case = struct { How, Address, u16, bool, bool };
    const cases = [_]Case{
        .{ .multicast, near, 5353, true, false },
        .{ .unicast, near, 5353, true, true },
        .{ .unicast, near, 5353, false, false },
        .{ .unicast, near, 40000, true, false },
        .{ .unicast, near, 40000, false, false },
        // From another subnet on the same link: a unicast answer would be ignored.
        .{ .multicast, far, 5353, true, true },
        .{ .silence, far, 5353, false, false },
        .{ .silence, far, 40000, true, false },
        // Answers to everybody on the subnet, to nobody, to port 0.
        .{ .silence, .{ .ip4 = .{ 192, 0, 2, 255 } }, 40000, true, false },
        .{ .silence, .{ .ip4 = @splat(0) }, 40000, true, false },
        .{ .silence, .{ .ip4 = .{ 224, 0, 0, 251 } }, 40000, true, false },
        .{ .silence, near, 0, true, false },
    };
    for (cases, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const w = try World.init(21);
        defer w.deinit();
        const e = try w.node(0, "box", .{});
        try w.run(5000);
        w.forget();
        var buf: [100]u8 = undefined;
        var q = ask("box.local", .A);
        q.unicast = c[4];
        receiveFrom(e, w.now, c[1], c[2], c[3], 255, try compose(&buf, false, &.{q}, &.{}));
        try w.run(1000);
        if (c[0] == .silence) {
            try expectEqual(@as(usize, 0), w.log.items.len);
            continue;
        }
        try expectEqual(@as(usize, 1), w.log.items.len);
        const s = w.log.items[0];
        try expectEqual(c[0] == .unicast, s.to != null);
        if (s.to) |to| {
            try expect(to.eql(c[1]));
            try expectEqual(c[2], s.port);
        }
    }
}

test "forged questions get twenty unicast answers a second, no more" {
    const w = try World.init(22);
    defer w.deinit();
    const e = try w.node(0, "box", .{});
    try w.run(5000);
    w.forget();
    var buf: [100]u8 = undefined;
    const q = try compose(&buf, false, &.{ask("box.local", .A)}, &.{});
    for (0..10_000) |i| {
        receiveFrom(e, w.now, .{ .ip4 = .{ 192, 0, 2, 50 } }, @intCast(1024 + i), true, 255, q);
        try w.run(1);
    }
    try expect(w.log.items.len >= 200 and w.log.items.len <= 225);
}

test "a flood of questions: every record once a second" {
    const w = try World.init(23);
    defer w.deinit();
    const e = try w.node(0, "box", .{});
    _ = try e.offer(w.now, .{ .instance = "x", .type = http, .port = 80 });
    try w.run(5000);
    w.forget();
    for (0..10_000) |_| {
        try say(w, 1, false, &.{ ask("box.local", .A), ask("_http._tcp.local", .PTR), ask("x._http._tcp.local", .ANY) }, &.{});
        try w.run(1);
    }
    for ([_]Type{ .A, .PTR, .SRV, .TXT }) |t| {
        const at = try w.times(.{ .response = true, .type = t });
        try expect(at.len >= 9 and at.len <= 11);
        for (at[1..], at[0 .. at.len - 1]) |b, a| try expect(b - a >= 1000);
    }
}

test "a flood of answers: limits hold, and others still get in" {
    const w = try World.init(24);
    defer w.deinit();
    const e = try w.node(0, null, .{ .cache = .{ .entries = 200, .bytes = 8_000 } });
    _ = try e.ask(w.now, try name.parse("_http._tcp.local"), .PTR);
    var label: [60]u8 = undefined;
    for (0..5) |i| {
        const n = try http.instance(try std.fmt.bufPrint(&label, "early {d}", .{i}));
        try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = http_name, .type = .PTR, .ttl = 4500, .rdata = n.wireFormat() } }});
    }
    for (0..5000) |i| {
        const n = try http.instance(try std.fmt.bufPrint(&label, "flood {d} {d}", .{ i, i * 7919 }));
        try say(w, 2, true, &.{}, &.{.{ .answer, .{ .name = http_name, .type = .PTR, .ttl = 0x7fffffff, .rdata = n.wireFormat() } }});
        try expect(e.cache.entries.items.len <= 200 and e.cache.used <= 8_000);
    }
    for (0..5) |i| {
        const n = try http.instance(try std.fmt.bufPrint(&label, "late {d}", .{i}));
        try say(w, 3, true, &.{}, &.{.{ .answer, .{ .name = http_name, .type = .PTR, .ttl = 4500, .rdata = n.wireFormat() } }});
    }
    var early: usize = 0;
    var late: usize = 0;
    var it = e.answers(http_name, .PTR);
    while (it.next()) |r| {
        if (std.mem.startsWith(u8, r.rdata[1..], "early")) early += 1;
        if (std.mem.startsWith(u8, r.rdata[1..], "late")) late += 1;
        try expect(r.ttl <= 4500);
    }
    try expectEqual(@as(usize, 5), early);
    try expectEqual(@as(usize, 5), late);
    try expect(e.cache.refused > 0);
}

test "RFC 2181 section 8: a lifetime with the top bit set is zero" {
    const w = try World.init(33);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    _ = try e.ask(w.now, try name.parse("a.local"), .A);
    for ([_]u32{ 0x80000000, 0xffffffff, 0x7fffffff }, [_]usize{ 0, 0, 1 }) |ttl, kept| {
        try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = comptime wire("a.local"), .type = .A, .ttl = ttl, .rdata = "\x01\x02\x03\x04" } }});
        try expectEqual(kept, e.cache.entries.items.len);
    }
}

test "one question a thousand times over uses up the attention a message gets" {
    const w = try World.init(34);
    defer w.deinit();
    const e = try w.node(0, "box", .{});
    for (0..20) |i| {
        var l: [8]u8 = undefined;
        _ = try e.offer(w.now, .{ .instance = try std.fmt.bufPrint(&l, "s{d}", .{i}), .type = http, .port = 80 });
    }
    try w.run(5000);
    for ([_]usize{ 1, 1000 }, [_]bool{ true, false }) |repeats, answered| {
        w.forget();
        var buf: [9000]u8 = undefined;
        var m: mdns.message.Writer = .init(&buf);
        for (0..repeats) |_| try m.question(http_name, .PTR, false);
        // Last, a name of which nothing else would send the record as an answer.
        try m.question(comptime wire("10.2.0.192.in-addr.arpa"), .PTR, false);
        try w.deliver(1, null, 5353, m.finish(.{}));
        try w.run(1000);
        var found = false;
        for (w.log.items) |s| if (s.from == 0) {
            var it = (try Message.parse(s.bytes)).records();
            var scratch: mdns.message.Scratch = .{};
            while (it.next(&scratch)) |x| found = found or name.eql(x.record.name, comptime wire("10.2.0.192.in-addr.arpa"));
        };
        try expectEqual(answered, found);
    }
}

test "records without end use up the attention a message gets" {
    const reverse = comptime wire("10.2.0.192.in-addr.arpa");
    const other: mdns.Record = .{ .name = http_name, .type = .PTR, .ttl = 4500, .rdata = "\x01x\x05_http\x04_tcp\x05local\x00" };
    // The last record would have an effect: a known answer is left out, and one with a short life corrected.
    for ([_]bool{ false, true }) |response| for ([_]usize{ 1, 500 }) |repeats| {
        const w = try World.init(35);
        defer w.deinit();
        const e = try w.node(0, "box", .{});
        for (0..20) |i| {
            var l: [8]u8 = undefined;
            _ = try e.offer(w.now, .{ .instance = try std.fmt.bufPrint(&l, "s{d}", .{i}), .type = http, .port = 80 });
        }
        try w.run(5000);
        w.forget();
        var buf: [mdns.message.max_message]u8 = undefined;
        var m: mdns.message.Writer = .init(&buf);
        if (!response) try m.question(reverse, .PTR, false);
        for (0..repeats) |_| try m.record(.answer, other);
        try m.record(.answer, .{ .name = reverse, .type = .PTR, .ttl = if (response) 1 else 120, .rdata = "\x03box\x05local\x00" });
        try w.deliver(1, null, 5353, m.finish(.{ .response = response }));
        try w.run(1000);
        var found = false;
        for (w.log.items) |s| if (s.from == 0) {
            var it = (try Message.parse(s.bytes)).records();
            var scratch: mdns.message.Scratch = .{};
            while (it.next(&scratch)) |x| found = found or name.eql(x.record.name, reverse);
        };
        try expectEqual(response == (repeats == 1), found);
    };
}

test "a flood of small records fills the entries first" {
    const w = try World.init(32);
    defer w.deinit();
    const e = try w.node(0, null, .{ .cache = .{ .entries = 50, .bytes = 1 << 20 } });
    _ = try e.ask(w.now, try name.parse("a.local"), .A);
    for (0..300) |i| {
        try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = comptime wire("a.local"), .type = .A, .ttl = 100, .rdata = &.{ 1, 2, @intCast(i >> 8), @truncate(i) } } }});
        try expect(e.cache.entries.items.len <= 50);
    }
    try expectEqual(@as(usize, 50), e.cache.entries.items.len);
    // Somebody else's record still finds a place.
    try say(w, 2, true, &.{}, &.{.{ .answer, .{ .name = comptime wire("a.local"), .type = .A, .ttl = 100, .rdata = &.{ 9, 9, 9, 9 } } }});
    try expectEqual(@as(usize, 50), e.cache.entries.items.len);
    var it = e.answers(comptime wire("a.local"), .A);
    while (it.next()) |r| {
        if (r.rdata[0] == 9) break;
    } else return error.TestUnexpectedResult;
}

test "an address without a network prefix does not make groups and nobody neighbours" {
    const w = try World.init(35);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    try e.setHost(w.now, "box", &.{.{ .address = World.address(0), .prefix = 0 }});
    try w.run(5000);
    w.forget();
    var buf: [100]u8 = undefined;
    const q = try compose(&buf, false, &.{ask("box.local", .A)}, &.{});
    for ([_][4]u8{ .{ 0, 0, 0, 0 }, .{ 224, 0, 0, 5 }, .{ 255, 255, 255, 255 }, .{ 8, 8, 8, 8 } }) |a| {
        receiveFrom(e, w.now, .{ .ip4 = a }, 4000, true, 255, q);
        try w.run(1000);
        try expectEqual(@as(usize, if (a[0] == 8) 1 else 0), w.log.items.len);
    }
}

test "answers that nobody asked for are not kept" {
    const w = try World.init(25);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    const x = comptime wire("x._http._tcp.local");
    const srv = "\x00\x00\x00\x00\x00\x50\x03box\x05local\x00";
    const all = [_]struct { mdns.message.Section, mdns.Record }{
        // Addresses first: the order in the message does not matter.
        .{ .answer, .{ .name = comptime wire("box.local"), .type = .A, .flush = true, .ttl = 120, .rdata = "\x01\x02\x03\x04" } },
        .{ .answer, .{ .name = comptime wire("other.local"), .type = .A, .flush = true, .ttl = 120, .rdata = "\x01\x02\x03\x04" } },
        .{ .answer, .{ .name = x, .type = .SRV, .flush = true, .ttl = 120, .rdata = srv } },
        .{ .answer, .{ .name = x, .type = .TXT, .flush = true, .ttl = 4500, .rdata = "\x00" } },
        .{ .answer, .{ .name = http_name, .type = .PTR, .ttl = 4500, .rdata = x } },
    };
    try say(w, 1, true, &.{}, &all);
    try expectEqual(@as(usize, 0), e.cache.entries.items.len);
    _ = try e.ask(w.now, try name.parse("_http._tcp.local"), .PTR);
    try say(w, 1, true, &.{}, &all);
    try expectEqual(@as(usize, 4), e.cache.entries.items.len);
    // Only what was asked for is reported.
    try expectEqual(@as(usize, 1), drain(e, w.now).added);
    // The known answers of a question are only what somebody believes (section 7.1).
    try say(w, 1, false, &.{ask("_http._tcp.local", .PTR)}, &.{.{ .answer, .{ .name = http_name, .type = .PTR, .ttl = 4500, .rdata = http_name } }});
    try expectEqual(@as(usize, 4), e.cache.entries.items.len);
}

test "records that live for a moment do not make us ask more than once a second" {
    const w = try World.init(26);
    defer w.deinit();
    const e = try w.node(0, null, .{});
    _ = try e.ask(w.now, try name.parse("a.local"), .TXT);
    try w.run(200);
    w.forget();
    for (0..1000) |i| {
        const data = [2]u8{ 1, @truncate(i) };
        try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = comptime wire("a.local"), .type = .TXT, .flush = i % 2 == 0, .ttl = 1, .rdata = &data } }});
        try w.run(10);
        _ = drain(e, w.now);
    }
    try expect((try w.times(.{})).len <= 11);
}

test "operation codes, response codes and limits" {
    const w = try World.init(27);
    defer w.deinit();
    const e = try w.node(0, "box", .{ .services = 1, .questions = 1 });
    try w.run(5000);
    w.forget();
    var buf: [100]u8 = undefined;
    const q = try compose(&buf, false, &.{ask("box.local", .A)}, &.{});
    for ([_][2]u8{ .{ 0x08, 0 }, .{ 0, 3 } }) |bits| {
        q[2] = bits[0];
        q[3] = bits[1];
        receiveFrom(e, w.now, World.address(1), 5353, true, 255, q);
        try w.run(1000);
        try expectEqual(@as(usize, 0), w.log.items.len);
    }
    // Everything that is to be ignored set (sections 18.4 to 18.10), but not TC.
    q[2] = 0x05;
    q[3] = 0xf0;
    receiveFrom(e, w.now, World.address(1), 5353, true, 255, q);
    try w.run(1000);
    try expectEqual(@as(usize, 1), w.log.items.len);
    _ = try e.offer(w.now, .{ .instance = "x", .type = http, .port = 80 });
    try testing.expectError(error.TooMany, e.offer(w.now, .{ .instance = "y", .type = http, .port = 80 }));
    try testing.expectError(error.BadPort, e.offer(w.now, .{ .instance = "y", .type = http, .port = 0 }));
    const id = try e.ask(w.now, try name.parse("a.local"), .A);
    try expectEqual(id, try e.ask(w.now, try name.parse("A.local"), .A));
    try testing.expectError(error.TooMany, e.ask(w.now, try name.parse("b.local"), .A));
    e.stop(id);
    try testing.expectError(error.TooMany, e.ask(w.now, try name.parse("b.local"), .A));
    e.stop(id);
    _ = try e.ask(w.now, try name.parse("b.local"), .A);
}

test "the clock may show any time" {
    for ([_]i64{ 0, 1_800_000_000_000, 1 << 53, std.math.maxInt(i64) / 2 }) |start| {
        const w = try World.init(30);
        defer w.deinit();
        w.now = start;
        const e = try w.node(0, "box", .{});
        const q = try e.ask(w.now, try name.parse("a.local"), .A);
        try say(w, 1, true, &.{}, &.{.{ .answer, .{ .name = comptime wire("a.local"), .type = .A, .ttl = 9, .rdata = "\x01\x02\x03\x04" } }});
        e.stop(q);
        try w.run(5000);
        try expectEqual(@as(usize, 1), drain(e, w.now).claimed);
    }
}

test "attributes of a service that was withdrawn" {
    const w = try World.init(31);
    defer w.deinit();
    const e = try w.node(0, "box", .{});
    const s = try e.offer(w.now, .{ .instance = "x", .type = http, .port = 80 });
    e.withdraw(s);
    e.withdraw(s);
    try e.updateTxt(w.now, s, "\x03a=b");
    try testing.expectEqualStrings("", e.label(s));
}

test "a legacy answer that does not fit in 512 bytes says so" {
    const w = try World.init(28);
    defer w.deinit();
    const e = try w.node(0, "box", .{});
    _ = try e.offer(w.now, .{ .instance = "x", .type = http, .port = 80, .txt = &@as([600]u8, @splat(0)) });
    try w.run(5000);
    w.forget();
    var buf: [100]u8 = undefined;
    receiveFrom(e, w.now, World.address(1), 4000, true, 255, try compose(&buf, false, &.{ask("x._http._tcp.local", .TXT)}, &.{}));
    try w.run(1000);
    const m = try Message.parse(w.log.items[0].bytes);
    try expect(m.header.flags.tc and m.bytes.len <= 512 and m.header.qd_count == 1);
}

test "memory running out is survived" {
    for (0..60) |fail| {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail });
        var prng: std.Random.DefaultPrng = .init(1);
        var e = Engine.init(failing.allocator(), prng.random(), .{}) catch continue;
        defer e.deinit();
        try e.setHost(0, "box", &.{.{ .address = World.address(0), .prefix = 24 }});
        const s = e.offer(0, .{ .instance = "x", .type = http, .port = 80 }) catch continue;
        _ = try e.ask(0, try name.parse("a.local"), .A);
        var buf: [1452]u8 = undefined;
        var now: i64 = 0;
        while (now < 4000) : (now += 50) {
            while (e.poll(now, &buf)) |o| receiveFrom(&e, now, World.address(0), 5353, true, 255, o.bytes);
            var other: [100]u8 = undefined;
            const n: u8 = @truncate(@as(u64, @intCast(now)));
            receiveFrom(&e, now, World.address(1), 5353, true, 255, try compose(&other, true, &.{}, &.{.{ .answer, .{ .name = comptime wire("a.local"), .type = .A, .ttl = 9, .rdata = &.{ 1, 2, 3, n } } }}));
            _ = drain(&e, now);
        }
        e.updateTxt(now, s, "\x01a") catch {};
        e.withdrawAll();
        while (e.poll(now, &buf)) |_| {}
    }
}

test "hostile messages" {
    try @import("fuzz.zig").run(testing.allocator, 0, 3000);
}
