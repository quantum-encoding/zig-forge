//! zwp: the zigix window protocol. Message definitions, the codec with every validation
//! rule, per-connection session state, and the transport interface with an in-memory fake.
//! Freestanding-safe: no OS calls, allocators passed in.

pub const protocol = @import("protocol.zig");
pub const wire = @import("wire.zig");
pub const errors = @import("errors.zig");
pub const validate = @import("validate.zig");
pub const codec = @import("codec.zig");
pub const objects = @import("objects.zig");
pub const session = @import("session.zig");
pub const transport = @import("transport.zig");

pub const ProtocolError = errors.ProtocolError;
pub const Request = protocol.Request;
pub const Event = protocol.Event;
pub const RequestOp = protocol.RequestOp;
pub const EventOp = protocol.EventOp;
pub const Rect = protocol.Rect;
pub const Format = protocol.Format;
pub const Header = wire.Header;
pub const Scratch = codec.Scratch;
pub const encodeRequest = codec.encodeRequest;
pub const encodeEvent = codec.encodeEvent;
pub const decodeRequest = codec.decodeRequest;
pub const decodeEvent = codec.decodeEvent;
pub const validateBufferLayout = validate.validateBufferLayout;
pub const sanitizeTitle = validate.sanitizeTitle;
pub const ServerSession = session.ServerSession;
pub const ClientSession = session.ClientSession;
pub const Limits = objects.Limits;
pub const Transport = transport.Transport;
pub const FakePair = transport.FakePair;
pub const Fd = transport.Fd;

test {
    _ = protocol;
    _ = wire;
    _ = errors;
    _ = validate;
    _ = codec;
    _ = objects;
    _ = session;
    _ = transport;
    _ = @import("codec_test.zig");
    _ = @import("session_test.zig");
}
