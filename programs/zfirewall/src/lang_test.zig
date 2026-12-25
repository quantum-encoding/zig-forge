const std = @import("std");
const t = @import("types.zig");
const lang = @import("lang.zig");
const table = @import("table.zig");

const testing = std.testing;
const expect = testing.expect;

var scratch: table.Table = undefined;
var second: table.Table = undefined;

fn compile(src: []const u8) !*table.Table {
    var report: lang.Report = .{};
    lang.compile(src, &scratch, &report) catch |e| {
        std.debug.print("{d}:{d}: {s}\n", .{ report.line, report.column, report.problem.?.text() });
        return e;
    };
    try expect(scratch.valid());
    return &scratch;
}

test "an empty file denies inbound and allows outbound" {
    const tab = try compile("# nothing\n");
    try testing.expectEqual(t.Verdict.drop, tab.default(.in));
    try testing.expectEqual(t.Verdict.accept, tab.default(.out));
}

test "every clause lands in the table" {
    const tab = try compile(
        \\set admins = { 10.0.0.0/8, 2001:db8::/32,
        \\               192.0.2.7, }   # lists may span lines
        \\set web = { 80, 443, 8000-8100 }
        \\skip on lo
        \\default in drop; default out drop
        \\accept in on eth0 tcp from $admins port 1024-65535 to ! 10.0.0.9 port $web limit 5/minute burst 9 per source label "web ui"
        \\drop out ipv6 proto 47
    );
    try testing.expectEqual(2, tab.n_rules);
    const r = tab.rules[0];
    try testing.expectEqualStrings("eth0", r.iface.slice());
    try testing.expectEqual(@as(?u8, 6), r.protocol);
    try testing.expectEqual(3, tab.prefixesOf(r.src).len);
    try testing.expectEqual(t.PortRange{ .first = 1024, .last = 65535 }, tab.portsOf(r.sport)[0]);
    try expect(r.dst.negated and !r.src.negated);
    try testing.expectEqual(t.PortRange{ .first = 8000, .last = 8100 }, tab.portsOf(r.dport)[2]);
    const l = tab.limits[r.limit.?];
    try testing.expectEqual(5, l.count);
    try testing.expectEqual(60 * std.time.ns_per_s, l.period);
    try expect(l.per_source and l.burst == 9);
    try testing.expectEqualStrings("web ui", tab.label(&r));
    try testing.expectEqual(6, r.line);
    try testing.expectEqual(@as(?t.Family, .v6), tab.rules[1].family);
    try testing.expectEqual(@as(?u8, 47), tab.rules[1].protocol);
    try testing.expectEqual(t.Verdict.drop, tab.default(.out));
    try expect(tab.skipsIface(t.Iface.init("lo").?) and !tab.skipsIface(t.Iface.init("lo0").?));
}

