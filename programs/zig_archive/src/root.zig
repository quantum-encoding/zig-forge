//! tar, cpio and ZIP archives: reading and writing. No input, output or clock of its own; the
//! caller gives readers, writers and memory.

pub const tar = @import("tar.zig");
pub const cpio = @import("cpio.zig");
/// Reads by the directory, so it needs an input that can be read anywhere.
pub const zip = @import("zip.zig");
/// Makes files from an archive. The only part that uses `std.Io` with files.
pub const extract = @import("extract.zig");
pub const names = @import("names.zig");

test {
    _ = tar;
    _ = cpio;
    _ = zip;
    _ = names;
    _ = @import("tests.zig");
    _ = @import("zip_tests.zig");
    _ = @import("extract_tests.zig");
}
