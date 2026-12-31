//! zats-server — NATS-compatible message broker
//!
//! Usage: zats-server [--port PORT] [--name NAME] [--jetstream]

const std = @import("std");
const zats = @import("zats");
const Io = std.Io;

const usage =
    \\zats-server — NATS-compatible message broker
    \\
    \\Usage: zats-server [OPTIONS]
    \\
    \\Options:
    \\  --host ADDR   IPv4 address to listen on (default: 0.0.0.0, all)
    \\  --port PORT   Listen port (default: 4222)
    \\  --name NAME   Server name (default: zats)
    \\  --token TOKEN Auth token; other users of the machine can see it
    \\  --token-file F Auth token: the first line of the file F
    \\  --jetstream   Enable JetStream
    \\  --store-dir D JetStream file store directory
    \\  -h, --help    Show this help
    \\
;

fn fail(comptime form: []const u8, args: anytype) noreturn {
    std.debug.print("zats-server: " ++ form ++ "\n", args);
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    var stdout_buffer: [8192]u8 = undefined;
    var stdout_writer = Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    var config = zats.ServerConfig{};
    var enable_jetstream = false;
    var store_dir: ?[]const u8 = null;

    // A mistyped --token must not start a server that is open to all.
    const args = try init.minimal.args.toSlice(arena);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--jetstream") or std.mem.eql(u8, arg, "-js")) {
            enable_jetstream = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try stdout.writeAll(usage);
            try stdout.flush();
            return;
        }
        const known = for ([_][]const u8{ "--host", "--port", "--name", "--token", "--token-file", "--store-dir" }) |k| {
            if (std.mem.eql(u8, arg, k)) break true;
        } else false;
        if (!known) fail("unknown option: {s}", .{arg});
        i += 1;
        if (i == args.len) fail("{s} needs a value", .{arg});
        const value = args[i];
        if (std.mem.eql(u8, arg, "--host")) {
            config.host = value;
        } else if (std.mem.eql(u8, arg, "--port")) {
            config.port = std.fmt.parseInt(u16, value, 10) catch fail("not a port: {s}", .{value});
        } else if (std.mem.eql(u8, arg, "--name")) {
            config.server_name = value;
        } else if (std.mem.eql(u8, arg, "--token")) {
            if (value.len == 0) fail("--token is empty", .{});
            if (config.auth_token != null) fail("more than one token", .{});
            config.auth_token = value;
        } else if (std.mem.eql(u8, arg, "--token-file")) {
            if (config.auth_token != null) fail("more than one token", .{});
            const text = Io.Dir.cwd().readFileAlloc(io, value, arena, .limited(64 * 1024)) catch |e| fail("{s}: {s}", .{ value, @errorName(e) });
            const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
            const token = std.mem.trimEnd(u8, text[0..end], "\r");
            if (token.len == 0) fail("{s}: the first line is empty", .{value});
            config.auth_token = token;
        } else store_dir = value;
    }
    if (store_dir != null and !enable_jetstream) fail("--store-dir needs --jetstream", .{});

    try stdout.print("\n", .{});
    try stdout.print("  zats v1.0.0 — NATS-Compatible Message Broker\n", .{});
    try stdout.print("\n", .{});
    try stdout.print("  Server name: {s}\n", .{config.server_name});
    try stdout.print("  Listening on: {s}:{d}\n", .{ config.host, config.port });
    try stdout.print("  Max payload: {d} bytes\n", .{config.max_payload});
    try stdout.print("  Auth: {s}\n", .{if (config.auth_token != null) "token" else "none"});
    try stdout.print("  JetStream: {s}\n", .{if (enable_jetstream) "enabled" else "disabled"});
    if (store_dir) |dir| {
        try stdout.print("  Store dir: {s}\n", .{dir});
    }
    try stdout.print("\n", .{});
    try stdout.flush();

    var server = try zats.NatsServer.init(std.heap.c_allocator, config);
    defer server.deinit();

    if (enable_jetstream) {
        try server.enableJetStream(.{ .store_dir = store_dir });
    }

    try server.listen();

    try stdout.print("  Ready for connections.\n\n", .{});
    try stdout.flush();

    try server.run();
}
