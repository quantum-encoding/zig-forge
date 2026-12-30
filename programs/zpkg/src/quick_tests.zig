//! The suites that take seconds, as one program, for tools/mutate.py.

test {
    _ = @import("anchor_tests.zig");
    _ = @import("client_tests.zig");
    _ = @import("boot_tests.zig");
    _ = @import("edge_tests.zig");
    _ = @import("rule_tests.zig");
    _ = @import("offline_tests.zig");
    _ = @import("room_tests.zig");
    _ = @import("free_tests.zig");
    _ = @import("attack_tests.zig");
    _ = @import("due_tests.zig");
    _ = @import("trial.zig");
    _ = @import("sound.zig");
}
