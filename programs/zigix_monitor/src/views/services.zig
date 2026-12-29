//! Services by the ports they are known to have, from /proc/net/tcp and udp.

const std = @import("std");
const tui = @import("zig_tui");
const theme = @import("../theme.zig");
const collect = @import("../collect.zig");

const Buffer = tui.Buffer;
const Rect = tui.Rect;

const ServiceDef = struct {
    name: []const u8,
    port: u16,
    proto: []const u8,
    description: []const u8,
};

const known_services = [_]ServiceDef{
    .{ .name = "zhttpd", .port = 80, .proto = "TCP", .description = "HTTP Server" },
    .{ .name = "dns-server", .port = 53, .proto = "UDP", .description = "DNS Resolver" },
    .{ .name = "kv-store", .port = 6379, .proto = "TCP", .description = "Distributed KV (Raft)" },
    .{ .name = "reverse-proxy", .port = 8080, .proto = "TCP", .description = "Reverse Proxy" },
    .{ .name = "ssh", .port = 22, .proto = "TCP", .description = "Secure Shell" },
};

var listening_ports: [65536]bool = @splat(false);
/// Whether this system tells of open ports at all.
var known: bool = false;

/// `scratch` is emptied.
pub fn refresh(scratch: *std.heap.ArenaAllocator) void {
    const a = scratch.allocator();
    defer _ = scratch.reset(.retain_capacity);
    @memset(&listening_ports, false);
    known = false;
    for ([_][]const u8{ "/proc/net/tcp", "/proc/net/tcp6" }) |path| if (collect.readFile(a, path)) |text| {
        parseTcpPorts(text);
        known = true;
    };
    if (collect.readFile(a, "/proc/net/udp")) |text| parseUdpPorts(text);
}

fn parseTcpPorts(data: []const u8) void {
    var lines = std.mem.splitScalar(u8, data, '\n');
    _ = lines.next(); // Skip header

    while (lines.next()) |line| {
        if (line.len < 20) continue;
        // Fields: sl local_address rem_address st ...
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        _ = it.next(); // sl
        const local = it.next() orelse continue; // local_address
        _ = it.next(); // rem_address
        const state = it.next() orelse continue; // st

        // State 0A = LISTEN
        if (!std.mem.eql(u8, state, "0A")) continue;

        // local_address format: "00000000:XXXX" or "0000...0000:XXXX"
        if (std.mem.lastIndexOfScalar(u8, local, ':')) |colon| {
            const port_hex = local[colon + 1 ..];
            const port = std.fmt.parseInt(u16, port_hex, 16) catch continue;
            listening_ports[port] = true;
        }
    }
}

fn parseUdpPorts(data: []const u8) void {
    var lines = std.mem.splitScalar(u8, data, '\n');
    _ = lines.next(); // Skip header

    while (lines.next()) |line| {
        if (line.len < 20) continue;
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        _ = it.next(); // sl
        const local = it.next() orelse continue;
        // UDP: state 07 = CLOSE, but any bound port counts
        if (std.mem.lastIndexOfScalar(u8, local, ':')) |colon| {
            const port_hex = local[colon + 1 ..];
            const port = std.fmt.parseInt(u16, port_hex, 16) catch continue;
            if (port > 0) listening_ports[port] = true;
        }
    }
}

pub fn render(b: *Buffer, r: Rect) void {
    if (!known) {
        const n = b.writeStr(r.x, r.y, "Services", theme.strong);
        _ = b.writeStr(r.x + n + 2, r.y, "Open ports are not told by this system", theme.text);
        return;
    }
    const at = [_]u16{ 0, 16, 26, 33, 42 };
    for ([_][]const u8{ "Service", "Status", "Port", "Protocol", "Description" }, at) |t, x| {
        if (x < r.width) _ = b.writeTruncated(r.x + x, r.y, r.width - x, t, theme.faint);
    }
    for (known_services, 1..) |svc, i| {
        if (i >= r.height) return;
        const y: u16 = @intCast(r.y + i);
        const on = listening_ports[svc.port];
        var n: [8]u8 = undefined;
        for ([_][]const u8{ svc.name, if (on) "Running" else "Stopped", std.fmt.bufPrint(&n, "{d}", .{svc.port}) catch "", svc.proto, svc.description }, at, 0..) |t, x, k| {
            if (x < r.width) _ = b.writeTruncated(r.x + x, y, r.width - x, t, if (k == 1 and on) theme.strong else if (k > 2 or k == 1) theme.faint else theme.text);
        }
    }
}

// ---------------------------------------------------------------------------
// Tests. Fixture is real /proc/net/tcp text (kernel format): state 0A = LISTEN,
// state 01 = ESTABLISHED; local_address is "HEXADDR:HEXPORT".
// ---------------------------------------------------------------------------
const testing = std.testing;

test "parseTcpPorts marks only LISTEN ports" {
    @memset(&listening_ports, false);

    // Header + a LISTEN on :22 (0016) and :80 (0050), and an ESTABLISHED on
    // :8080 (1F90) which must NOT be reported as listening.
    const fixture =
        "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n" ++
        "   0: 00000000:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 100 1 0000 100\n" ++
        "   1: 00000000:0050 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 101 1 0000 100\n" ++
        "   2: 0100007F:1F90 0100007F:C000 01 00000000:00000000 00:00000000 00000000  1000        0 102 1 0000 100\n";

    parseTcpPorts(fixture);

    try testing.expect(listening_ports[22]); // 0x0016 LISTEN
    try testing.expect(listening_ports[80]); // 0x0050 LISTEN
    try testing.expect(!listening_ports[8080]); // 0x1F90 ESTABLISHED, not LISTEN
    try testing.expect(!listening_ports[443]); // never present

    @memset(&listening_ports, false);
}
