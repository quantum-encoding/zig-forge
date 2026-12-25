//! Root of the test suite; every file tests the `zig_quic` module as a consumer sees it.
test {
    _ = @import("codec_test.zig");
    _ = @import("protection_test.zig");
}