test "mistakes are found where they are" {
    const P = lang.Problem;
    const cases = [_]struct { []const u8, P, u32, u32 }{
        .{ "accept", .expected_direction, 1, 7 },
        .{ "\n\n  allow in", .expected_statement, 3, 3 },
        .{ "accept in tcp port 22", .expected_end, 1, 15 },
        .{ "accept in to port 22", .port_without_protocol, 1, 14 },
        .{ "accept in icmp to port 22", .port_without_protocol, 1, 19 },
        .{ "accept in tcp to port 80-22", .bad_port_range, 1, 23 },
        .{ "accept in tcp to port 65536", .expected_port, 1, 23 },
        .{ "accept in tcp to port +22", .expected_port, 1, 23 },
        .{ "accept in tcp to port 1-2-3", .expected_port, 1, 23 },
        .{ "accept in from 10.0.0.1/8", .host_bits_set, 1, 16 },
        .{ "accept in from 10.0.0.0/33", .bad_prefix_length, 1, 25 },
        .{ "accept in from 10.0.0", .bad_address, 1, 16 },
        .{ "accept in from 010.0.0.1", .bad_address, 1, 16 },
        .{ "accept in from 1::2::3", .bad_address, 1, 16 },
        .{ "accept in from 1:2:3:4:5:6:7", .bad_address, 1, 16 },
        .{ "accept in from 1:2:3:4:5:6:7:8:9", .bad_address, 1, 16 },
        .{ "accept in from 1:2:3:4:5:6:7::8", .bad_address, 1, 16 },
        .{ "accept in from ! any", .negated_any, 1, 18 },
        .{ "accept in from {}", .empty_set, 1, 17 },
        .{ "accept in from { 1.1.1.1 2.2.2.2 }", .expected_close_brace, 1, 26 },
        .{ "accept in from $x", .unknown_set, 1, 16 },
        .{ "set x = { 22 }\naccept in from $x", .set_is_ports, 2, 16 },
        .{ "set x = { ::1 }\naccept in tcp to port $x", .set_is_addresses, 2, 23 },
        .{ "set x = { 22, ::1 }", .expected_port, 1, 15 },
        .{ "set x = { 1 }\nset x = { 2 }", .duplicate_set, 2, 5 },
        .{ "set 1x = { 1 }", .expected_set_name, 1, 5 },
        .{ "accept in tcp udp", .duplicate_clause, 1, 15 },
        .{ "accept in from any from any", .duplicate_clause, 1, 20 },
        .{ "default in drop\ndefault in accept", .duplicate_default, 2, 9 },
        .{ "accept in ipv4 from 2001:db8::1", .family_conflict, 1, 1 },
        .{ "accept in from 10.0.0.1 to ::1", .family_conflict, 1, 1 },
        .{ "accept in icmpv6 from 10.0.0.1", .family_conflict, 1, 1 },
        .{ "accept in type echo-request", .type_without_icmp, 1, 16 },
        .{ "accept in icmp type neighbour-solicitation", .expected_icmp_type, 1, 21 },
        .{ "accept in icmp type echo-reply", .type_is_tracked, 1, 21 },
        .{ "accept in icmpv6 type 2", .type_is_tracked, 1, 23 },
        .{ "drop in limit 1/second", .limit_on_drop, 1, 9 },
        .{ "accept in limit 0/second", .number_out_of_range, 1, 17 },
        .{ "accept in limit 1000001/second", .number_out_of_range, 1, 17 },
        .{ "accept in limit 1/fortnight", .expected_period, 1, 19 },
        .{ "accept in limit 1/day burst 100001", .number_out_of_range, 1, 29 },
        .{ "accept in proto 256", .expected_protocol, 1, 17 },
        .{ "accept in proto 1_0", .expected_protocol, 1, 17 },
        .{ "accept in on sixteen-letters0", .expected_interface, 1, 14 },
        .{ "accept in label \"\"", .bad_label, 1, 17 },
        .{ "accept in label \"x", .unterminated_string, 1, 17 },
        .{ "accept in label \"\x1b[2J\"", .bad_label, 1, 17 },
        .{ "accept in %", .unexpected_byte, 1, 11 },
        .{ "accept in \x00", .unexpected_byte, 1, 11 },
    };
    for (cases) |c| {
        var report: lang.Report = .{};
        try testing.expectError(error.Invalid, lang.compile(c[0], &scratch, &report));
        errdefer std.debug.print("for: {s}\n got {d}:{d} {t}\n", .{ c[0], report.line, report.column, report.problem.? });
        try testing.expectEqual(c[1], report.problem.?);
        try testing.expectEqual(c[2], report.line);
        try testing.expectEqual(c[3], report.column);
    }
}

fn repeated(gpa: std.mem.Allocator, line: []const u8, n: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (0..n) |_| try out.appendSlice(gpa, line);
    return out.toOwnedSlice(gpa);
}

test "every pool has an edge, and stops there" {
    const cases = [_]struct { []const u8, usize, []const u8, lang.Problem }{
        .{ "drop in\n", table.max_rules, "", .too_many_rules },
        .{ "drop in from {1.1.1.1,1.1.1.2,1.1.1.3,1.1.1.4,1.1.1.5,1.1.1.6,1.1.1.7,1.1.1.8}\n", table.max_prefixes / 8, "", .too_many_addresses },
        .{ "drop in tcp to port {1,2,3,4}\n", table.max_ports / 4, "", .too_many_ports },
        .{ "accept in limit 1/day\n", table.max_limits, "", .too_many_limits },
        .{ "drop in label \"0123456789012345678901234567890123456789012345678901234567890\"\n", table.max_text / 61, "", .too_much_label_text },
    };
    for (cases) |c| {
        const fits = try repeated(testing.allocator, c[0], c[1]);
        defer testing.allocator.free(fits);
        _ = try compile(fits);
        const over = try repeated(testing.allocator, c[0], c[1] + 1);
        defer testing.allocator.free(over);
        var report: lang.Report = .{};
        try testing.expectError(error.Invalid, lang.compile(over, &scratch, &report));
        try testing.expectEqual(c[3], report.problem.?);
    }
    const huge = try repeated(testing.allocator, "#", lang.max_source + 1);
    defer testing.allocator.free(huge);
    var report: lang.Report = .{};
    try testing.expectError(error.Invalid, lang.compile(huge, &scratch, &report));
    try testing.expectEqual(lang.Problem.source_too_long, report.problem.?);
}

fn warnings(src: []const u8) !lang.Report {
    var report: lang.Report = .{};
    try lang.compile(src, &scratch, &report);
    return report;
}

test "rules that can never be reached are pointed out" {
    const r = try warnings(
        \\accept in tcp from 10.0.0.0/8 to port 1-100
        \\drop in tcp from 10.1.0.0/16 to port { 22, 80 }
        \\drop in tcp from 11.0.0.0/8 to port 22
        \\accept in udp limit 1/second
        \\drop in udp
        \\accept in icmpv6
    );
    try testing.expectEqual(1, r.n_warnings);
    try testing.expectEqual(lang.Warning{ .kind = .unreachable_rule, .rule = 1, .by = 0 }, r.warnings[0]);
}

