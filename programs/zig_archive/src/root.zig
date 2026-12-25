//! tar and cpio archives: reading and writing. No input, output or clock of its own; the
//! caller gives readers, writers and memory.

pub const tar = @import("tar.zig");
pub const cpio = @import("cpio.zig");
pub const names = @import("names.zig");

test {
    _ = tar;
    _ = cpio;
    _ = names;
    _ = @import("tests.zig");
}
