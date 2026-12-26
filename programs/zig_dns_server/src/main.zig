//! dns-server: the command line of the authoritative server.

const std = @import("std");
const dns = @import("dns");

const Server = dns.Server;
const ZoneStore = dns.ZoneStore;

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;

    var args = try parseArgs(allocator, init);
    defer args.deinit();

    if (args.show_help) {
        printHelp();
        return;
    }

    // Initialize zone store
    var zones = ZoneStore.init(allocator);
    defer zones.deinit();

    for (args.zone_files.items) |path| {
        var line: usize = 0;
        zones.loadFile(init.io, path, .{}, &line) catch |err| {
            if (line != 0) std.debug.print("{s}:{d}: {t}\n", .{ path, line, err }) else std.debug.print("{s}: {t}\n", .{ path, err });
            std.process.exit(1);
        };
        const zone = &zones.zones.items[zones.zones.items.len - 1];
        var buf: [256]u8 = undefined;
        std.debug.print("{s}: zone {s}, {d} records\n", .{ path, zone.origin.toString(&buf), zone.records.items.len });
    }
    if (zones.zones.items.len == 0) std.debug.print("No zones: every query will be refused\n", .{});

    const bind_addr = args.bind_address;
    var server = Server.init(allocator, &zones, .{
        .listen_addr = bind_addr,
        .port = args.port,
        .tcp_port = if (args.enable_tcp) args.port else 0,
        .rate_limit = args.rate_limit,
    });
    defer server.deinit();

    // Set up signal handlers for graceful shutdown
    setupSignalHandlers(&server);

    // Start server
    server.start() catch |err| {
        std.debug.print("Server start error: {}\n", .{err});
        return err;
    };

    std.debug.print("DNS on {s} port {d}\n", .{ bind_addr, args.port });

    var dot: DoT = undefined;
    if (args.enable_dot) {
        dot.start(init, args, bind_addr, &server.handler) catch |err| {
            std.debug.print("DNS over TLS did not start: {}\n", .{err});
            return err;
        };
        std.debug.print("DNS over TLS on port {d}\n", .{args.dot_port});
    }
    defer if (args.enable_dot) dot.stop();

    // Run event loop (blocking)
    server.run() catch |err| {
        std.debug.print("Server run error: {}\n", .{err});
        return err;
    };
}

/// The DNS over TLS listener and what it owns. Not to be moved once started.
const DoT = struct {
    credentials: [1]dns.tls.Credential,
    ring: dns.tls.tickets.Keyring,
    config: dns.tls.Config,
    server: dns.DoTServer,
    thread: std.Thread,

    fn start(self: *DoT, init: std.process.Init, args: Args, listen_addr: []const u8, handler: *const dns.server.QueryHandler) !void {
        const a = init.arena.allocator();
        const cwd = std.Io.Dir.cwd();
        const limit: std.Io.Limit = .limited(dns.tls.credentials.max_pem_len);
        const cert = args.tls_cert orelse return error.TlsCertRequired;
        const key = args.tls_key orelse return error.TlsKeyRequired;
        self.credentials[0] = try .fromPem(a, try cwd.readFileAlloc(init.io, cert, a, limit), try cwd.readFileAlloc(init.io, key, a, limit));
        self.ring = .{ .current = .generate(dns.tls.system.entropy) };
        self.config = .{
            .entropy = dns.tls.system.entropy,
            .clock = dns.tls.system.clock,
            .credentials = &self.credentials,
            .alpn = &dns.transport.dot.alpn,
            .ticket_keys = &self.ring,
        };
        self.server = .init(std.heap.c_allocator, .{ .listen_addr = listen_addr, .port = args.dot_port, .tls = &self.config }, handler);
        try self.server.start();
        errdefer self.server.deinit();
        self.thread = try std.Thread.spawn(.{}, dns.DoTServer.run, .{&self.server});
    }

    fn stop(self: *DoT) void {
        self.server.stop();
        self.thread.join();
        self.server.deinit();
    }
};

