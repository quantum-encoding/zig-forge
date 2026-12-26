//! zntp: NTPv4 client core. No I/O, no clock, no allocation; see README.md for the scope.

pub const time = @import("time.zig");
pub const clock = @import("clock.zig");
pub const packet = @import("packet.zig");
pub const filter = @import("filter.zig");
pub const frequency = @import("frequency.zig");
pub const select = @import("select.zig");
pub const client = @import("client.zig");
pub const discipline = @import("discipline.zig");
pub const config = @import("config.zig");
pub const nts = @import("nts.zig");
pub const keeper = @import("keeper.zig");

pub const Client = client.Client;
pub const Discipline = discipline.Discipline;
pub const Guard = discipline.Guard;
