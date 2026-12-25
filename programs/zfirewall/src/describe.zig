//! Words for people: a packet, a verdict and the way to it, the state of a running filter.
//! Used by the zfw command; freestanding-safe, so a kernel can print the same.

const std = @import("std");
const t = @import("types.zig");
const packet = @import("packet.zig");
const table = @import("table.zig");
const lang = @import("lang.zig");
const firewall = @import("firewall.zig");
const conntrack = @import("conntrack.zig");

const Writer = std.Io.Writer;
const Error = Writer.Error;

fn endpoint(w: *Writer, a: t.Addr, port: ?u16) Error!void {
    const p = port orelse return a.format(w);
    if (a.family == .v6) try w.writeByte('[');
    try a.format(w);
    if (a.family == .v6) try w.writeByte(']');
    try w.print(":{d}", .{p});
}

fn protocolName(w: *Writer, p: u8) Error!void {
    if (t.proto.name(p)) |n| try w.writeAll(n) else try w.print("protocol {d}", .{p});
}

pub fn writePacket(p: *const packet.Packet, w: *Writer) Error!void {
    try protocolName(w, p.protocol);
    const ports = p.l4 == .tcp or p.l4 == .udp;
    try w.writeByte(' ');
    try endpoint(w, p.src, if (ports) p.sport else null);
    try w.writeAll(" > ");
    try endpoint(w, p.dst, if (ports) p.dport else null);
    switch (p.l4) {
        .tcp => |s| {
            inline for (.{ "syn", "fin", "rst", "ack", "psh", "urg" }) |f| if (@field(s.flags, f)) try w.writeAll(" " ++ f);
            try w.print(" seq {d}", .{s.seq});
            if (s.flags.ack) try w.print(" ack {d}", .{s.ack});
            try w.print(" length {d}", .{s.len});
        },
        .icmp, .icmpv6 => |m| {
            if (lang.icmpTypeName(p.family, m.type)) |n| try w.print(" {s}", .{n}) else try w.print(" type {d}", .{m.type});
            try w.print(" code {d}", .{m.code});
        },
        else => {},
    }
    if (p.fragment) |f| try w.print(" fragment {d}+{d}{s} of {d}", .{ f.offset, f.len, if (f.more) "" else " (last)", f.id });
}

pub fn writeConnection(e: *const conntrack.Entry, now: u64, w: *Writer) Error!void {
    const s = &e.subject;
    const ports = s.protocol == t.proto.tcp or s.protocol == t.proto.udp;
    try w.print("{s} ", .{@tagName(s.direction)});
    try protocolName(w, s.protocol);
    try w.writeByte(' ');
    try endpoint(w, s.src, if (ports) s.sport else null);
    try w.writeAll(" > ");
    try endpoint(w, s.dst, if (ports) s.dport else null);
    if (s.protocol == t.proto.tcp) {
        try w.print(" {s}/{s}", .{ e.tcp.name(0), e.tcp.name(1) });
    } else try w.writeAll(if (e.replied) " replied" else " unreplied");
    try w.print(" packets {d}/{d} bytes {d}/{d} expires in {d} s", .{
        e.packets[0], e.packets[1], e.bytes[0], e.bytes[1], (e.expires -| now) / std.time.ns_per_s,
    });
}

/// One line: the verdict and its cause.
pub fn writeDecision(tab: *const table.Table, d: firewall.Decision, w: *Writer) Error!void {
    try w.print("{s}: ", .{@tagName(d.verdict)});
    if (d.rule) |i| {
        const r = &tab.rules[i];
        try w.print("rule {d} (line {d}) matched: ", .{ i + 1, r.line });
        try lang.writeRule(tab, r, w);
    } else try w.writeAll(d.reason.text());
}

