//! Random rule tables and packets, judged by zfirewall and by the XDP program made from the
//! table: in the interpreter, and in the kernel if asked.

const std = @import("std");
const builtin = @import("builtin");
const ebpf = @import("zig_ebpf");
const zfw = @import("zfirewall");
const xdp_rules = @import("xdp_rules.zig");
const Table = zfw.Table;
const Allocator = std.mem.Allocator;
const has_kernel = builtin.os.tag == .linux;

pub const Tally = struct {
    tables: u64 = 0,
    packets: u64 = 0,
    /// Those where zfirewall came to its rules and the program has to say the same.
    exact: u64 = 0,
    exact_drops: u64 = 0,
    drops: u64 = 0,
    in_kernel: u64 = 0,
    /// Answers to packets that this host sent first, which have to pass.
    answers: u64 = 0,
    wrong: u64 = 0,

    pub fn print(t: Tally) void {
        std.debug.print(
            \\{d} rule tables, {d} packets, {d} of them also in the kernel
            \\{d} were for the rules to judge ({d} drops); {d} drops in all
            \\{d} were answers to a connection of this host
            \\{d} wrong
            \\
        , .{ t.tables, t.packets, t.in_kernel, t.exact, t.exact_drops, t.drops, t.answers, t.wrong });
    }
};

const Memory = zfw.Memory(.{ .connections = 8, .fragments = 2, .sources = 8 });

