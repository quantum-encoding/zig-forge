//! An IPv6 host stack core: sans-I/O, no allocation, no OS calls. See README.md.

pub const address = @import("address.zig");
pub const checksum = @import("checksum.zig");
pub const packet = @import("packet.zig");
pub const reassembly = @import("reassembly.zig");
pub const icmpv6 = @import("icmpv6.zig");
pub const nd = @import("nd.zig");
pub const neighbor = @import("neighbor.zig");
pub const route = @import("route.zig");
pub const addrconf = @import("addrconf.zig");
pub const mld = @import("mld.zig");
pub const select = @import("select.zig");
pub const host = @import("host.zig");

pub const Address = address.Address;
pub const Prefix = address.Prefix;
pub const Mac = address.Mac;
pub const Host = host.Host;
