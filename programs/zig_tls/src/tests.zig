//! The suite, against the module as a consumer imports it. std_client_test.zig and
//! fuzz_test.zig are programs of their own (see build.zig).

test {
    _ = @import("rfc8448_test.zig");
    _ = @import("negative_test.zig");
    _ = @import("credentials_test.zig");
    _ = @import("connection_test.zig");
    _ = @import("client_test.zig");
    _ = @import("client_rfc8448_test.zig");
}
