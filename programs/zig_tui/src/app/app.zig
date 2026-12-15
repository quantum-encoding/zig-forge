//! App module - application runner
//!
//! Re-exports application types.

pub const application = @import("application.zig");
pub const terminal = @import("terminal.zig");

pub const Application = application.Application;
pub const Config = application.Config;
pub const Terminal = terminal.Terminal;
pub const TerminalOptions = terminal.Options;

test {
    @import("std").testing.refAllDecls(@This());
}
