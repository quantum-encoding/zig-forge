//! kv-client: one operation.

const std = @import("std");
const lib = @import("lib.zig");
const options = @import("options.zig");
const fail = options.fail;

const usage =
    \\Usage: kv-client [options] COMMAND
    \\
    \\  get KEY
    \\  set KEY VALUE
    \\  delete KEY
    \\  cas KEY VERSION VALUE    Only if the key has this version; 0: if it isn't there
    \\  list [PREFIX]
    \\
    \\  --node ADDR:PORT         A node; once for each (default: 127.0.0.1:7000)
    \\  --key FILE               The clients' key
    \\  --ttl MS                 For set and cas: the key goes after this time
    \\  --timeout MS             (default: 10000)
    \\
    \\Exit: 0 done, 1 no such key or another version, 2 wrong use, 3 no answer: it may have been done or not
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var nodes: std.ArrayListUnmanaged(lib.Address) = .empty;
    var words: std.ArrayListUnmanaged([]const u8) = .empty;
    var o: lib.client.Options = .{};
    var ttl: u64 = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!std.mem.startsWith(u8, arg, "--") or words.items.len > 0) {
            try words.append(arena, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        }
        i += 1;
        if (i == args.len) fail("{s} needs a value", .{arg});
        const value = args[i];
        if (std.mem.eql(u8, arg, "--node")) {
            try nodes.append(arena, lib.Address.parse(value) catch fail("not an address: {s}", .{value}));
        } else if (std.mem.eql(u8, arg, "--key")) {
            o.key = options.keyFile(arena, value);
        } else if (std.mem.eql(u8, arg, "--ttl")) {
            ttl = std.fmt.parseInt(u64, value, 10) catch fail("not a time: {s}", .{value});
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            o.timeout_ms = std.fmt.parseInt(u32, value, 10) catch fail("not a time: {s}", .{value});
        } else fail("unknown option: {s}\n\n{s}", .{ arg, usage });
    }
    if (nodes.items.len == 0) try nodes.append(arena, .{ .ip = .{ 127, 0, 0, 1 }, .port = 7000 });
    var client = lib.Client.init(std.heap.c_allocator, nodes.items, o) catch |err| fail("{s}", .{switch (err) {
        error.KeyNeeded => "addresses other than 127.x.x.x need --key",
        else => @errorName(err),
    }});
    defer client.deinit();

    var buf: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &file.interface;
    const code = run(&client, words.items, ttl, out) catch |err| code: {
        std.debug.print("{s}\n", .{switch (err) {
            error.Timeout => "no answer in time: it may have been done or not",
            error.SessionLost => "the session was forgotten: it may have been done or not",
            error.LogFull => "the log has reached its limit: nothing more can be written",
            error.Invalid => "refused: a key has 1 to 4096 bytes, a value 1 MiB at most",
            else => @errorName(err),
        }});
        break :code @as(u8, switch (err) {
            error.Timeout, error.SessionLost => 3,
            else => 2,
        });
    };
    try out.flush();
    if (code != 0) std.process.exit(code);
}

fn run(client: *lib.Client, w: []const []const u8, ttl: u64, out: *std.Io.Writer) !u8 {
    const command = if (w.len > 0) std.meta.stringToEnum(enum { get, set, delete, cas, list }, w[0]) else null;
    const n: usize = switch (command orelse fail("{s}", .{usage})) {
        .get, .delete => 2,
        .set => 3,
        .cas => 4,
        .list => @min(@max(w.len, 1), 2),
    };
    if (w.len != n) fail("{s}", .{usage});
    switch (command.?) {
        .get => {
            const v = try client.get(w[1]) orelse {
                std.debug.print("no such key\n", .{});
                return 1;
            };
            defer v.deinit(client.gpa);
            try out.writeAll(v.value);
            try out.writeByte('\n');
            std.debug.print("version {d}\n", .{v.version});
        },
        .set => std.debug.print("version {d}\n", .{try client.set(w[1], w[2], ttl)}),
        .delete => if (!try client.delete(w[1])) {
            std.debug.print("no such key\n", .{});
            return 1;
        },
        .cas => switch (try client.cas(w[1], std.fmt.parseInt(u64, w[2], 10) catch fail("not a version: {s}", .{w[2]}), w[3], ttl)) {
            .done => |v| std.debug.print("version {d}\n", .{v}),
            .other_version => |v| {
                std.debug.print("the key has version {d}\n", .{v});
                return 1;
            },
        },
        .list => {
            var after: []const u8 = "";
            var last: [lib.kv.max_key]u8 = undefined;
            while (true) {
                const keys = try client.list(if (n == 2) w[1] else "", after, 1000);
                defer client.freeList(keys);
                if (keys.len == 0) break;
                for (keys) |k| {
                    try out.writeAll(k);
                    try out.writeByte('\n');
                }
                const k = keys[keys.len - 1];
                @memcpy(last[0..k.len], k);
                after = last[0..k.len];
            }
        },
    }
    return 0;
}
