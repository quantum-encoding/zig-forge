//! An IPv6 host stack core: sans-I/O, no allocation, no OS calls. See README.md.

pub const address = @import("address.zig");
pub const checksum = @import("checksum.zig");
pub const packet = @import("packet.zig");
pub const reassembly = @import("reassembly.zig");

pub const Address = address.Address;
pub const Prefix = address.Prefix;
pub const Mac = address.Mac;
