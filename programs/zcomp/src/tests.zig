//! The zcomp suite, against the module as the process sees it: one test per rule of GUI_SPEC
//! §3.2 (`rules.zig`), composition and buffer age (`frames.zig`), the gpu backend against a
//! fake device (`gpu_test.zig`), arranging windows (`arrange.zig`), and the demo session's golden frames (`session.zig`).
test {
    _ = @import("testing/rules.zig");
    _ = @import("testing/leaving.zig");
    _ = @import("testing/arrange.zig");
    _ = @import("testing/frames.zig");
    _ = @import("testing/gpu_test.zig");
    _ = @import("testing/session.zig");
    _ = @import("testing/panel.zig");
    _ = @import("testing/looks.zig");
    _ = @import("testing/pause.zig");
    _ = @import("testing/mark.zig");
    _ = @import("testing/question.zig");
    _ = @import("testing/account.zig");
    _ = @import("testing/approval.zig");
}
