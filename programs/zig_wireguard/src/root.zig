//! WireGuard in userspace: the protocol without I/O (`Device`), and a parser for wg-quick
//! style configuration files. The Linux tunnel program is `src/linux/`.

pub const wire = @import("wire.zig");
pub const cookie = @import("cookie.zig");
pub const replay = @import("replay.zig");
pub const ratelimit = @import("ratelimit.zig");
pub const allowed_ips = @import("allowed_ips.zig");
pub const device = @import("device.zig");
pub const config = @import("config.zig");

pub const Device = device.Device;
pub const Random = device.Random;
pub const PeerId = device.PeerId;
pub const Endpoint = wire.Endpoint;
pub const Prefix = allowed_ips.Prefix;
pub const Ip = wire.Ip;
pub const Now = wire.Now;

test {
    _ = @import("tests.zig");
}