pub const Comparison = struct {
    gpa: Allocator,
    prng: std.Random.DefaultPrng,
    memory: *Memory,
    kernel: bool,
    tally: Tally = .{},

    pub fn init(gpa: Allocator, seed: u64, kernel: bool) !Comparison {
        return .{ .gpa = gpa, .prng = .init(seed), .memory = try gpa.create(Memory), .kernel = kernel and has_kernel };
    }

    pub fn deinit(c: *Comparison) void {
        c.gpa.destroy(c.memory);
    }

    const eth0 = zfw.Iface.init("eth0").?;
    const eth1 = zfw.Iface.init("eth1").?;

    pub fn round(c: *Comparison) !void {
        const r = c.prng.random();
        var fw: zfw.Firewall = .init(c.memory.storage(), .{ .hash_key = @splat(7) });
        fillTable(r, fw.standby());
        try fw.commit(.flush, 0);
        const all = r.boolean();
        var b: ebpf.Builder = .init(c.gpa);
        defer b.deinit();
        try xdp_rules.translate(&b, fw.rules(), .{ .interface = eth0, .all = all });
        const code = try b.finish();
        var findings: [4]ebpf.Finding = undefined;
        for (try ebpf.check(c.gpa, code, .xdp, &findings)) |f| {
            std.debug.print("{d}: {s}\n", .{ f.at, f.problem.text() });
            return error.CheckerObjects;
        }
        const prog = if (has_kernel) if (c.kernel) try load(c.gpa, code) else null else {};
        defer if (has_kernel) if (prog) |p| p.close();
        c.tally.tables += 1;
        for (0..200) |_| {
            var buf: [256]u8 = undefined;
            const frame = makeFrame(r, &buf);
            const verdict = try interpret(code, frame);
            if (has_kernel) if (prog) |p| {
                c.tally.in_kernel += 1;
                const ran = try p.run(.{ .data = frame });
                if (ran.result != verdict) try c.complain("the kernel says {d}, the interpreter {d}", .{ ran.result, verdict }, &fw, frame);
            };
            try c.judge(&fw, frame, verdict, all);
        }
    }

    fn load(gpa: Allocator, code: []const ebpf.Insn) !ebpf.linux.Prog {
        var buf: [1 << 14]u8 = undefined;
        var log: ebpf.linux.Log = .{ .buf = &buf };
        return ebpf.linux.Prog.load(gpa, code, &.{}, .{ .type = .xdp, .attach_type = 37 }, &log) catch |e| {
            std.debug.print("{s}\n", .{log.text()});
            return e;
        };
    }

    fn interpret(code: []const ebpf.Insn, frame: []u8) !u64 {
        var vm: ebpf.Vm = .init(code, .{});
        const base = vm.add(frame, false).?;
        var context = [6]u32{ base, base + @as(u32, @intCast(frame.len)), base, 0, 0, 0 };
        return vm.run(&.{vm.add(std.mem.asBytes(&context), false).?});
    }

    fn judge(c: *Comparison, fw: *zfw.Firewall, frame: []const u8, verdict: u64, all: bool) !void {
        c.tally.packets += 1;
        const kind = std.mem.readInt(u16, frame[12..14], .big);
        const ip = frame[14..];
        const dropped = verdict == xdp_rules.drop;
        if (!dropped and verdict != xdp_rules.pass) return c.complain("result {d}", .{verdict}, fw, frame);
        c.tally.drops += @intFromBool(dropped);
        // A frame whose type and version disagree is for the stack to refuse.
        const is_ip = (kind == 0x0800 and ip[0] >> 4 == 4) or (kind == 0x86dd and ip[0] >> 4 == 6);
        if (!is_ip) {
            if (dropped) try c.complain("dropped what is no IP", .{}, fw, frame);
            return;
        }
        // `explain` changes nothing, so every packet meets a filter that remembers nothing.
        var trace: zfw.Trace = undefined;
        const d = fw.explain(ip, .{ .direction = .in, .iface = eth0, .now = 0, .verify_checksum = false }, &trace);
        if (!dropped) if (trace.packet) |p| {
            c.tally.answers += @intFromBool(isAnswer(fw, ip, p, all));
        };
        if (dropped and d.accepted()) return c.complain("dropped, and zfirewall accepts it ({t})", .{d.reason}, fw, frame);
        const p = trace.packet orelse return;
        if (dropped and leftAlone(ip, p)) return c.complain("dropped, and it is for the stateful filter", .{}, fw, frame);
        if (dropped and isAnswer(fw, ip, p, all)) return c.complain("dropped an answer", .{}, fw, frame);
        if (d.reason != .rule and d.reason != .default_policy) return;
        // What the program leaves to others by design.
        const plain = p.fragment == null and (p.family == .v4 or ip[6] == p.protocol);
        if (!plain or (!all and p.l4 != .tcp and p.l4 != .icmp and p.l4 != .icmpv6)) return;
        const limited = for (trace.misses[0..trace.examined]) |m| {
            if (m == .limit) break true;
        } else false;
        if (limited) return;
        c.tally.exact += 1;
        c.tally.exact_drops += @intFromBool(dropped);
        if (dropped == d.accepted()) try c.complain("zfirewall says {t}, rule {?d}", .{ d.verdict, d.rule }, fw, frame);
    }

    fn leftAlone(ip: []const u8, p: zfw.packet.Packet) bool {
        if (p.fragment != null) return true;
        return p.family == .v6 and std.mem.indexOfScalar(u8, &.{ 0, 43, 44, 51, 59, 60 }, ip[6]) != null;
    }

    /// Whether zfirewall accepts the packet once this host has sent one that asks for it.
    fn isAnswer(fw: *zfw.Firewall, ip: []const u8, p: zfw.packet.Packet, all: bool) bool {
        switch (p.l4) {
            // Both sides beginning at once is the case that the example does not claim.
            .tcp => |t| if (t.flags.syn and !t.flags.ack) return false,
            .icmp, .icmpv6 => {},
            else => if (all) return false,
        }
        var buf: [80]u8 = @splat(0);
        const question = ask(p, &buf);
        const out: zfw.Meta = .{ .direction = .out, .iface = eth0, .now = 0, .verify_checksum = false };
        defer {
            fw.connections.clear();
            fw.fragments.clear();
        }
        if (!fw.filter(question, out).accepted()) return false;
        var in = out;
        in.direction = .in;
        const d = fw.filter(ip, in);
        return d.accepted() and d.reason == .connection;
    }

    /// The packet that `p` could be the answer to: a SYN, a ping, or eight bytes of UDP.
    fn ask(p: zfw.packet.Packet, buf: *[80]u8) []const u8 {
        const v4 = p.family == .v4;
        const head: usize = if (v4) 20 else 40;
        const body: usize = if (p.protocol == zfw.types.proto.tcp) 20 else 8;
        if (v4) {
            buf[0..4].* = .{ 0x45, 0, 0, @intCast(head + body) };
            buf[8..10].* = .{ 64, p.protocol };
            buf[12..16].* = p.dst.bytes[0..4].*;
            buf[16..20].* = p.src.bytes[0..4].*;
            std.mem.writeInt(u16, buf[10..12], ~zfw.packet.sum(buf[0..20], 0), .big);
        } else {
            buf[0..8].* = .{ 0x60, 0, 0, 0, 0, @intCast(body), p.protocol, 64 };
            buf[8..24].* = p.dst.bytes;
            buf[24..40].* = p.src.bytes;
        }
        const l4 = buf[head..];
        if (p.l4 == .icmp or p.l4 == .icmpv6) {
            l4[0] = if (v4) 8 else 128;
        } else {
            std.mem.writeInt(u16, l4[0..2], p.dport, .big);
            std.mem.writeInt(u16, l4[2..4], p.sport, .big);
            if (body == 20) {
                l4[12..16].* = .{ 0x50, 0x02, 0xff, 0xff };
            } else l4[4..8].* = .{ 0, 8, 0, 1 };
        }
        return buf[0 .. head + body];
    }

    fn complain(c: *Comparison, comptime text: []const u8, args: anytype, fw: *zfw.Firewall, frame: []const u8) !void {
        c.tally.wrong += 1;
        if (c.tally.wrong > 5) return;
        var buf: [1 << 16]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try zfw.lang.write(fw.rules(), &w);
        std.debug.print(text ++ "\n{s}{x}\n", args ++ .{ w.buffered(), frame });
    }
};

