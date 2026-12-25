//! The suite, against the module as a consumer imports it.

test {
    _ = @import("rfc8448_test.zig");
    _ = @import("negative_test.zig");
    _ = @import("credentials_test.zig");
    _ = @import("connection_test.zig");
    _ = @import("std_client_test.zig");
    _ = @import("fuzz_test.zig");
}
