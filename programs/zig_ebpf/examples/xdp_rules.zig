//! Turns a zfirewall rule table into an XDP program, which drops packets before the network
//! stack sees them.
//!
//! The program remembers nothing, and zfirewall asks its rules only about packets that start
//! something. So the program judges what shows by itself that it does: a TCP SYN, a ping, and
//! the ICMP messages that are never tracked (neighbour discovery among them). Everything else
//! goes on to the stateful filter: answers, fragments, IPv6 extension headers, whatever a rule
//! with a rate limit might take, and UDP, where a first packet looks like an answer. With
//! `Options.all` UDP and other protocols are judged too, which is right only for a host that
//! never sends the first packet.
//!
//! One case differs from a stateful filter: when both sides of a TCP connection send a SYN at
//! the same moment, the other side's is judged by the rules.

const std = @import("std");
const ebpf = @import("zig_ebpf");
const zfw = @import("zfirewall");
const Builder = ebpf.Builder;
const Reg = ebpf.Reg;
const Label = ebpf.Label;
const Table = zfw.Table;
const Span = zfw.table.Span;
const Rule = zfw.table.Rule;

pub const Options = struct {
    /// The interface that the program is for; rules about others are left out.
    interface: zfw.Iface,
    all: bool = false,
};

pub const drop = 1;
pub const pass = 2;

const eth = 14;
// Where the parsed packet is while the rules are asked. Numbers are in host order.
const v4_src: Reg = .r1;
const v4_dst: Reg = .r2;
/// 256 when the packet is no ICMP.
const icmp: Reg = .r3;
const l4: Reg = .r4;
const tmp: Reg = .r5;
const data: Reg = .r6;
const protocol: Reg = .r7;
const dport: Reg = .r8;
const sport: Reg = .r9;

/// `b` is empty. The table must be `valid`.
pub fn translate(b: *Builder, tab: *const Table, o: Options) error{InvalidTable}!void {
    if (!tab.valid()) return error.InvalidTable;
    if (tab.skipsIface(o.interface)) return b.ret(pass);
    const v6 = b.label();
    const other = b.label();
    const data_end = l4;
    b.load(.w, data, .r1, 0);
    b.load(.w, data_end, .r1, 4);
    b.mov(.r0, data);
    b.alu(.add, .r0, eth + 20);
    b.jump(.r0, .gt, data_end, other);
    b.load(.h, .r0, data, 12);
    b.jump32(.r0, .eq, std.mem.nativeToBig(u16, 0x86dd), v6);
    b.jump32(.r0, .ne, std.mem.nativeToBig(u16, 0x0800), other);
    family(b, tab, o, .v4);
    b.place(other);
    b.ret(pass);
    b.place(v6);
    family(b, tab, o, .v6);
}

fn family(b: *Builder, tab: *const Table, o: Options, f: zfw.types.Family) void {
    const other = b.label();
    const rules = b.label();
    const data_end = l4;
    const proto = zfw.types.proto;
    if (f == .v4) {
        // The version, the header's length, and no fragment.
        b.load(.b, tmp, data, eth);
        b.mov32(.r0, tmp);
        b.alu32(.rsh, .r0, 4);
        b.jump32(.r0, .ne, 4, other);
        b.alu32(.@"and", tmp, 15);
        b.jump32(tmp, .lt, 5, other);
        b.alu32(.lsh, tmp, 2);
        b.load(.h, .r0, data, eth + 6);
        b.alu32(.@"and", .r0, std.mem.nativeToBig(u16, 0x3fff));
        b.jump32(.r0, .ne, 0, other);
        b.load(.b, protocol, data, eth + 9);
        b.load(.w, v4_src, data, eth + 12);
        b.toBe(v4_src, 32);
        b.load(.w, v4_dst, data, eth + 16);
        b.toBe(v4_dst, 32);
    } else {
        b.mov(.r0, data);
        b.alu(.add, .r0, eth + 40);
        b.jump(.r0, .gt, data_end, other);
        b.load(.b, tmp, data, eth);
        b.alu32(.rsh, tmp, 4);
        b.jump32(tmp, .ne, 6, other);
        b.load(.b, protocol, data, eth + 6);
        b.mov32(tmp, 40);
    }
    // r0 is the upper-layer header from here on.
    b.mov(.r0, data);
    b.alu(.add, .r0, tmp);
    b.mov32(sport, 0);
    b.mov32(dport, 0);
    b.mov32(icmp, 256);

    const tcp = b.label();
    const udp = b.label();
    const ping = b.label();
    b.jump32(protocol, .eq, proto.tcp, tcp);
    b.jump32(protocol, .eq, if (f == .v4) proto.icmp else proto.icmpv6, ping);
    if (o.all) {
        b.jump32(protocol, .eq, proto.udp, udp);
        b.jump32(protocol, .eq, if (f == .v4) proto.icmpv6 else proto.icmp, other);
        // Extension headers, and "no next header".
        if (f == .v6) for ([_]i32{ 0, 43, 44, 51, 60, 59 }) |x| b.jump32(protocol, .eq, x, other);
        b.goto(rules);
    } else b.goto(other);

    b.place(tcp);
    b.mov(tmp, .r0);
    b.alu(.add, tmp, eth + 14);
    b.jump(tmp, .gt, data_end, other);
    b.load(.b, tmp, .r0, eth + 13);
    // Of SYN and ACK, SYN alone.
    b.alu32(.@"and", tmp, 0x12);
    b.jump32(tmp, .ne, 0x02, other);
    if (o.all) {
        const read_ports = b.label();
        b.goto(read_ports);
        b.place(udp);
        b.mov(tmp, .r0);
        b.alu(.add, tmp, eth + 8);
        b.jump(tmp, .gt, data_end, other);
        b.place(read_ports);
    } else b.place(udp);
    b.load(.h, sport, .r0, eth);
    b.toBe(sport, 16);
    b.load(.h, dport, .r0, eth + 2);
    b.toBe(dport, 16);
    b.goto(rules);

    b.place(ping);
    b.mov(tmp, .r0);
    b.alu(.add, tmp, eth + 8);
    b.jump(tmp, .gt, data_end, other);
    b.load(.b, icmp, .r0, eth);
    // What zfirewall takes for a question or never tracks.
    const asked: []const u8 = if (f == .v4) &.{ 8, 13, 5, 9, 10 } else &.{ 128, 130, 131, 132, 133, 134, 135, 136, 137, 143 };
    for (asked) |x| b.jump32(icmp, .eq, x, rules);
    b.place(other);
    b.ret(pass);

    b.place(rules);
    // The kernel refuses code that nothing leads to, so what is decided already is left out.
    for (tab.ruleSlice()) |*r| if (concerns(r, o, f)) {
        const src = settled(tab, r.src, f);
        const dst = settled(tab, r.dst, f);
        if (src == .never or dst == .never) continue;
        const next = b.label();
        const always = r.protocol == null and r.icmp_type == null and r.sport.len == 0 and r.dport.len == 0 and src == .always and dst == .always;
        if (r.protocol) |p| b.jump32(protocol, .ne, p, next);
        if (r.icmp_type) |x| b.jump32(icmp, .ne, x, next);
        ports(b, tab, r.sport, sport, next);
        ports(b, tab, r.dport, dport, next);
        if (src == .depends) addresses(b, tab, r.src, f, .src, next);
        if (dst == .depends) addresses(b, tab, r.dst, f, .dst, next);
        // The stateful filter counts, so what a limited rule might take is left to it.
        b.ret(if (r.verdict == .accept) pass else drop);
        if (always) return;
        b.place(next);
    };
    b.ret(if (tab.default(.in) == .accept) pass else drop);
}

