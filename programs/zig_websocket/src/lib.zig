//! RFC 6455 WebSocket frames, handshake keys and message rules for both ends, and a client for
//! ws:// and wss://. No extensions.

pub const websocket = @import("websocket.zig");
pub const client = @import("client.zig");

// Protocol types
pub const Opcode = websocket.Opcode;
pub const CloseCode = websocket.CloseCode;
pub const FrameHeader = websocket.FrameHeader;
pub const Frame = websocket.Frame;
pub const CloseFrame = websocket.CloseFrame;
pub const Handshake = websocket.Handshake;
pub const Connection = websocket.Connection;
pub const ConnectionState = websocket.ConnectionState;

// Client types
pub const Client = client.Client;
pub const Message = client.Message;

test {
    _ = websocket;
    _ = client;
}
