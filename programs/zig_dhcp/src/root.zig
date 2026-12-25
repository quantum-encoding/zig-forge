//! DHCP client and server cores without I/O: the caller brings frames, time, randomness and a
//! place for the journal. See README.md.

pub const ip4 = @import("ip4.zig");
pub const text = @import("text.zig");
pub const message = @import("message.zig");
pub const frame = @import("frame.zig");
pub const client = @import("client.zig");
pub const server = @import("server.zig");
pub const table = @import("table.zig");
pub const journal = @import("journal.zig");
pub const resolv = @import("resolv.zig");

/// DHCPv6, on UDP payloads.
pub const v6 = @import("v6/root.zig");

pub const Client = client.Client;
pub const Server = server.Server;
