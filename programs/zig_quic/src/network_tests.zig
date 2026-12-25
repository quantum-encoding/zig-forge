//! Whole connections over a virtual network, well-behaved and not.
test {
    _ = @import("connection_test.zig");
    _ = @import("hostile_test.zig");
}
