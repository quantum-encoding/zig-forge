//! Test root: the framework, the agent host and its headless golden suite, and the
//! renderer property against two terminals.

const build_options = @import("build_options");

test {
    _ = @import("lib.zig");
    _ = @import("testing/vt.zig");
    _ = @import("testing/property_test.zig");
    _ = @import("testing/zterm_crosscheck.zig");
    _ = @import("platform/platform.zig");
    _ = @import("agent/event.zig");
    _ = @import("agent/host.zig");
    _ = @import("agent/policy.zig");
    _ = @import("agent/scripted.zig");
    _ = @import("agent/store.zig");
    _ = @import("agent/transcript.zig");
    _ = @import("agent/composer.zig");
    _ = @import("agent/view.zig");
    _ = @import("agent/app.zig");
    _ = @import("agent/splash.zig");
    _ = @import("agent/fixtures.zig");
    _ = @import("agent/golden_test.zig");
    _ = @import("agent/ffi_test.zig");
    if (build_options.zig_db) _ = @import("agent/zigdb_store.zig");
}
