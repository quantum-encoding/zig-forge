//! Multicast DNS (RFC 6762) and DNS-based service discovery (RFC 6763), in both directions.
//! Nothing here does I/O or reads a clock. See README.md for the scope.

pub const name = @import("name.zig");
pub const message = @import("message.zig");
pub const txt = @import("txt.zig");
pub const address = @import("address.zig");
pub const cache = @import("cache.zig");
pub const engine = @import("engine.zig");

pub const Address = address.Address;
pub const Assigned = address.Assigned;
pub const Engine = engine.Engine;
pub const Event = engine.Event;
pub const Message = message.Message;
pub const Name = name.Name;
pub const Options = engine.Options;
pub const Outgoing = engine.Outgoing;
pub const Owner = engine.Owner;
pub const Packet = engine.Packet;
pub const Record = message.Record;
pub const Service = engine.Service;
pub const ServiceType = name.ServiceType;
pub const Type = message.Type;
pub const port = engine.port;
