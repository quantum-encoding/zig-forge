// zerve benchmark binary — serves the Anton Putra `GET /api/devices` endpoint
// the Rust/Actix vs Zig/Zap vs Go comparison hammers, so zerve's evented core
// can be measured on the same wire as Zap.
//
//   zig build run            # listen on 0.0.0.0:8080, workers = CPU count
//   zig build run -- 9000    # override the port
//   zig build run -- 9443 --cert chain.pem --key key.pem    # HTTPS, TLS 1.3 only
//
// The handler is allocation-free: it returns a static JSON body. All the work
// is in the server core (accept → parse → dispatch → write → keep-alive).

const std = @import("std");
const zerve = @import("zerve");

// A small fixed device list, matching the shape the benchmark expects.
const DEVICES_JSON =
    \\[{"id":1,"name":"device-1","type":"sensor","status":"online"},
++
    \\{"id":2,"name":"device-2","type":"actuator","status":"online"},
++
    \\{"id":3,"name":"device-3","type":"gateway","status":"offline"}]
;

fn handle(req: *const zerve.Request, res: *zerve.Response) void {
    if (req.method == .GET and req.pathEquals("/api/devices")) {
        res.json(DEVICES_JSON);
    } else if (req.method == .GET and req.pathEquals("/healthz")) {
        res.text("ok");
    } else {
        res.notFound();
    }
}

/// Renewed certificates are picked up within a second or two.
fn watch(files: *zerve.TlsFiles) void {
    var last: ?anyerror = null;
    while (true) {
        std.Io.sleep(files.io, .fromSeconds(1), .awake) catch return;
        if (files.poll()) |changed| {
            if (changed) std.debug.print("zerve: new certificate loaded\n", .{});
            last = null;
        } else |err| {
            const e: anyerror = err;
            if (last == null or last.? != e) std.debug.print("zerve: certificate not loaded, the old one stays: {s}\n", .{@errorName(e)});
            last = e;
        }
    }
}

pub fn main(init: std.process.Init) !void {
    var port: u16 = 8080;
    var cert_path: ?[]const u8 = null;
    var key_path: ?[]const u8 = null;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next(); // exe name
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--cert")) {
            cert_path = args.next() orelse return error.MissingValue;
        } else if (std.mem.eql(u8, arg, "--key")) {
            key_path = args.next() orelse return error.MissingValue;
        } else port = std.fmt.parseInt(u16, arg, 10) catch 8080;
    }
    // Half a TLS configuration must never turn into plain HTTP.
    if ((cert_path == null) != (key_path == null)) return error.CertAndKeyGoTogether;

    var config: zerve.Config = .{ .port = port };
    var ring: zerve.tls.tickets.Keyring = .{ .current = .generate(zerve.tls.system.entropy) };
    var live: zerve.LiveTls = undefined;
    var files: zerve.TlsFiles = undefined;
    if (cert_path) |path| {
        live = try .init(std.heap.smp_allocator, .{
            .entropy = zerve.tls.system.entropy,
            .clock = zerve.tls.system.clock,
            .credentials = &.{},
            .alpn = &.{"http/1.1"},
            .ticket_keys = &ring,
        });
        files = .{ .live = &live, .io = init.io, .chain_path = path, .key_path = key_path.? };
        _ = try files.poll();
        config.live_tls = &live;
        (try std.Thread.spawn(.{}, watch, .{&files})).detach();
    }

    var server = zerve.Server.init(config, handle);
    std.debug.print("zerve listening on {s}://0.0.0.0:{d} (workers = CPU count)\n", .{ if (config.live_tls != null) "https" else "http", port });
    try server.run();
}
