//! DHCPv6, on UDP payloads.

const ipv6 = @import("zig_ipv6");
pub const Address = ipv6.Address;
pub const Prefix = ipv6.Prefix;

pub const message = @import("message.zig");
pub const client = @import("client.zig");
pub const server = @import("server.zig");
pub const Client = client.Client;
pub const Server = server.Server;
