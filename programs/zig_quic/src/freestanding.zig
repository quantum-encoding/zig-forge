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
}
