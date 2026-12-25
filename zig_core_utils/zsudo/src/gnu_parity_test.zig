//! The parts of zsudo that need no privilege. How the whole program behaves is tested set-user-ID
//! in a virtual machine: see ../test.

test {
    _ = @import("hash.zig");
    _ = @import("rules.zig");
    _ = @import("accounts.zig");
    _ = @import("limit.zig");
    if (@import("builtin").os.tag == .linux) {
        _ = @import("files.zig");
        _ = @import("log.zig");
    }
}
