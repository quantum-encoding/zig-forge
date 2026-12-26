//! A key-value store on several machines that agree by Raft. See README.md.

pub const raft = @import("raft.zig");
pub const wal = @import("wal.zig");
pub const kv = @import("kv.zig");
pub const wire = @import("wire.zig");
pub const replica = @import("replica.zig");
pub const disk = @import("disk.zig");
pub const secure = @import("secure.zig");
pub const net = @import("net.zig");
pub const node = @import("node.zig");
pub const client = @import("client.zig");

pub const Node = node.Node;
pub const Client = client.Client;
pub const Address = net.Address;
pub const Key = secure.Key;

test {
    _ = raft;
    _ = wal;
    _ = kv;
    _ = wire;
    _ = replica;
    _ = disk;
    _ = secure;
    _ = net;
    _ = node;
    _ = client;
    _ = @import("sim.zig");
    _ = @import("tests.zig");
}