/// The whole path from packet to verdict.
pub fn writeExplanation(tab: *const table.Table, d: firewall.Decision, tr: *const firewall.Trace, meta: firewall.Meta, w: *Writer) Error!void {
    if (tr.packet) |*p| {
        try w.writeAll("packet      ");
        try writePacket(p, w);
        try w.print(", {s} on {s}\n", .{ @tagName(meta.direction), meta.iface.slice() });
    }
    if (tr.connection) |*e| {
        try w.writeAll("connection  ");
        try writeConnection(e, meta.now, w);
        try w.writeByte('\n');
    } else if (d.state) |s| try w.print("connection  none; the packet counts as {s}\n", .{@tagName(s)});
    if (tr.recheck) try w.writeAll("rules       changed since the connection began, so its first packet is judged again\n");
    if (tr.subject != null) for (tab.rules[0..tr.examined], tr.misses[0..tr.examined], 0..) |*r, m, i| {
        try w.print("rule {d:<6} no: {s}: ", .{ i + 1, m.text() });
        try lang.writeRule(tab, r, w);
        try w.writeByte('\n');
    };
    try w.writeAll("verdict     ");
    try writeDecision(tab, d, w);
    try w.writeByte('\n');
}

pub fn writeRules(fw: *const firewall.Firewall, w: *Writer) Error!void {
    const tab = fw.rules();
    for (tab.skipSlice()) |*s| try w.print("skip on \"{s}\"\n", .{s.slice()});
    for (tab.ruleSlice(), 0..) |*r, i| {
        try w.print("{d:>3}  ", .{i + 1});
        try lang.writeRule(tab, r, w);
        try w.print("   # {d} connections started, {d} bytes\n", .{ fw.counters[i].packets, fw.counters[i].bytes });
    }
    for ([_]t.Direction{ .in, .out }) |dir| {
        const c = fw.default_counters[@intFromEnum(dir)];
        try w.print("     default {s} {s}   # {d} packets, {d} bytes\n", .{ @tagName(dir), @tagName(tab.default(dir)), c.packets, c.bytes });
    }
}

pub fn writeStatus(fw: *const firewall.Firewall, w: *Writer) Error!void {
    const c = &fw.connections;
    try w.print("rule set {d}; {d} connections in, {d} out, of {d}; {d} evicted\n", .{ fw.generation, c.count[0], c.count[1], c.entries.len, c.evicted });
    for (fw.reasons, 0..) |n, i| if (n != 0) {
        const r: t.Reason = @enumFromInt(i);
        try w.print("{d:>10}  {t}: {s}\n", .{ n, r, r.text() });
    };
}

/// `FILE:LINE:COLUMN: problem`, the line, and a mark under the place.
pub fn writeProblem(path: []const u8, source: []const u8, r: *const lang.Report, w: *Writer) Error!void {
    const problem = r.problem orelse return;
    try w.print("{s}:{d}:{d}: {s}\n", .{ path, r.line, r.column, problem.text() });
    var lines = std.mem.splitScalar(u8, source[0..@min(source.len, lang.max_source)], '\n');
    for (1..r.line) |_| _ = lines.next();
    const line = lines.next() orelse return;
    // Control characters in a rule file must not reach the terminal.
    for (line[0..@min(line.len, 200)]) |b| try w.writeByte(if (b >= ' ' and b <= '~') b else if (b == '\t') ' ' else '?');
    try w.writeByte('\n');
    if (r.column <= 200) {
        try w.splatByteAll(' ', r.column - 1);
        try w.writeAll("^\n");
    }
}

pub fn writeWarnings(path: []const u8, tab: *const table.Table, r: *const lang.Report, w: *Writer) Error!void {
    for (r.warningSlice()) |x| switch (x.kind) {
        .unreachable_rule => try w.print("{s}:{d}: warning: never reached: the rule on line {d} already matches everything this one does\n", .{ path, tab.rules[x.rule].line, tab.rules[x.by].line }),
        .no_neighbour_discovery => try w.print("{s}: warning: IPv6 is let in, but not neighbour solicitations, so nobody can find this host over IPv6; add: accept in icmpv6 type neighbour-solicitation\n", .{path}),
        .not_all_compared => try w.print("{s}: warning: too many addresses to look for every rule that can never be reached\n", .{path}),
    };
}