const v4_pool = [_][4]u8{ .{ 10, 0, 0, 1 }, .{ 10, 0, 0, 2 }, .{ 10, 0, 1, 1 }, .{ 192, 168, 1, 1 }, .{ 10, 128, 0, 1 }, .{ 224, 0, 0, 1 }, .{ 0, 0, 0, 0 } };
const port_pool = [_]u16{ 0, 1, 22, 23, 80, 443, 1023, 1024, 65535 };
const protocol_pool = [_]u8{ 1, 6, 17, 58, 47, 6, 17, 0, 59 };
const icmp_pool = [_]u8{ 0, 0, 2, 3, 5, 8, 8, 9, 10, 13, 14, 17, 128, 128, 129, 129, 130, 131, 132, 133, 134, 135, 136, 137, 143 };

fn pick(r: std.Random, pool: anytype) @TypeOf(pool[0]) {
    return pool[r.uintLessThan(usize, pool.len)];
}

fn address(r: std.Random, f: zfw.types.Family) zfw.Addr {
    if (f == .v4) return .v4(pick(r, v4_pool));
    // Few addresses, which differ in one bit of any word.
    var a: [16]u8 = .{ 0x20, 0x01, 0x0d, 0xb8 } ++ @as([11]u8, @splat(0)) ++ .{1};
    if (r.boolean()) a[r.uintLessThan(usize, 16)] ^= @as(u8, 1) << r.int(u3);
    if (r.uintLessThan(u8, 16) == 0) a[0] = 0xff;
    return .v6(a);
}

fn fillTable(r: std.Random, tab: *Table) void {
    tab.reset();
    tab.default_in = r.enumValue(zfw.Verdict);
    tab.default_out = .accept;
    tab.limits[0] = .{ .count = 5, .period = std.time.ns_per_s, .burst = 5, .per_source = false };
    tab.n_limits = 1;
    if (r.uintLessThan(u8, 20) == 0) {
        tab.skips[0] = if (r.boolean()) Comparison.eth0 else Comparison.eth1;
        tab.n_skips = 1;
    }
    // Now and then many.
    const n = if (r.uintLessThan(u8, 16) == 0) r.uintLessThan(u16, zfw.table.max_rules + 1) else r.uintLessThan(u16, 12);
    for (tab.rules[0..n]) |*rule| {
        rule.* = .{ .verdict = r.enumValue(zfw.Verdict), .direction = if (r.uintLessThan(u8, 8) == 0) .out else .in };
        if (r.uintLessThan(u8, 3) == 0) rule.family = r.enumValue(zfw.types.Family);
        if (r.boolean()) rule.protocol = pick(r, protocol_pool);
        if (r.uintLessThan(u8, 6) == 0) rule.icmp_type = pick(r, icmp_pool);
        if (r.uintLessThan(u8, 6) == 0) rule.iface = if (r.boolean()) Comparison.eth0 else Comparison.eth1;
        if (r.uintLessThan(u8, 3) == 0) rule.src = prefixes(r, tab);
        if (r.uintLessThan(u8, 3) == 0) rule.dst = prefixes(r, tab);
        if (r.uintLessThan(u8, 5) == 0) rule.sport = portRanges(r, tab);
        if (r.uintLessThan(u8, 3) == 0) rule.dport = portRanges(r, tab);
        if (rule.verdict == .accept and r.uintLessThan(u8, 8) == 0) rule.limit = 0;
    }
    tab.n_rules = n;
    tab.complete = true;
}

fn prefixes(r: std.Random, tab: *Table) zfw.table.Span {
    const n = r.intRangeAtMost(u16, 1, 4);
    if (tab.n_prefixes + n > zfw.table.max_prefixes) return .{};
    const s: zfw.table.Span = .{ .first = tab.n_prefixes, .len = n, .negated = r.uintLessThan(u8, 4) == 0 };
    for (0..n) |_| {
        const a = address(r, r.enumValue(zfw.types.Family));
        const len = if (r.boolean()) a.bits() else r.uintAtMost(u8, a.bits());
        tab.prefixes[tab.n_prefixes] = .init(a, len);
        tab.n_prefixes += 1;
    }
    return s;
}

