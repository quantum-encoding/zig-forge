//! Filesystem images: FAT12, FAT16, FAT32 and exFAT. No operating system is needed: storage, memory and
//! the time come from the caller.

pub const device = @import("device.zig");
pub const Device = device.Device;
pub const names = @import("names.zig");
pub const Budget = @import("budget.zig").Budget;
pub const Walker = @import("walk.zig").Walker;

pub const fat = @import("fat.zig");
pub const exfat = @import("exfat.zig");

test {
    _ = names;
    _ = @import("budget.zig");
    _ = @import("fat_format.zig");
    _ = @import("fat_tests.zig");
    _ = @import("exfat_format.zig");
    _ = @import("exfat_tests.zig");
}

test "every filesystem is compiled for bare targets" {
    // `zig build freestanding` compiles this file alone, and would do so if it were empty.
    const bare = @import("freestanding.zig");
    _ = .{ &bare.zfsimg_fat, &bare.zfsimg_exfat };
}
