//! Filesystem images: FAT12, FAT16 and FAT32. No operating system is needed: storage, memory and
//! the time come from the caller.

pub const device = @import("device.zig");
pub const Device = device.Device;
pub const names = @import("names.zig");
pub const Walker = @import("walk.zig").Walker;

pub const fat = @import("fat.zig");
pub const fat_check = @import("fat_check.zig");
pub const fat_mkfs = @import("fat_mkfs.zig");

test {
    _ = names;
    _ = @import("fat_format.zig");
    _ = @import("fat_tests.zig");
}
