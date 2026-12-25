//! Transport error codes (RFC 9000 section 20.1) and the Zig errors that stand for them.
const std = @import("std");

pub const Code = enum(u64) {
    no_error = 0x00,
    internal_error = 0x01,
    connection_refused = 0x02,
    flow_control_error = 0x03,
    stream_limit_error = 0x04,
    stream_state_error = 0x05,
    final_size_error = 0x06,
    frame_encoding_error = 0x07,
    transport_parameter_error = 0x08,
    connection_id_limit_error = 0x09,
    protocol_violation = 0x0a,
    invalid_token = 0x0b,
    application_error = 0x0c,
    crypto_buffer_exceeded = 0x0d,
    key_update_error = 0x0e,
    aead_limit_reached = 0x0f,
    no_viable_path = 0x10,
    _,
};

/// A peer's violation, named after the code it is reported with.
pub const Violation = error{
    InternalError,
    FlowControlError,
    StreamLimitError,
    StreamStateError,
    FinalSizeError,
    FrameEncodingError,
    TransportParameterError,
    ConnectionIdLimitError,
    ProtocolViolation,
    CryptoBufferExceeded,
    KeyUpdateError,
    AeadLimitReached,
};

pub fn codeOf(e: Violation) Code {
    return switch (e) {
        error.InternalError => .internal_error,
        error.FlowControlError => .flow_control_error,
        error.StreamLimitError => .stream_limit_error,
        error.StreamStateError => .stream_state_error,
        error.FinalSizeError => .final_size_error,
        error.FrameEncodingError => .frame_encoding_error,
        error.TransportParameterError => .transport_parameter_error,
        error.ConnectionIdLimitError => .connection_id_limit_error,
        error.ProtocolViolation => .protocol_violation,
        error.CryptoBufferExceeded => .crypto_buffer_exceeded,
        error.KeyUpdateError => .key_update_error,
        error.AeadLimitReached => .aead_limit_reached,
    };
}

/// CRYPTO_ERROR: a TLS alert as a transport error code (RFC 9001 section 4.8).
pub fn cryptoError(alert: u8) u64 {
    return 0x0100 + @as(u64, alert);
}