fn portRanges(r: std.Random, tab: *Table) zfw.table.Span {
    const n = r.intRangeAtMost(u16, 1, 3);
    if (tab.n_ports + n > zfw.table.max_ports) return .{};
    const s: zfw.table.Span = .{ .first = tab.n_ports, .len = n, .negated = r.uintLessThan(u8, 4) == 0 };
    for (0..n) |_| {
        const a = pick(r, port_pool);
        const b = if (r.boolean()) a else pick(r, port_pool);
        tab.ports[tab.n_ports] = .{ .first = @min(a, b), .last = @max(a, b) };
        tab.n_ports += 1;
    }
    return s;
}

/// Mostly sound packets, some with options, some damaged.
fn makeFrame(r: std.Random, buf: *[256]u8) []u8 {
    r.bytes(buf);
    const f = r.enumValue(zfw.types.Family);
    const src = address(r, f);
    const dst = address(r, f);
    const protocol = if (r.uintLessThan(u8, 4) == 0) pick(r, protocol_pool) else if (r.boolean()) @as(u8, 6) else if (f == .v4) @as(u8, 1) else 58;
    std.mem.writeInt(u16, buf[12..14], if (f == .v4) 0x0800 else 0x86dd, .big);
    const ip = buf[14..];
    const options: usize = if (f == .v4 and r.uintLessThan(u8, 4) == 0) r.uintAtMost(usize, 10) * 4 else 0;
    const head = if (f == .v4) 20 + options else 40;
    const body = 24 + r.uintLessThan(usize, 16);
    if (f == .v4) {
        ip[0] = @intCast(0x40 | head / 4);
        std.mem.writeInt(u16, ip[2..4], @intCast(head + body), .big);
        std.mem.writeInt(u16, ip[6..8], if (r.uintLessThan(u8, 16) == 0) pick(r, [_]u16{ 0x2000, 1, 0x2001, 0x8000 }) else pick(r, [_]u16{ 0, 0x4000 }), .big);
        ip[9] = protocol;
        ip[12..16].* = src.bytes[0..4].*;
        ip[16..20].* = dst.bytes[0..4].*;
        @memset(ip[20..head], 1);
        std.mem.writeInt(u16, ip[10..12], 0, .big);
        std.mem.writeInt(u16, ip[10..12], ~zfw.packet.sum(ip[0..head], 0), .big);
    } else {
        ip[0] = 0x60;
        std.mem.writeInt(u16, ip[4..6], @intCast(body), .big);
        ip[6] = protocol;
        ip[7] = 255;
        ip[8..24].* = src.bytes;
        ip[24..40].* = dst.bytes;
    }
    const l4 = ip[head..];
    if (protocol == 1 or protocol == 58) {
        l4[0] = pick(r, icmp_pool);
        if (r.uintLessThan(u8, 8) != 0) l4[1] = 0;
        // The identifier in `ask`.
        @memset(l4[4..6], 0);
    } else {
        std.mem.writeInt(u16, l4[0..2], pick(r, port_pool), .big);
        std.mem.writeInt(u16, l4[2..4], pick(r, port_pool), .big);
        if (protocol == 6) {
            l4[12] = 0x50;
            l4[13] = switch (r.uintLessThan(u8, 8)) {
                0 => r.int(u8),
                1, 2 => 0x12,
                else => 0x02,
            };
            // Acknowledges the SYN of `ask`, which has the number 0.
            l4[8..12].* = .{ 0, 0, 0, 1 };
        } else std.mem.writeInt(u16, l4[4..6], @intCast(body), .big);
    }
    var len = 14 + head + body;
    if (r.uintLessThan(u8, 8) == 0) buf[12 + r.uintLessThan(usize, len - 12)] = r.int(u8);
    // The kernel's test run wants an Ethernet header's worth at least.
    if (r.uintLessThan(u8, 8) == 0) len = 15 + r.uintLessThan(usize, len - 14);
    return buf[0..len];
}

test "an XDP program made from rules says what zfirewall says" {
    var c = try Comparison.init(std.testing.allocator, std.testing.random_seed, false);
    defer c.deinit();
    errdefer std.debug.print("seed {d}\n", .{std.testing.random_seed});
    for (0..150) |_| try c.round();
    try std.testing.expectEqual(0, c.tally.wrong);
    try std.testing.expect(c.tally.answers > 100);
    try std.testing.expect(c.tally.exact > c.tally.packets / 10 and c.tally.exact_drops > c.tally.exact / 5);
}
