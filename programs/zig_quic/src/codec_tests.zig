//! Packet, frame, protection and transport parameter tests, against the module as a consumer
//! sees it.
test {
    _ = @import("codec_test.zig");
    _ = @import("protection_test.zig");
    _ = @import("qpack_test.zig");
}
