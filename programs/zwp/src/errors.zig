//! Every way a datagram can be refused. Any of these ends the sender's connection; zcomp
//! may first send a `protocol_error` event carrying `code(err)`.

pub const ProtocolError = error{
    /// Shorter than the 16-byte header.
    TooShort,
    /// The header's length is not the datagram's length.
    LengthMismatch,
    /// The length is not a multiple of 8.
    LengthUnaligned,
    /// Over `wire.max_message_size`.
    TooLong,
    /// The header's fd_count is not the number of descriptors that arrived with it.
    FdCountMismatch,
    /// The fd_count is not the number of descriptors this opcode carries.
    FdArity,
    UnknownOpcode,
    /// The payload is shorter or longer than the message's fields.
    PayloadSize,
    /// A padding byte is not zero.
    BadPadding,
    StringTooLong,
    BadUtf8,
    /// A character a name or MIME type may not contain, or an empty one.
    BadString,
    /// More damage rectangles or MIME types than allowed.
    TooManyItems,
    /// A negative size, or `x + width` / `y + height` outside `i32`; a panel lower than its
    /// reserve.
    RectOverflow,
    /// A value outside its enumeration: format, key or button state, axis, flag bits.
    BadEnum,
    ZeroSize,
    SizeTooLarge,
    StrideTooSmall,
    StrideUnaligned,
    OffsetUnaligned,
    /// `offset + stride * height` overflows or passes the end of the memfd.
    BufferOutOfBounds,
    HelloRequired,
    DuplicateHello,
    UnsupportedVersion,
    /// The object id names nothing this client created.
    NotOwned,
    /// The object exists but is not the kind this message targets.
    WrongObjectKind,
    IdInUse,
    /// A new id of 0 or in the server's range (high bit set).
    IdOutOfRange,
    /// Too many windows or buffers for one client.
    LimitExceeded,
};

/// Wire values for `protocol_error.code`.
pub const ErrorCode = enum(u32) {
    too_short = 1,
    length_mismatch,
    length_unaligned,
    too_long,
    fd_count_mismatch,
    fd_arity,
    unknown_opcode,
    payload_size,
    bad_padding,
    string_too_long,
    bad_utf8,
    bad_string,
    too_many_items,
    rect_overflow,
    bad_enum,
    zero_size,
    size_too_large,
    stride_too_small,
    stride_unaligned,
    offset_unaligned,
    buffer_out_of_bounds,
    hello_required,
    duplicate_hello,
    unsupported_version,
    not_owned,
    wrong_object_kind,
    id_in_use,
    id_out_of_range,
    limit_exceeded,
    // Refusals zcomp makes itself, beyond what the decoder and session check.
    /// `buffer_create`'s descriptor is not a memfd carrying F_SEAL_SHRINK.
    buffer_not_sealed,
    /// zcomp could not map the buffer.
    map_failed,
    /// `ack_configure` names no configure that is waiting for one.
    bad_configure_serial,
    /// A buffer was committed before the window's first configure was acknowledged.
    not_configured,
    /// The committed buffer is not the size the window was configured to.
    configure_size_mismatch,
    /// The client's buffers map more bytes than one client may.
    mapped_bytes_exceeded,
    /// The client sent messages faster than one client may.
    message_rate_exceeded,
    /// zcomp ran out of a resource serving the client.
    no_resources,
    /// The user ended the client, which had not closed a window when asked.
    closed_by_user,
    /// `ack_close` names no `close` that is waiting for one.
    bad_close_serial,
    /// A panel message from a client that is not the panel, or a second docked window.
    not_panel,
};

pub fn code(err: ProtocolError) ErrorCode {
    return switch (err) {
        error.TooShort => .too_short,
        error.LengthMismatch => .length_mismatch,
        error.LengthUnaligned => .length_unaligned,
        error.TooLong => .too_long,
        error.FdCountMismatch => .fd_count_mismatch,
        error.FdArity => .fd_arity,
        error.UnknownOpcode => .unknown_opcode,
        error.PayloadSize => .payload_size,
        error.BadPadding => .bad_padding,
        error.StringTooLong => .string_too_long,
        error.BadUtf8 => .bad_utf8,
        error.BadString => .bad_string,
        error.TooManyItems => .too_many_items,
        error.RectOverflow => .rect_overflow,
        error.BadEnum => .bad_enum,
        error.ZeroSize => .zero_size,
        error.SizeTooLarge => .size_too_large,
        error.StrideTooSmall => .stride_too_small,
        error.StrideUnaligned => .stride_unaligned,
        error.OffsetUnaligned => .offset_unaligned,
        error.BufferOutOfBounds => .buffer_out_of_bounds,
        error.HelloRequired => .hello_required,
        error.DuplicateHello => .duplicate_hello,
        error.UnsupportedVersion => .unsupported_version,
        error.NotOwned => .not_owned,
        error.WrongObjectKind => .wrong_object_kind,
        error.IdInUse => .id_in_use,
        error.IdOutOfRange => .id_out_of_range,
        error.LimitExceeded => .limit_exceeded,
    };
}