fn concerns(r: *const Rule, o: Options, f: zfw.types.Family) bool {
    return r.direction == .in and (r.iface.isAny() or r.iface.eql(o.interface)) and (r.family == null or r.family == f);
}

const Settled = enum { always, never, depends };

/// What a list of prefixes says about all addresses of a family.
fn settled(tab: *const Table, s: Span, f: zfw.types.Family) Settled {
    if (s.len == 0) return .always;
    var any = false;
    for (tab.prefixesOf(s)) |p| if (p.addr.family == f) {
        if (p.len == 0) return if (s.negated) .never else .always;
        any = true;
    };
    if (any) return .depends;
    return if (s.negated) .always else .never;
}

fn ports(b: *Builder, tab: *const Table, s: Span, reg: Reg, next: Label) void {
    if (s.len == 0) return;
    const inside = b.label();
    for (tab.portsOf(s)) |p| {
        if (p.first == p.last) {
            b.jump32(reg, .eq, p.first, inside);
            continue;
        }
        const below = b.label();
        b.jump32(reg, .lt, p.first, below);
        b.jump32(reg, .le, p.last, inside);
        b.place(below);
    }
    decide(b, s, inside, next);
}

/// Here nothing in the list has matched.
fn decide(b: *Builder, s: Span, inside: Label, next: Label) void {
    if (s.negated) {
        const on = b.label();
        b.goto(on);
        b.place(inside);
        b.goto(next);
        b.place(on);
    } else {
        b.goto(next);
        b.place(inside);
    }
}

fn addresses(b: *Builder, tab: *const Table, s: Span, f: zfw.types.Family, side: enum { src, dst }, next: Label) void {
    const inside = b.label();
    for (tab.prefixesOf(s)) |p| if (p.addr.family == f) switch (f) {
        .v4 => {
            const reg = if (side == .src) v4_src else v4_dst;
            const value: i32 = @bitCast(@as(u32, @truncate(p.addr.int() >> 96)));
            const mask: i32 = @bitCast(@as(u32, @truncate(zfw.types.mask(p.len) >> 96)));
            if (p.len == 32) {
                b.jump32(reg, .eq, value, inside);
                continue;
            }
            b.mov32(tmp, reg);
            b.alu32(.@"and", tmp, mask);
            b.jump32(tmp, .eq, value, inside);
        },
        .v6 => {
            const outside = b.label();
            const words = (p.len + 31) / 32;
            for (0..words) |i| {
                // As the packet has them.
                const at = eth + @as(i16, if (side == .src) 8 else 24) + @as(i16, @intCast(i)) * 4;
                const value = std.mem.readInt(i32, p.addr.bytes[i * 4 ..][0..4], .little);
                var mask: [16]u8 = undefined;
                std.mem.writeInt(u128, &mask, zfw.types.mask(p.len), .big);
                const m = std.mem.readInt(i32, mask[i * 4 ..][0..4], .little);
                b.load(.w, tmp, data, at);
                if (m != -1) b.alu32(.@"and", tmp, m);
                b.jump32(tmp, .ne, value, outside);
            }
            b.goto(inside);
            b.place(outside);
        },
    };
    decide(b, s, inside, next);
}
