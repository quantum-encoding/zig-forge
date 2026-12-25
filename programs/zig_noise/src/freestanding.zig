//! Forces analysis of every entry point for the freestanding targets (build.zig).
const noise = @import("root.zig");

comptime {
    for (.{ .NK, .XX, .IK, .IKpsk2 }) |pattern| for (.{ .blake2s, .sha256 }) |hash| {
        const H = noise.Protocol(pattern, hash).Handshake;
        _ = &H.init;
        _ = &H.writeMessage;
        _ = &H.readMessage;
        _ = &H.split;
        _ = &H.wipe;
    };
    _ = &noise.CipherState.encrypt;
    _ = &noise.CipherState.decrypt;
}
