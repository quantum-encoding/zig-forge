//! zfw: check, load, list and explain firewall rules.

const std = @import("std");
const builtin = @import("builtin");
const zfw = @import("root.zig");
const describe = @import("describe.zig");
const craft = @import("craft.zig");
const pcap = @import("pcap.zig");
const daemon = if (builtin.os.tag == .linux) @import("daemon.zig") else struct {};

const Writer = std.Io.Writer;

const help =
    \\zfw: check, load, list and explain firewall rules
    \\
    \\  zfw check FILE                      compile a rule file; say what is wrong with it
    \\  zfw list FILE                       the rules as compiled, sets written out
    \\  zfw explain FILE in|out IFACE WHAT  would this packet pass, and why
    \\  zfw explain FILE pcap CAPTURE LOCAL[,LOCAL...] [N]
    \\                                      run a capture through the filter, in order;
    \\                                      LOCAL is this host's address; N explains packet N
    \\
    \\WHAT is one of
    \\  tcp|udp SRC:PORT DST:PORT [FLAGS]   FLAGS from S A F R, default S; IPv6 as [ADDR]:PORT
    \\  icmp|icmpv6 SRC DST [TYPE]          TYPE a name or number, default echo-request
    \\  hex DIGITS                          a packet from its IP header on
    \\
    \\A running filter (Linux):
    \\  zfw run OUTSIDE INSIDE SOCKET FILE  filter between two TAP devices it creates
    \\  zfw load SOCKET FILE [keep|flush]   replace its rules, all or nothing; without keep or
    \\                                      flush, tracked connections must pass the new rules
    \\  zfw list SOCKET rules|connections|status
    \\  zfw explain SOCKET in|out IFACE WHAT
    \\
    \\zfw never reads or changes the operating system's own firewall.
    \\Exit status: 0 yes or done, 1 dropped or refused, 2 usage or system error.
    \\
;

pub const Exit = enum(u8) { ok = 0, no = 1, trouble = 2 };

const Mem = zfw.Memory(.{ .connections = 16384, .fragments = 256, .sources = 4096 });
var mem: Mem = undefined;

