//! zacme: get certificates and keep them fresh. See README.md.

const std = @import("std");
const acme = @import("zig_acme");
const os = @import("zig_acme_os");
const zerve = @import("zerve");

const usage =
    \\zacme: certificates from an ACME server (RFC 8555)
    \\
    \\  zacme <command> --server URL --dir DIR <solver> [options] CERT...
    \\
    \\CERT is one certificate: its names, separated by commas. It is written to
    \\DIR/<first name>.pem, private key and chain in one file.
    \\
    \\Commands:
    \\  once      get what is missing or due, then exit; for a timer
    \\  force     get every certificate anew, then exit
    \\  run       stay, and renew each certificate when its time comes
    \\
    \\Solver, one of:
    \\  --http PORT       answer http-01 on this port, which must be reached as port 80
    \\  --webroot DIR     answer http-01 with files under DIR, for a web server that runs
    \\  --tls PORT        answer tls-alpn-01 on this port, which must be reached as 443
    \\
    \\Options:
    \\  --agree-terms     agree to the server's terms of service
    \\  --contact MAIL    address for the account; may be repeated
    \\  --ca FILE         trust these roots (PEM) for the ACME server, and no others
    \\  --interval SEC    for once: how often the timer runs (default 86400)
    \\  --eab-kid ID, --eab-key-file FILE    external account binding, base64url key
    \\
    \\Exit status: 0 all certificates are good, 1 some are not, 2 wrong usage.
    \\
;

var stop: std.atomic.Value(bool) = .init(false);
var tokens: os.Tokens = .{};
threadlocal var answer_buf: [acme.limits.max_key_authorization]u8 = undefined;

fn handle(req: *const zerve.Request, res: *zerve.Response) void {
    if (req.method == .GET) if (tokens.answer(req.path, &answer_buf)) |body| {
        res.content_type = "application/octet-stream";
        res.body = body;
        return;
    };
    res.notFound();
}

fn log(line: []const u8) void {
    std.debug.print("zacme: {s}\n", .{line});
}

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    stop.store(true, .release);
}

const Solve = union(enum) { http: u16, tls: u16, webroot: []const u8 };

const Args = struct {
    command: enum { once, force, run },
    server: []const u8 = "",
    dir: []const u8 = "",
    solve: ?Solve = null,
    agree: bool = false,
    contacts: std.ArrayList([]const u8) = .empty,
    ca: ?[]const u8 = null,
    interval: u64 = 86400,
    eab_kid: ?[]const u8 = null,
    eab_key_file: ?[]const u8 = null,
    certificates: std.ArrayList([]const []const u8) = .empty,
};

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zacme: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

fn parseArgs(a: std.mem.Allocator, raw: std.process.Args) !Args {
    var it = try raw.iterateAllocator(a);
    _ = it.next();
    const command = it.next() orelse {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    };
    var args: Args = .{ .command = std.meta.stringToEnum(@FieldType(Args, "command"), command) orelse {
        std.debug.print("{s}", .{usage});
        std.process.exit(if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "help")) 0 else 2);
    } };
    while (it.next()) |arg| {
        if (!std.mem.startsWith(u8, arg, "--")) {
            var names: std.ArrayList([]const u8) = .empty;
            var parts = std.mem.splitScalar(u8, arg, ',');
            while (parts.next()) |p| {
                const name = try std.ascii.allocLowerString(a, p);
                acme.names.check(name) catch |e| fail("{s}: {s}", .{ p, @errorName(e) });
                try names.append(a, name);
            }
            try args.certificates.append(a, names.items);
            continue;
        }
        if (std.mem.eql(u8, arg, "--agree-terms")) {
            args.agree = true;
            continue;
        }
        const v = it.next() orelse fail("{s} needs a value", .{arg});
        if (std.mem.eql(u8, arg, "--server")) {
            args.server = v;
        } else if (std.mem.eql(u8, arg, "--dir")) {
            args.dir = v;
        } else if (std.mem.eql(u8, arg, "--ca")) {
            args.ca = v;
        } else if (std.mem.eql(u8, arg, "--contact")) {
            try args.contacts.append(a, if (std.mem.startsWith(u8, v, "mailto:")) v else try std.mem.concat(a, u8, &.{ "mailto:", v }));
        } else if (std.mem.eql(u8, arg, "--interval")) {
            args.interval = std.fmt.parseInt(u64, v, 10) catch fail("--interval: not a number", .{});
        } else if (std.mem.eql(u8, arg, "--eab-kid")) {
            args.eab_kid = v;
        } else if (std.mem.eql(u8, arg, "--eab-key-file")) {
            args.eab_key_file = v;
        } else {
            const port = std.fmt.parseInt(u16, v, 10) catch 0;
            const next: Solve = if (std.mem.eql(u8, arg, "--webroot")) .{ .webroot = v } //
                else if (std.mem.eql(u8, arg, "--http")) .{ .http = port } //
                else if (std.mem.eql(u8, arg, "--tls")) .{ .tls = port } //
                else fail("unknown option {s}", .{arg});
            if (args.solve != null) fail("only one of --http, --webroot and --tls", .{});
            if (next != .webroot and port == 0) fail("{s}: not a port", .{arg});
            args.solve = next;
        }
    }
    if (args.server.len == 0) fail("--server is needed: the directory URL of the ACME server", .{});
    if (args.dir.len == 0) fail("--dir is needed", .{});
    if (args.solve == null) fail("one of --http, --webroot and --tls is needed", .{});
    if (args.certificates.items.len == 0) fail("no certificate named", .{});
    if ((args.eab_kid == null) != (args.eab_key_file == null)) fail("--eab-kid and --eab-key-file go together", .{});
    return args;
}

