//! The suite, against the module as a program sees it.
test {
    _ = @import("testing/keys.zig");
    _ = @import("testing/view.zig");
    _ = @import("testing/copy.zig");
    _ = @import("testing/frames.zig");
}