const Cli = struct {
    init: std.process.Init,
    out: *Writer,
    err: *Writer,

    fn usage(c: Cli, comptime fmt: []const u8, args: anytype) !Exit {
        try c.err.print("zfw: " ++ fmt ++ "\nTry: zfw help\n", args);
        return .trouble;
    }

    fn read(c: Cli, path: []const u8, max: usize) !?[]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(c.init.io, path, c.init.arena.allocator(), .limited(max)) catch |e| {
            try c.err.print("zfw: {s}: {t}\n", .{ path, e });
            return null;
        };
    }

    fn isSocket(c: Cli, path: []const u8) bool {
        const st = std.Io.Dir.cwd().statFile(c.init.io, path, .{}) catch return false;
        return st.kind == .unix_domain_socket;
    }

    /// Compile `path` into a filter of its own.
    fn filterFrom(c: Cli, path: []const u8) !union(enum) { fw: zfw.Firewall, exit: Exit } {
        const source = try c.read(path, zfw.lang.max_source + 1) orelse return .{ .exit = .trouble };
        var fw = zfw.Firewall.init(mem.storage(), .{ .hash_key = @splat(0) }); // one capture, no attacker
        var report: zfw.Report = .{};
        fw.load(source, &report, .flush, 0) catch {
            try describe.writeProblem(path, source, &report, c.err);
            return .{ .exit = .no };
        };
        try describe.writeWarnings(path, fw.rules(), &report, c.err);
        return .{ .fw = fw };
    }

    fn check(c: Cli, args: []const [:0]const u8) !Exit {
        if (args.len != 1) return c.usage("check takes one file", .{});
        switch (try c.filterFrom(args[0])) {
            .exit => |x| return x,
            .fw => |fw| try c.out.print("{s}: {d} rules, default in {t}, default out {t}\n", .{ args[0], fw.rules().n_rules, fw.rules().default_in, fw.rules().default_out }),
        }
        return .ok;
    }

    fn list(c: Cli, args: []const [:0]const u8) !Exit {
        if (args.len == 2) return c.ask(args[0], try std.fmt.allocPrint(c.init.arena.allocator(), "list {s}\n", .{args[1]}));
        if (args.len != 1) return c.usage("list takes a file, or a socket and rules, connections or status", .{});
        switch (try c.filterFrom(args[0])) {
            .exit => |x| return x,
            .fw => |fw| try zfw.lang.write(fw.rules(), c.out),
        }
        return .ok;
    }

    fn load(c: Cli, args: []const [:0]const u8) !Exit {
        if (args.len < 2 or args.len > 3) return c.usage("load takes a socket, a file, and maybe keep or flush", .{});
        const mode = if (args.len == 3) args[2] else "recheck";
        if (std.meta.stringToEnum(zfw.Existing, mode) == null) return c.usage("'{s}' is not keep or flush", .{mode});
        const source = try c.read(args[1], zfw.lang.max_source + 1) orelse return .trouble;
        return c.ask(args[0], try std.fmt.allocPrint(c.init.arena.allocator(), "load {s}\n{s}", .{ mode, source }));
    }

    fn explain(c: Cli, args: []const [:0]const u8) !Exit {
        if (args.len < 4) return c.usage("explain takes a file or socket, then in or out, an interface and a packet", .{});
        if (std.mem.eql(u8, args[1], "pcap")) return c.capture(args[0], args[2..]);
        const direction = std.meta.stringToEnum(zfw.Direction, args[1]) orelse return c.usage("'{s}' is not in or out", .{args[1]});
        const iface = zfw.Iface.init(args[2]) orelse return c.usage("'{s}' is not an interface name", .{args[2]});
        var buf: [80]u8 = undefined;
        const data = try c.parsePacket(args[3..], &buf) orelse return .trouble;
        const crafted = !std.mem.eql(u8, args[3], "hex");
        if (c.isSocket(args[0])) {
            return c.ask(args[0], try std.fmt.allocPrint(c.init.arena.allocator(), "explain {t} {s} {s} {x}\n", .{
                direction, iface.slice(), if (crafted) "unsummed" else "summed", data,
            }));
        }
        var fw = switch (try c.filterFrom(args[0])) {
            .exit => |x| return x,
            .fw => |fw| fw,
        };
        const meta: zfw.Meta = .{ .direction = direction, .iface = iface, .now = 0, .verify_checksum = !crafted };
        var trace: zfw.Trace = undefined;
        const d = fw.explain(data, meta, &trace);
        try describe.writeExplanation(fw.rules(), d, &trace, meta, c.out);
        return if (d.accepted()) .ok else .no;
    }

    fn parsePacket(c: Cli, args: []const [:0]const u8, buf: *[80]u8) !?[]const u8 {
        const kind = args[0];
        if (std.mem.eql(u8, kind, "hex") and args.len == 2) {
            const bytes = try c.init.arena.allocator().alloc(u8, args[1].len / 2);
            return std.fmt.hexToBytes(bytes, args[1]) catch {
                _ = try c.usage("'{s}' is not hexadecimal", .{args[1]});
                return null;
            };
        }
        const number: u8 = inline for (.{ zfw.types.proto.tcp, zfw.types.proto.udp, zfw.types.proto.icmp, zfw.types.proto.icmpv6 }) |p| {
            if (std.mem.eql(u8, kind, zfw.types.proto.name(p).?)) break p;
        } else 0;
        if (number == 0 or args.len < 3 or args.len > 4) {
            _ = try c.usage("a packet is: tcp|udp SRC:PORT DST:PORT, icmp|icmpv6 SRC DST, or hex DIGITS", .{});
            return null;
        }
        const ports = number == zfw.types.proto.tcp or number == zfw.types.proto.udp;
        const src = try c.parseEndpoint(args[1], ports) orelse return null;
        const dst = try c.parseEndpoint(args[2], ports) orelse return null;
        if (src[0].family != dst[0].family or (!ports and (src[0].family == .v4) != (number == zfw.types.proto.icmp))) {
            _ = try c.usage("the addresses are of different IP versions, or the wrong one for {s}", .{kind});
            return null;
        }
        var spec: craft.Spec = .{ .protocol = number, .src = src[0], .dst = dst[0], .sport = src[1], .dport = dst[1] };
        if (number == zfw.types.proto.icmpv6) spec.icmp_type = 128;
        if (args.len == 4) {
            if (ports) {
                spec.flags = .{};
                for (args[3]) |b| switch (b) {
                    'S' => spec.flags.syn = true,
                    'A' => spec.flags.ack = true,
                    'F' => spec.flags.fin = true,
                    'R' => spec.flags.rst = true,
                    else => {
                        _ = try c.usage("flags are letters from S A F R", .{});
                        return null;
                    },
                };
            } else spec.icmp_type = zfw.lang.icmpType(src[0].family, args[3]) orelse {
                _ = try c.usage("'{s}' is not an ICMP type", .{args[3]});
                return null;
            };
        }
        return craft.build(spec, buf);
    }

    fn parseEndpoint(c: Cli, s: []const u8, port: bool) !?struct { zfw.Addr, u16 } {
        good: {
            if (!port) return .{ zfw.lang.parseAddr(s) orelse break :good, 0 };
            const colon = std.mem.lastIndexOfScalar(u8, s, ':') orelse break :good;
            var host = s[0..colon];
            if (std.mem.startsWith(u8, host, "[") and std.mem.endsWith(u8, host, "]")) {
                host = host[1 .. host.len - 1];
            } else if (std.mem.indexOfScalar(u8, host, ':') != null) break :good;
            const n = std.fmt.parseInt(u16, s[colon + 1 ..], 10) catch break :good;
            return .{ zfw.lang.parseAddr(host) orelse break :good, n };
        }
        _ = try c.usage("'{s}' is not {s}", .{ s, if (port) "ADDRESS:PORT or [ADDRESS]:PORT" else "an address" });
        return null;
    }

    fn capture(c: Cli, rules: []const u8, args: []const [:0]const u8) !Exit {
        if (args.len < 2 or args.len > 3) return c.usage("explain FILE pcap takes a capture, this host's addresses and maybe a packet number", .{});
        var local: [16]zfw.Addr = undefined;
        var n_local: usize = 0;
        var names = std.mem.splitScalar(u8, args[1], ',');
        while (names.next()) |name| {
            if (n_local == local.len) return c.usage("at most {d} addresses", .{local.len});
            local[n_local] = zfw.lang.parseAddr(name) orelse return c.usage("'{s}' is not an address", .{name});
            n_local += 1;
        }
        const only: ?usize = if (args.len == 3) std.fmt.parseInt(usize, args[2], 10) catch return c.usage("'{s}' is not a number", .{args[2]}) else null;
        const file = try c.read(args[0], 1 << 30) orelse return .trouble;
        var reader = pcap.Reader.init(file) catch return c.usage("{s}: not a pcap file of Ethernet or IP packets", .{args[0]});
        var fw = switch (try c.filterFrom(rules)) {
            .exit => |x| return x,
            .fw => |fw| fw,
        };
        const iface = zfw.Iface.init("pcap").?;
        var number: usize = 0;
        var dropped = false;
        while (reader.next()) |record| {
            number += 1;
            const data = record.ip orelse {
                if (only == null) try c.out.print("{d:>5}  not IP: not judged\n", .{number});
                continue;
            };
            const p = zfw.packet.parse(data, .{ .verify_checksum = false });
            const out = p == .ok and for (local[0..n_local]) |a| {
                if (a.eql(p.ok.src)) break true;
            } else false;
            // Sent packets are often captured before the network card fills their checksums in.
            const meta: zfw.Meta = .{ .direction = if (out) .out else .in, .iface = iface, .now = record.ns, .verify_checksum = !out };
            if (only == number) {
                var trace: zfw.Trace = undefined;
                const d = fw.explain(data, meta, &trace);
                try describe.writeExplanation(fw.rules(), d, &trace, meta, c.out);
                return if (d.accepted()) .ok else .no;
            }
            const d = fw.filter(data, meta);
            dropped = dropped or !d.accepted();
            if (only != null) continue;
            try c.out.print("{d:>5}  {s:<3} ", .{ number, @tagName(meta.direction) });
            if (p == .ok) try describe.writePacket(&p.ok, c.out) else try c.out.writeAll("unreadable");
            try c.out.writeAll("\n       ");
            try describe.writeDecision(fw.rules(), d, c.out);
            try c.out.writeByte('\n');
        }
        if (only != null) return c.usage("the capture has only {d} packets", .{number});
        return if (dropped) .no else .ok;
    }

    fn ask(c: Cli, socket: []const u8, request: []const u8) !Exit {
        if (builtin.os.tag != .linux) return c.usage("a running filter needs Linux", .{});
        const answer = daemon.ask(c.init.arena.allocator(), socket, request) catch |e| {
            try c.err.print("zfw: {s}: {t}\n", .{ socket, e });
            return .trouble;
        };
        // First byte: the exit status, as a digit.
        if (answer.len == 0) return c.usage("{s}: no answer", .{socket});
        const exit: Exit = switch (answer[0]) {
            '0' => .ok,
            '1' => .no,
            else => .trouble,
        };
        try (if (exit == .trouble) c.err else c.out).writeAll(answer[1..]);
        return exit;
    }

    fn run(c: Cli, args: []const [:0]const u8) !Exit {
        if (builtin.os.tag != .linux) return c.usage("run needs Linux", .{});
        if (args.len != 4) return c.usage("run takes two TAP device names, a socket path and a rule file", .{});
        const source = try c.read(args[3], zfw.lang.max_source + 1) orelse return .trouble;
        var report: zfw.Report = .{};
        daemon.run(args[0], args[1], args[2], source, &mem, &report) catch |e| {
            if (e == error.Invalid) {
                try describe.writeProblem(args[3], source, &report, c.err);
                return .no;
            }
            try c.err.print("zfw: run: {t}\n", .{e});
            return .trouble;
        };
        return .ok;
    }
};

pub fn main(init: std.process.Init) !u8 {
    var out: Writer.Allocating = .init(init.gpa);
    defer out.deinit();
    var err: Writer.Allocating = .init(init.gpa);
    defer err.deinit();
    const c: Cli = .{ .init = init, .out = &out.writer, .err = &err.writer };
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const command = if (args.len > 1) args[1] else "";
    const rest = args[@min(args.len, 2)..];
    const exit: Exit = if (std.mem.eql(u8, command, "check"))
        try c.check(rest)
    else if (std.mem.eql(u8, command, "list"))
        try c.list(rest)
    else if (std.mem.eql(u8, command, "explain"))
        try c.explain(rest)
    else if (std.mem.eql(u8, command, "load"))
        try c.load(rest)
    else if (std.mem.eql(u8, command, "run"))
        try c.run(rest)
    else if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) help: {
        try c.out.writeAll(help);
        break :help .ok;
    } else try c.usage("'{s}' is not a command", .{command});
    try std.Io.File.stdout().writeStreamingAll(init.io, out.written());
    try std.Io.File.stderr().writeStreamingAll(init.io, err.written());
    return @intFromEnum(exit);
}
