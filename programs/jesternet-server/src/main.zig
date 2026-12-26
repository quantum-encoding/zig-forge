// jesternet-server: the command line, the store, and the way down.
//
// Connections are in server.zig, routes with their headers in router.zig: no header is added
// for all of them, since git clients must not get the browser's.

const std = @import("std");
const net = std.Io.net;

const router = @import("router.zig");
const store_mod = @import("store/store.zig");
const server_mod = @import("server.zig");

// ── Graceful shutdown ───────────────────────────────────────
var shutdown_requested: std.atomic.Value(bool) = .init(false);

pub const Config = struct {
    host: []const u8 = "0.0.0.0",
    port: u16 = 8080,
    max_workers: u32 = 64,
    data_dir: []const u8 = "data",
};

pub fn main(init: std.process.Init) !void {
    // smp_allocator is the 0.16 page-backed, multi-thread-safe general
    // allocator. Picked over c_allocator so the binary works on any
    // target without linking libc (the build.zig has `link_libc=false`).
    const allocator = std.heap.smp_allocator;
    var config = Config{};

    // ── CLI args ──
    //
    // Strict: a malformed value (a typo'd `--port` or `--workers`) or a
    // flag with its value missing is a hard error with a non-zero exit,
    // NOT a silent fall-back to the default. Previously `catch 8080` /
    // `catch 64` meant `--port 80O` (letter O) bound the default 8080
    // and the operator never knew — a deploy-correctness footgun on the
    // same footing as the old `--data-dir` no-op.
    var args_iter = std.process.Args.Iterator.init(init.minimal.args);
    _ = args_iter.next(); // skip argv[0]
    while (args_iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--port") or std.mem.eql(u8, arg, "-p")) {
            const val = args_iter.next() orelse fatalMissingValue(arg);
            config.port = std.fmt.parseInt(u16, val, 10) catch
                fatalBadValue(arg, val, "an integer in 0..65535");
        } else if (std.mem.eql(u8, arg, "--host") or std.mem.eql(u8, arg, "-h")) {
            config.host = args_iter.next() orelse fatalMissingValue(arg);
        } else if (std.mem.eql(u8, arg, "--workers") or std.mem.eql(u8, arg, "-w")) {
            const val = args_iter.next() orelse fatalMissingValue(arg);
            config.max_workers = std.fmt.parseInt(u32, val, 10) catch
                fatalBadValue(arg, val, "a positive integer");
            if (config.max_workers == 0) fatalBadValue(arg, val, "a positive integer");
        } else if (std.mem.eql(u8, arg, "--data-dir") or std.mem.eql(u8, arg, "-d")) {
            config.data_dir = args_iter.next() orelse fatalMissingValue(arg);
        } else if (std.mem.eql(u8, arg, "--help")) {
            printUsage();
            return;
        } else {
            std.debug.print("error: unknown argument '{s}' (try --help)\n", .{arg});
            std.process.exit(2);
        }
    }

    var address = net.IpAddress.parseLiteral(config.host) catch fatalBadValue("--host", config.host, "an IP address");
    address.setPort(config.port);

    // ── Bootstrap ──
    var boot_io_threaded: std.Io.Threaded = .init(allocator, .{});
    const boot_io = boot_io_threaded.io();

    // Open the store. WAL replay happens here; counts get printed for ops
    // visibility.
    var store = store_mod.Store.open(allocator, boot_io, config.data_dir) catch |err| {
        std.debug.print("  Failed to open store: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer store.deinit(boot_io);

    router.setStore(&store);

    // Background sync thread — periodically fsyncs the WAL so batched
    // writes (token_audit, last_used_at, loc updates) have a bounded
    // loss window on crash. Durable writes are already fsync'd
    // synchronously inside appendDurable; this thread is purely for
    // the batched tier.
    const flush_thread = std.Thread.spawn(.{}, backgroundFlushLoop, .{&store}) catch null;
    if (flush_thread) |t| t.detach();

    // ── SIGTERM/INT handler ──
    if (std.posix.Sigaction != void) {
        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = handleSigterm },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.TERM, &act, null);
        std.posix.sigaction(.INT, &act, null);
    }

    std.debug.print(
        \\
        \\  jesternet-server
        \\  Listening on {s}:{d}
        \\  Workers: {d}
        \\  Data dir: {s}
        \\  Live: /healthz, /api/notifications/recent, /api/notifications/seen.
        \\  Stubbed (501): Layer A/B, PRs, SSE stream, commit-diff.
        \\
        \\
    , .{ config.host, config.port, config.max_workers, config.data_dir });

    // Until SIGTERM, and then until the connections have ended.
    var server = server_mod.Server.init(allocator, boot_io, address, .{ .max_connections = config.max_workers }, &shutdown_requested) catch |err| {
        std.debug.print("  Failed to listen on {s}:{d}: {s}\n", .{ config.host, config.port, @errorName(err) });
        std.process.exit(1);
    };
    if (!server.run()) std.debug.print("  Warning: {d} connections still active after drain timeout\n", .{server.count()});

    // Force any batched WAL writes (token_audit, last_used_at, etc.)
    // to disk before exit. Durable writes are already fsync'd at
    // appendDurable; this only matters for the batched tier whose
    // loss window the background thread bounds.
    store.flushDurable(boot_io) catch {};

    std.debug.print("  Shutdown complete.\n", .{});

    // Skip defer cleanup — same Zig 0.16 I/O teardown issue the AI
    // server documented. All state is already in WAL once #62 lands.
    std.process.exit(0);
}

