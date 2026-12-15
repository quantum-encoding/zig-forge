//! Test root: the framework, the agent host and its headless golden suite, and the
//! renderer property against two terminals.

test {
    _ = @import("lib.zig");
    _ = @import("testing/vt.zig");
    _ = @import("testing/property_test.zig");
    _ = @import("testing/zterm_crosscheck.zig");
    _ = @import("platform/platform.zig");
}
