//! gRPC over HTTP/2, client and server, for the methods that zprotoc generates.

/// The time in milliseconds, which never goes back.
pub const Clock = @import("http2").Clock;
pub const Http2Config = @import("http2").Config;
pub const Channel = @import("channel.zig").Channel;
pub const RawCall = @import("channel.zig").Call;
pub const ChannelOptions = @import("channel.zig").Options;
pub const Code = @import("status.zig").Code;
pub const Status = @import("status.zig").Status;
pub const Metadata = @import("metadata.zig").Entry;
pub const metadata = @import("metadata.zig");

pub const server = @import("server.zig");
pub const Server = server.Server;
pub const Route = server.Route;
pub const unary = server.unary;
pub const streaming = server.streaming;

pub const client = @import("client.zig");
pub const Client = client.Client;

pub const Stream = @import("stream.zig").Stream;
pub const Socket = @import("stream.zig").Socket;
pub const Secure = @import("stream.zig").Secure;

test {
    _ = @import("status.zig");
    _ = @import("metadata.zig");
}
