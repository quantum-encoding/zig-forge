//! Forces analysis of the core's entry points for the freestanding targets (build.zig).
const zwp = @import("root.zig");

comptime {
    _ = &zwp.codec.encodeRequest;
    _ = &zwp.codec.encodeEvent;
    _ = &zwp.codec.decodeRequest;
    _ = &zwp.codec.decodeEvent;
    _ = &zwp.validate.validateBufferLayout;
    _ = &zwp.validate.sanitizeTitle;
    _ = &zwp.session.ServerSession.receive;
    _ = &zwp.session.ServerSession.init;
    _ = &zwp.session.ClientSession.receive;
    _ = &zwp.session.ClientSession.sent;
    _ = &zwp.transport.sendRequest;
    _ = &zwp.transport.sendEvent;
    _ = &zwp.transport.FakePair.init;
    _ = &zwp.transport.FakePair.transport;
    _ = &zwp.errors.code;
}