const Args = struct {
    zone_files: std.ArrayListUnmanaged([]const u8) = .empty,
    allocator: std.mem.Allocator = undefined,
    port: u16 = 53,
    bind_address: []const u8 = "0.0.0.0",
    rate_limit: u32 = 100,
    enable_tcp: bool = true,
    enable_dot: bool = false,
    dot_port: u16 = 853,
    tls_cert: ?[]const u8 = null,
    tls_key: ?[]const u8 = null,
    show_help: bool = false,

    fn deinit(self: *Args) void {
        self.zone_files.deinit(self.allocator);
    }
};

fn parseArgs(allocator: std.mem.Allocator, init: std.process.Init) !Args {
    var args = Args{
        .zone_files = .empty,
        .allocator = allocator,
    };

    // Collect args into array for indexed access
    var args_list: std.ArrayListUnmanaged([]const u8) = .empty;
    defer args_list.deinit(allocator);
    var args_iter = std.process.Args.Iterator.init(init.minimal.args);
    while (args_iter.next()) |arg| {
        try args_list.append(allocator, arg);
    }
    const argv = args_list.items;

    // Skip program name (start at index 1)
    var i: usize = 1;

    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (is(arg, "-h", "--help")) {
            args.show_help = true;
            return args;
        } else if (is(arg, "--no-tcp", "")) {
            args.enable_tcp = false;
        } else if (is(arg, "--dot", "")) {
            args.enable_dot = true;
        } else {
            const known = is(arg, "-z", "--zone") or is(arg, "-p", "--port") or is(arg, "-b", "--bind") or is(arg, "--rate-limit", "") or
                is(arg, "--dot-port", "") or is(arg, "--tls-cert", "") or is(arg, "--tls-key", "");
            if (!known) fail("unknown option", arg);
            i += 1;
            if (i == argv.len) fail("no value for", arg);
            const value = argv[i];
            if (is(arg, "-z", "--zone")) {
                try args.zone_files.append(allocator, value);
            } else if (is(arg, "-b", "--bind")) {
                _ = dns.server.srv.parseAddr(value, 0) catch fail("not an IPv4 address:", value);
                args.bind_address = value;
            } else if (is(arg, "--tls-cert", "")) {
                args.tls_cert = value;
            } else if (is(arg, "--tls-key", "")) {
                args.tls_key = value;
            } else if (is(arg, "--rate-limit", "")) {
                args.rate_limit = std.fmt.parseInt(u32, value, 10) catch fail("not a number:", value);
            } else {
                const port = std.fmt.parseInt(u16, value, 10) catch 0;
                if (port == 0) fail("not a port:", value);
                if (is(arg, "--dot-port", "")) args.dot_port = port else args.port = port;
            }
        }
    }

    return args;
}

fn is(arg: []const u8, short: []const u8, long: []const u8) bool {
    return std.mem.eql(u8, arg, short) or (long.len != 0 and std.mem.eql(u8, arg, long));
}

fn fail(what: []const u8, arg: []const u8) noreturn {
    std.debug.print("{s} {s} (--help lists the options)\n", .{ what, arg });
    std.process.exit(2);
}

fn printHelp() void {
    std.debug.print(
        \\dns-server: answers for the zones it is given
        \\
        \\  -z, --zone <file>       A zone file (may be repeated)
        \\  -b, --bind <address>    IPv4 address (default 0.0.0.0)
        \\  -p, --port <port>       UDP and TCP port (default 53)
        \\  --no-tcp                UDP only
        \\  --rate-limit <n>        UDP answers a second to one /24 (default 100, 0 is no limit)
        \\  --dot                   DNS over TLS 1.3
        \\  --dot-port <port>       Its port (default 853)
        \\  --tls-cert <file>       Certificate chain, PEM, Ed25519 or P-256
        \\  --tls-key <file>        Its private key, PEM
        \\  -h, --help
        \\
        \\Zone files are those of RFC 1035, without $INCLUDE. One with an error is refused.
        \\
    , .{});
}

fn setupSignalHandlers(server: *Server) void {
    // Store server pointer for signal handler
    signal_server = server;

    // Set up SIGINT and SIGTERM handlers
    const sigint_action = std.posix.Sigaction{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };

    std.posix.sigaction(std.posix.SIG.INT, &sigint_action, null);
    std.posix.sigaction(std.posix.SIG.TERM, &sigint_action, null);
}

var signal_server: ?*Server = null;

fn handleSignal(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    if (signal_server) |server| {
        server.stop();
    }
}