/// Print a "flag needs a value" error and exit non-zero. `noreturn` so
/// the caller can use it as the `orelse` branch of an argument fetch.
fn fatalMissingValue(flag: []const u8) noreturn {
    std.debug.print("error: '{s}' requires a value (try --help)\n", .{flag});
    std.process.exit(2);
}

/// Print a "bad value for flag" error and exit non-zero. `noreturn` so
/// it can be the `catch` branch of a parse.
fn fatalBadValue(flag: []const u8, value: []const u8, expected: []const u8) noreturn {
    std.debug.print("error: invalid value '{s}' for '{s}' (expected {s})\n", .{ value, flag, expected });
    std.process.exit(2);
}

fn printUsage() void {
    std.debug.print(
        \\jesternet-server — Zig backend speaking jesternet's contract
        \\
        \\Usage: jesternet-server [options]
        \\
        \\Options:
        \\  -p, --port <port>       Listen port (default: 8080)
        \\  -h, --host <addr>       Bind address (default: 0.0.0.0)
        \\  -w, --workers <count>   Max connections (default: 64)
        \\  -d, --data-dir <path>   Data directory (default: data)
        \\      --help              Show this help
        \\
    , .{});
}

fn handleSigterm(_: std.posix.SIG) callconv(.c) void {
    shutdown_requested.store(true, .release);
}

// ── Background WAL sync thread ──────────────────────────────────────
//
// Per audit caveat #2 and the principal architect's #62 note: batched
// WAL writes (token_audit, last_used_at, loc updates, event_seen
// flips) skip the per-write fsync to keep read-heavy paths like
// info/refs fast. The cost is a small loss window on crash. This
// thread runs fsync() every BG_SYNC_INTERVAL_MS to bound that window.
//
// Durable writes (ref updates, commit_meta, event_insert) are already
// fsync'd inside appendDurable BEFORE the handler returns. The thread
// does NOT affect them.

const BG_SYNC_INTERVAL_MS: u64 = 2_000;

fn backgroundFlushLoop(store: *store_mod.Store) void {
    var io_threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    const io = io_threaded.io();

    while (!shutdown_requested.load(.acquire)) {
        io.sleep(.{ .nanoseconds = BG_SYNC_INTERVAL_MS * std.time.ns_per_ms }, .real) catch break;
        if (shutdown_requested.load(.acquire)) break;
        store.flushDurable(io) catch {};
    }
}
