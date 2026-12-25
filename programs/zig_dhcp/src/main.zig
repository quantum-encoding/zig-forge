//! zdhcp: the DHCP client and server as a program.

const std = @import("std");
const builtin = @import("builtin");
const dhcp = @import("zig_dhcp");
const config = @import("config.zig");
const on_linux = builtin.os.tag == .linux;
const daemon = if (on_linux) @import("daemon.zig") else struct {};

const usage =
    \\usage: zdhcp client INTERFACE [option...]   get an address and keep it (Linux)
    \\       zdhcp server FILE                    serve addresses (Linux)
    \\       zdhcp check FILE                     check a server's configuration
    \\       zdhcp leases FILE                    list the leases in a lease file
    \\
    \\client options:
    \\  --once              stop after the first lease, leaving it configured
    \\  --timeout SECONDS   with --once: fail when there is no lease by then
    \\  --no-configure      do not touch the interface; print and run the script only
    \\  --release           give the address back when stopped
    \\  --state FILE        remember the address, and ask for it at the next start
    \\  --resolv FILE       write name servers there, in the form of resolv.conf
    \\  --script PROGRAM    run it with the event as its argument, settings in ZDHCP_*
    \\  --hostname NAME     name to give the server
    \\  --anonymous         send nothing that identifies this machine (RFC 7844)
    \\  --no-routes         take only the default route, no others
    \\  --no-probe          use the address without looking whether it is in use
    \\  --server ADDRESS    listen only to this server
    \\  --metric N          metric of the routes (default 1024)
    \\
;

pub fn refuse(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zdhcp: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    _ = args.next();
    const command = args.next() orelse "";
    if (std.mem.eql(u8, command, "client")) {
        if (!on_linux) refuse("the client runs on Linux only", .{});
        const name = args.next() orelse refuse("client needs an interface", .{});
        try daemon.client(a, name, try clientOptions(&args));
    } else if (std.mem.eql(u8, command, "server")) {
        if (!on_linux) refuse("the server runs on Linux only", .{});
        try daemon.server(a, load(init, a, args.next()));
    } else if (std.mem.eql(u8, command, "check")) {
        const c = load(init, a, args.next());
        var none: Nothing = .{};
        var s = dhcp.Server.init(a, .{ .subnets = c.subnets, .seed = @splat(0), .now = 0, .storage = none.storage() }, &none) catch |e| refuse("{t}", .{e});
        s.deinit(a);
    } else if (std.mem.eql(u8, command, "leases")) {
        try leases(init, a, args.next() orelse refuse("leases needs a file", .{}));
    } else if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        try std.Io.File.stdout().writeStreamingAll(init.io, usage);
    } else {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    }
}

pub const ClientOptions = struct {
    once: bool = false,
    timeout: ?u32 = null,
    configure: bool = true,
    release: bool = false,
    state: ?[]const u8 = null,
    resolv: ?[]const u8 = null,
    script: ?[]const u8 = null,
    host_name: ?[]const u8 = null,
    anonymous: bool = false,
    static_routes: bool = true,
    probe: bool = true,
    server: ?dhcp.ip4.Address = null,
    metric: u32 = 1024,
};

fn clientOptions(args: *std.process.Args.Iterator) !ClientOptions {
    var o: ClientOptions = .{};
    while (args.next()) |arg| {
        const is = struct {
            a: []const u8,
            fn is(s: @This(), b: []const u8) bool {
                return std.mem.eql(u8, s.a, b);
            }
        }{ .a = arg };
        if (is.is("--once")) {
            o.once = true;
        } else if (is.is("--no-configure")) {
            o.configure = false;
        } else if (is.is("--release")) {
            o.release = true;
        } else if (is.is("--anonymous")) {
            o.anonymous = true;
        } else if (is.is("--no-routes")) {
            o.static_routes = false;
        } else if (is.is("--no-probe")) {
            o.probe = false;
        } else {
            const v = args.next() orelse refuse("unknown option, or no value: {s}", .{arg});
            if (is.is("--timeout")) {
                o.timeout = std.fmt.parseInt(u32, v, 10) catch refuse("not a number: {s}", .{v});
            } else if (is.is("--metric")) {
                o.metric = std.fmt.parseInt(u32, v, 10) catch refuse("not a number: {s}", .{v});
            } else if (is.is("--state")) {
                o.state = v;
            } else if (is.is("--resolv")) {
                o.resolv = v;
            } else if (is.is("--script")) {
                o.script = v;
            } else if (is.is("--hostname")) {
                o.host_name = v;
            } else if (is.is("--server")) {
                o.server = dhcp.ip4.Address.parse(v) catch refuse("not an address: {s}", .{v});
            } else refuse("unknown option: {s}", .{arg});
        }
    }
    return o;
}

fn load(init: std.process.Init, a: std.mem.Allocator, path: ?[]const u8) config.Config {
    const p = path orelse refuse("a configuration file is needed", .{});
    const text = std.Io.Dir.cwd().readFileAlloc(init.io, p, a, .limited(1 << 20)) catch |e| refuse("{s}: {t}", .{ p, e });
    var fault: config.Fault = .{};
    return config.parse(a, text, &fault) catch |e| switch (e) {
        error.OutOfMemory => refuse("out of memory", .{}),
        error.BadConfig => refuse("{s}: {s}: bad or missing: {s}", .{ p, fault.where, fault.key }),
    };
}

/// An empty journal that keeps nothing.
const Nothing = struct {
    pub fn next(_: *Nothing) error{}!?*const [dhcp.journal.record_len]u8 {
        return null;
    }
    fn storage(n: *Nothing) dhcp.journal.Storage {
        return .{ .ctx = n, .vtable = &.{ .append = put, .begin = end, .add = put, .commit = end } };
    }
    fn put(_: *anyopaque, _: []const u8) dhcp.journal.Error!void {}
    fn end(_: *anyopaque) dhcp.journal.Error!void {}
};

fn leases(init: std.process.Init, a: std.mem.Allocator, path: []const u8) !void {
    const bytes = std.Io.Dir.cwd().readFileAlloc(init.io, path, a, .limited(1 << 28)) catch |e| refuse("{s}: {t}", .{ path, e });
    // The last record of an address counts.
    var last: std.AutoHashMap([16]u8, dhcp.journal.Record) = .init(a);
    var order: std.ArrayList([16]u8) = .empty;
    var at: usize = 0;
    while (bytes.len - at >= dhcp.journal.record_len) : (at += dhcp.journal.record_len) {
        const r = dhcp.journal.Record.decode(bytes[at..][0..dhcp.journal.record_len]) orelse continue;
        const e = try last.getOrPut(r.address);
        if (!e.found_existing) try order.append(a, r.address);
        e.value_ptr.* = r;
    }
    std.mem.sort([16]u8, order.items, {}, struct {
        fn less(_: void, x: [16]u8, y: [16]u8) bool {
            return std.mem.lessThan(u8, &x, &y);
        }
    }.less);
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    for (order.items) |k| {
        const r = last.get(k).?;
        const address = dhcp.server.fromMapped(r.address) orelse continue;
        // Names in the file were checked when they came in, but the file may be damaged.
        const name = if (dhcp.text.valid(r.name())) r.name() else "-";
        try w.print("{f}\t{t}\t{d}\t{s}\t{s}\n", .{ address, r.state, r.until, dhcp.ip4.macText(r.mac), name });
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, out.written());
}
