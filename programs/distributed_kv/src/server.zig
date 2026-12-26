//! kv-server: one node.

const std = @import("std");
const lib = @import("lib.zig");
const net = @import("net.zig");
const options = @import("options.zig");
const fail = options.fail;

pub const std_options: std.Options = .{ .log_level = .info };

const usage =
    \\Usage: kv-server --id N --data DIR [options]
    \\
    \\  --id N               Number of this node, from 1
    \\  --data DIR           Directory of its log
    \\  --init               Make a new, empty node in DIR; once, for each node
    \\  --listen ADDR:PORT   For peers and clients (default: 127.0.0.1:7000)
    \\  --peer N=ADDR:PORT   Another node; once for each. The same nodes everywhere, for ever
    \\  --peer-key FILE      Key that the nodes share
    \\  --client-key FILE    Key of the clients; another one
    \\  --max-log MIB        Refuse writes when the log is this long (default: 256)
    \\
    \\Without keys only addresses 127.x.x.x are taken. The log is never shortened.
    \\
;

var running: std.atomic.Value(?*lib.Node) = .init(null);

fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.DiskFull => "the disk is full",
        error.CannotWrite => "the disk doesn't take what is written",
        error.TooManyDamagedEnds => "there are 1000 files raft.log.damaged-N already",
        error.OtherList => "another node has another list of nodes. All need the same --id and --peer numbers. This node is new: remove its data directory, and begin again with the right list",
        error.OlderLog => "raft.log is an older copy: this node has confirmed more than it holds. It must not run with it",
        error.OtherVersion => "raft.log was made by another version of this program",
        else => "it can't go on",
    };
}

fn onSignal(_: std.c.SIG) callconv(.c) void {
    if (running.load(.acquire)) |n| n.stop();
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var config: lib.node.Config = .{ .id = 0, .listen = .{ .ip = .{ 127, 0, 0, 1 }, .port = 7000 }, .peers = &.{}, .data_dir = "" };
    var peers: std.ArrayListUnmanaged(lib.node.Peer) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const is = struct {
            fn is(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.is;
        if (is(arg, "--help") or is(arg, "-h")) {
            std.debug.print("{s}", .{usage});
            return;
        }
        if (is(arg, "--init")) {
            config.create = true;
            continue;
        }
        const known = for ([_][]const u8{ "--id", "--data", "--listen", "--peer", "--peer-key", "--client-key", "--max-log" }) |k| {
            if (is(arg, k)) break true;
        } else false;
        if (!known) fail("unknown option: {s}\n\n{s}", .{ arg, usage });
        i += 1;
        if (i == args.len) fail("{s} needs a value", .{arg});
        const value = args[i];
        if (is(arg, "--id")) {
            config.id = std.fmt.parseInt(u64, value, 10) catch 0;
            if (config.id == 0) fail("not a node's number: {s}", .{value});
        } else if (is(arg, "--data")) {
            config.data_dir = value;
        } else if (is(arg, "--listen")) {
            config.listen = lib.Address.parse(value) catch fail("not an address: {s}", .{value});
        } else if (is(arg, "--peer")) {
            const eq = std.mem.indexOfScalar(u8, value, '=') orelse fail("not N=ADDR:PORT: {s}", .{value});
            const id = std.fmt.parseInt(u64, value[0..eq], 10) catch 0;
            if (id == 0) fail("not a node's number: {s}", .{value});
            try peers.append(arena, .{ .id = id, .address = lib.Address.parse(value[eq + 1 ..]) catch fail("not an address: {s}", .{value}) });
        } else if (is(arg, "--peer-key")) {
            config.peer_key = options.keyFile(arena, value);
        } else if (is(arg, "--client-key")) {
            config.client_key = options.keyFile(arena, value);
        } else {
            const mib = std.fmt.parseInt(u32, value, 10) catch 0;
            if (mib == 0 or mib > 64 * 1024) fail("not a size: {s}", .{value});
            config.max_log_bytes = @as(usize, mib) << 20;
        }
    }
    if (config.id == 0) fail("--id is needed\n\n{s}", .{usage});
    if (config.data_dir.len == 0) fail("--data is needed\n\n{s}", .{usage});
    config.peers = peers.items;

    net.allowFiles(lib.node.Places.files);
    const node = lib.Node.create(std.heap.c_allocator, config) catch |err| fail("{s} (data directory {s})", .{ switch (err) {
        error.NoDataDirectory => "the data directory is not there; a new node needs --init",
        error.NoLog => "there is no log in the data directory. A new node needs --init. One that had a log may not come back without it: it would forget what it has promised",
        error.LogExists => "there is a log already: leave out --init",
        error.InUse => "another process has this data directory",
        error.NotALog => "raft.log is not a log of this program",
        error.OtherNode => "raft.log belongs to a node with another number",
        error.OtherMembers => "raft.log belongs to a cluster of other nodes",
        error.DamagedLog => "raft.log is damaged before its end, so this node can't know what it has promised. It must not run with this log",
        error.InvalidLog => "raft.log has a right checksum and no sense",
        error.KeyNeeded => "addresses other than 127.x.x.x need --peer-key and --client-key",
        error.SameKey => "nodes and clients must not have the same key",
        error.InvalidConfig => "the nodes must have different numbers, and there may be 15 at most",
        error.TooFewFiles => "this process may have too few files open: ulimit -n",
        error.AddressNotAvailable => "cannot listen at this address",
        error.CannotRead => "raft.log can't be read",
        error.DiskFull, error.CannotWrite, error.TooManyDamagedEnds, error.OtherVersion => explain(err),
        else => @errorName(err),
    }, config.data_dir });
    defer node.destroy();
    running.store(node, .release);
    defer running.store(null, .release);
    const act: std.c.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.mem.zeroes(std.c.sigset_t), .flags = 0 };
    _ = std.c.sigaction(.TERM, &act, null);
    _ = std.c.sigaction(.INT, &act, null);
    std.log.scoped(.kv).info("node {d} of {d} listens on {f}", .{ config.id, config.peers.len + 1, node.address });
    node.run() catch |err| {
        // Its log may lack what it wanted to promise. It hasn't, and must not go on.
        const why = node.replica.raft.reason orelse err;
        std.log.scoped(.kv).err("this node ends: {s} ({t}, data directory {s})", .{ explain(why), why, config.data_dir });
        std.process.exit(1);
    };
}
