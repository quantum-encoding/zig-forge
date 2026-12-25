//! Forces analysis of the core's entry points for the freestanding targets (build.zig).
const quic = @import("root.zig");

comptime {
    _ = &quic.packet.parse;
    _ = &quic.protection.unmask;
    _ = &quic.protection.protect;
    _ = &quic.protection.PacketKey.open;
    _ = &quic.protection.initialSecrets;
    _ = &quic.protection.retryValid;
    _ = &quic.frame.Iterator.next;
    _ = &quic.frame.write;
    _ = &quic.frame.writeAck;
    _ = &quic.transport_params.Params.parse;
    _ = &quic.transport_params.Params.write;
    _ = &quic.Connection.initClient;
    _ = &quic.Connection.receive;
    _ = &quic.Connection.poll;
    _ = &quic.Connection.deadline;
    _ = &quic.Connection.onTimeout;
    _ = &quic.Connection.nextEvent;
    _ = &quic.Connection.open;
    _ = &quic.Connection.write;
    _ = &quic.Connection.read;
    _ = &quic.Connection.finishStream;
    _ = &quic.Connection.resetStream;
    _ = &quic.Connection.stopSending;
    _ = &quic.Connection.close;
    _ = &quic.Endpoint.init;
    _ = &quic.Endpoint.deinit;
    _ = &quic.Endpoint.receive;
    _ = &quic.Endpoint.poll;
    _ = &quic.Endpoint.nextEvent;
    _ = &quic.Endpoint.deadline;
    _ = &quic.Endpoint.onTimeout;
}
