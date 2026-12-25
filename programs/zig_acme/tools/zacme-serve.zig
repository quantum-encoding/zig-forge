//! A small web server that gets its own certificate: zerve on an HTTP and an HTTPS port, with
//! zig_acme in the same process. It shows how the pieces go together, and tools/pebble.py uses
//! it to renew certificates under load.
//!
//!     zacme-serve --server URL --dir DIR --http PORT --https PORT [--ca FILE] [--tls-alpn]
//!                 [--force-every SEC] --agree-terms NAME...
//!
//! All names go into one certificate.

const std = @import("std");
const acme = @import("zig_acme");
const os = @import("zig_acme_os");
const zerve = @import("zerve");

var stop: std.atomic.Value(bool) = .init(false);
var tokens: os.Tokens = .{};
threadlocal var buf: [acme.limits.max_key_authorization]u8 = undefined;

/// Port 80: answers to challenges, and nothing else.
fn plain(req: *const zerve.Request, res: *zerve.Response) void {
    if (req.method == .GET) if (tokens.answer(req.path, &buf)) |body| {
        res.content_type = "application/octet-stream";
        res.body = body;
        return;
    };
    res.notFound();
}

fn secure(req: *const zerve.Request, res: *zerve.Response) void {
    if (req.pathEquals("/")) res.text("hello over TLS\n") else res.notFound();
}

fn log(line: []const u8) void {
    std.debug.print("zacme-serve: {s}\n", .{line});
}

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    stop.store(true, .release);
}

fn serve(s: *zerve.Server) void {
    s.run() catch |e| std.debug.print("zacme-serve: listener: {s}\n", .{@errorName(e)});
}

const Site = struct {
    store: *os.Store,
    front: *os.Front,
    gpa: std.mem.Allocator,

    /// Serve what the store has; the certificate from before a restart, or a renewed one.
    fn load(ctx: ?*anyopaque, name: []const u8) void {
        const s: *Site = @ptrCast(@alignCast(ctx.?));
        s.tryLoad(name) catch |e| std.debug.print("zacme-serve: {s} not loaded: {s}\n", .{ name, @errorName(e) });
    }

    fn tryLoad(s: *Site, name: []const u8) !void {
        const text = try s.store.readCertificate(s.gpa, name) orelse return;
        defer os.Store.free(s.gpa, text);
        try s.front.setCertificates(&.{text});
        std.debug.print("zacme-serve: serving {s}\n", .{name});
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const io = init.io;
    const a = init.arena.allocator();
    var server_url: []const u8 = "";
    var dir: []const u8 = "";
    var ca: ?[]const u8 = null;
    var http_port: u16 = 0;
    var https_port: u16 = 0;
    var alpn = false;
    var agree = false;
    var every: u64 = 0;
    var names: std.ArrayList([]const u8) = .empty;
    var it = try init.minimal.args.iterateAllocator(a);
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--tls-alpn")) {
            alpn = true;
        } else if (std.mem.eql(u8, arg, "--agree-terms")) {
            agree = true;
        } else if (!std.mem.startsWith(u8, arg, "--")) {
            try names.append(a, arg);
        } else {
            const v = it.next() orelse return error.MissingValue;
            if (std.mem.eql(u8, arg, "--server")) server_url = v //
            else if (std.mem.eql(u8, arg, "--dir")) dir = v //
            else if (std.mem.eql(u8, arg, "--ca")) ca = v //
            else if (std.mem.eql(u8, arg, "--http")) http_port = try std.fmt.parseInt(u16, v, 10) //
            else if (std.mem.eql(u8, arg, "--https")) https_port = try std.fmt.parseInt(u16, v, 10) //
            else if (std.mem.eql(u8, arg, "--force-every")) every = try std.fmt.parseInt(u64, v, 10) //
            else return error.UnknownOption;
        }
    }
    if (names.items.len == 0 or server_url.len == 0 or dir.len == 0 or https_port == 0) return error.Usage;

    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);

    var store: os.Store = try .open(io, dir);
    defer store.close();
    var key = try store.accountKey(gpa, acme.tls.system.entropy);
    defer acme.keys.wipe(&key);
    const roots = if (ca) |path| try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) else null;
    var transport: os.Transport = try .init(gpa, io, roots);
    defer transport.deinit();
    transport.stop = &stop;

    var ring: zerve.tls.tickets.Keyring = .{ .current = .generate(acme.tls.system.entropy) };
    var live: zerve.LiveTls = try .init(gpa, .{
        .entropy = acme.tls.system.entropy,
        .clock = acme.tls.system.clock,
        .credentials = &.{},
        .alpn = &.{"http/1.1"},
        .ticket_keys = &ring,
    });
    defer live.deinit();
    var front: os.Front = .{ .live = &live, .entropy = acme.tls.system.entropy, .io = io, .gpa = gpa };
    defer front.deinit();
    var site: Site = .{ .store = &store, .front = &front, .gpa = gpa };
    Site.load(&site, names.items[0]);

    var https: zerve.Server = .init(.{ .port = https_port, .workers = 2, .live_tls = &live }, secure);
    const https_thread = try std.Thread.spawn(.{}, serve, .{&https});
    defer {
        https.stop();
        https_thread.join();
    }
    var http: zerve.Server = .init(.{ .port = http_port, .workers = 1 }, plain);
    const http_thread = if (http_port != 0) try std.Thread.spawn(.{}, serve, .{&http}) else null;
    defer if (http_thread) |t| {
        http.stop();
        t.join();
    };

    var manager: os.Manager = .{
        .gpa = gpa,
        .store = &store,
        .transport = &transport,
        .account_key = &key,
        .options = .{ .directory_url = server_url, .terms_agreed = agree },
        .solver = if (alpn) front.solver() else tokens.solver(),
        .certificates = &.{names.items},
        .changed = .{ .ctx = &site, .func = Site.load },
        .log = log,
    };
    if (every == 0) return manager.run();
    const env = transport.env();
    while (true) {
        _ = manager.pass(.{ .force = true }) catch return;
        env.waitFn(env.ctx, every * 1000) catch return;
    }
}