test "IPv6 without neighbour discovery is pointed out" {
    try testing.expectEqual(1, (try warnings("accept in tcp to port 22")).n_warnings);
    try testing.expectEqual(0, (try warnings("accept in ipv4 tcp to port 22")).n_warnings);
    try testing.expectEqual(0, (try warnings("accept in tcp to port 22\naccept in icmpv6 type neighbour-solicitation")).n_warnings);
}

// The addresses std prints and parses are another implementation of the same RFCs.
test "addresses read the way std.Io.net reads them" {
    var prng = std.Random.DefaultPrng.init(11);
    const rng = prng.random();
    const alphabet = "0123456789abcdef::::..";
    var agreed: usize = 0;
    for (0..200_000) |i| {
        var buf: [48]u8 = undefined;
        const s = if (i % 2 == 0) blk: {
            const n = rng.intRangeAtMost(usize, 1, 20);
            for (buf[0..n]) |*b| b.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
            break :blk buf[0..n];
        } else blk: {
            var a: [16]u8 = undefined;
            for (&a) |*b| b.* = if (rng.boolean()) 0 else rng.int(u8);
            break :blk try std.fmt.bufPrint(&buf, "{f}", .{t.Addr.v6(a)});
        };
        const theirs: ?t.Addr = if (std.Io.net.IpAddress.parse(s, 0)) |a| switch (a) {
            .ip4 => |x| .v4(x.bytes),
            .ip6 => |x| .v6(x.bytes),
        } else |_| null;
        const ours = lang.parseAddr(s);
        errdefer std.debug.print("'{s}': ours {any} theirs {any}\n", .{ s, ours, theirs });
        try testing.expectEqual(theirs == null, ours == null);
        if (ours) |o| {
            try expect(o.eql(theirs.?));
            agreed += 1;
        }
    }
    try expect(agreed > 100_000);
}

test "a listing compiles back to the same table" {
    const tab = try compile(
        \\skip on lo
        \\default in accept
        \\accept in on br-0 tcp from { 10.0.0.0/8, ::1 } port ! 1-5 to ! { fe80::/10, 1.2.3.4 } port { 7, 9-10 } limit 7/hour burst 3 per source label "a b"
        \\drop out icmp type echo-request to 1.1.1.1
        \\drop out icmpv6 type 137
        \\drop in ipv4 proto 200
    );
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try lang.write(tab, &w);
    var report: lang.Report = .{};
    try lang.compile(w.buffered(), &second, &report);
    var again: [2048]u8 = undefined;
    var w2: std.Io.Writer = .fixed(&again);
    try lang.write(&second, &w2);
    try testing.expectEqualStrings(w.buffered(), w2.buffered());
    try testing.expectEqual(tab.n_rules, second.n_rules);
}

const seeds = [_][]const u8{
    "accept in on eth0 tcp from { 10.0.0.0/8, ::1 } port 1-2 to ! any port $x limit 5/second burst 9 per source label \"q\"\n",
    "set a = { 1, 2-3 }\nset b = { $a, 4 }\ndrop out udp to port $b;default in drop\nskip on lo # c",
    "set n = { 1.2.3.4/30, fe80::/10 }\naccept in icmpv6 type 135 from $n",
};

fn fuzzCompile(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const src = buf[0..smith.slice(&buf)];
    var report: lang.Report = .{};
    lang.compile(src, &scratch, &report) catch {
        try expect(report.problem != null and report.line > 0 and report.column > 0);
        return;
    };
    try expect(scratch.valid());
    var out: [1 << 17]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    lang.write(&scratch, &w) catch return;
    try lang.compile(w.buffered(), &second, &report);
}

test "fuzz: any text compiles to a valid table or a placed error" {
    try testing.fuzz({}, fuzzCompile, .{ .corpus = &seeds });
}

test "mutated rule files compile to a valid table or a placed error" {
    var prng = std.Random.DefaultPrng.init(5);
    const rng = prng.random();
    const words = [_][]const u8{ "accept ", "in ", "tcp ", "from ", "{", "}", "$a ", "port ", "1-2", "/", "! ", "\"", "\n", ",", "::", "limit ", "9", "set ", "= ", "any " };
    var good: usize = 0;
    for (0..60_000) |_| {
        var buf: [1024]u8 = undefined;
        const seed = seeds[rng.uintLessThan(usize, seeds.len)];
        @memcpy(buf[0..seed.len], seed);
        var n = seed.len;
        for (0..rng.intRangeAtMost(usize, 1, 3)) |_| {
            const at = rng.uintLessThan(usize, n);
            switch (rng.uintLessThan(u8, 3)) {
                0 => buf[at] = rng.int(u8),
                1 => n = @max(at, 1),
                else => {
                    const word = words[rng.uintLessThan(usize, words.len)];
                    std.mem.copyBackwards(u8, buf[at + word.len ..][0 .. n - at], buf[at..n]);
                    @memcpy(buf[at..][0..word.len], word);
                    n += word.len;
                },
            }
        }
        var report: lang.Report = .{};
        if (lang.compile(buf[0..n], &scratch, &report)) |_| {
            try expect(scratch.valid());
            good += 1;
        } else |_| try expect(report.problem != null and report.line > 0);
    }
    try expect(good > 1000);
}