/// A listener that takes connections before the server is told to look at it.
const Probe = struct {
    io: std.Io,
    port: u16,

    fn wait(ctx: ?*anyopaque) error{PresentFailed}!void {
        const p: *Probe = @ptrCast(@alignCast(ctx.?));
        for (0..60) |_| {
            const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(p.port) };
            if (address.connect(p.io, .{ .mode = .stream })) |s| {
                s.close(p.io);
                return;
            } else |_| std.Io.sleep(p.io, .fromMilliseconds(50), .awake) catch return error.PresentFailed;
        }
        log("the port for challenges cannot be opened");
        return error.PresentFailed;
    }
};

fn serve(server: *zerve.Server) void {
    server.run() catch |e| std.debug.print("zacme: the listener failed: {s}\n", .{@errorName(e)});
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = std.heap.smp_allocator;
    const io = init.io;
    const a = init.arena.allocator();
    const args = try parseArgs(a, init.minimal.args);

    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);

    const cwd = std.Io.Dir.cwd();
    const roots = if (args.ca) |path| try cwd.readFileAlloc(io, path, a, .limited(acme.tls.credentials.max_bundle_len)) else null;
    const eab: ?acme.ExternalAccount = if (args.eab_kid) |kid| .{ .kid = kid, .hmac_key = key: {
        const text = std.mem.trim(u8, try cwd.readFileAlloc(io, args.eab_key_file.?, a, .limited(4096)), " \t\r\n=");
        const decoder = std.base64.url_safe_no_pad.Decoder;
        const key = try a.alloc(u8, decoder.calcSizeForSlice(text) catch fail("--eab-key-file: not base64url", .{}));
        decoder.decode(key, text) catch fail("--eab-key-file: not base64url", .{});
        break :key key;
    } } else null;

    var store = os.Store.open(io, args.dir) catch |e| fail("{s}: {s}", .{ args.dir, @errorName(e) });
    defer store.close();
    var account_key = try store.accountKey(gpa, acme.tls.system.entropy);
    defer acme.keys.wipe(&account_key);
    var transport: os.Transport = try .init(gpa, io, roots);
    defer transport.deinit();
    transport.stop = &stop;

    // The solvers. The listeners stay up while the program runs.
    var live: zerve.LiveTls = try .init(gpa, .{ .entropy = acme.tls.system.entropy, .credentials = &.{}, .strict_sni = true });
    defer live.deinit();
    var probe: Probe = .{ .io = io, .port = 0 };
    var front: os.Front = .{ .live = &live, .entropy = acme.tls.system.entropy, .io = io, .gpa = gpa, .ready = .{ .ctx = &probe, .waitFn = Probe.wait } };
    defer front.deinit();
    var webroot: os.Webroot = undefined;
    var server: ?zerve.Server = null;
    const solver: acme.Solver = switch (args.solve.?) {
        .webroot => |path| solver: {
            webroot = .{ .io = io, .root = cwd.openDir(io, path, .{}) catch |e| fail("{s}: {s}", .{ path, @errorName(e) }) };
            break :solver webroot.solver();
        },
        .http => |port| solver: {
            probe.port = port;
            tokens.ready = .{ .ctx = &probe, .waitFn = Probe.wait };
            server = .init(.{ .port = port, .workers = 1, .max_connections = 64 }, handle);
            break :solver tokens.solver();
        },
        .tls => |port| solver: {
            probe.port = port;
            server = .init(.{ .port = port, .workers = 1, .max_connections = 64, .live_tls = &live }, handle);
            break :solver front.solver();
        },
    };
    const thread = if (server) |*s| try std.Thread.spawn(.{}, serve, .{s}) else null;
    defer if (thread) |t| {
        server.?.stop();
        t.join();
    };

    var manager: os.Manager = .{
        .gpa = gpa,
        .store = &store,
        .transport = &transport,
        .account_key = &account_key,
        .options = .{ .directory_url = args.server, .contact = args.contacts.items, .terms_agreed = args.agree, .external_account = eab },
        .solver = solver,
        .certificates = args.certificates.items,
        .log = log,
    };
    if (args.command == .run) {
        try manager.run();
        return 0;
    }
    const r = manager.pass(.{ .force = args.command == .force, .interval = args.interval }) catch |e| switch (e) {
        error.Canceled => return 1,
        error.OutOfMemory => return e,
    };
    std.debug.print("zacme: {d} new, {d} failed\n", .{ r.renewed, r.failed });
    return if (r.failed == 0) 0 else 1;
}
