//! Filesystem images: FAT12, FAT16, FAT32, exFAT, SquashFS and ISO 9660. No operating system is needed: storage, memory and
//! the time come from the caller.

pub const device = @import("device.zig");
pub const Device = device.Device;
pub const names = @import("names.zig");
pub const Budget = @import("budget.zig").Budget;
pub const Walker = @import("walk.zig").Walker;
pub const Listing = @import("listing.zig").Listing;
pub const show = @import("show.zig").show;

pub const fat = @import("fat.zig");
pub const exfat = @import("exfat.zig");
pub const squashfs = @import("squashfs.zig");
pub const iso = @import("iso.zig");

test {
    _ = names;
    _ = @import("budget.zig");
    _ = @import("fat_format.zig");
    _ = @import("fat_tests.zig");
    _ = @import("exfat_format.zig");
    _ = @import("exfat_tests.zig");
    _ = @import("codec.zig");
    _ = @import("output.zig");
    _ = @import("squashfs_tests.zig");
    _ = @import("squashfs_write_tests.zig");
    _ = @import("iso_format.zig");
    _ = @import("iso_tests.zig");
    _ = @import("iso_write_tests.zig");
    _ = @import("show.zig");
}

test "every filesystem is compiled for bare targets" {
    // `zig build freestanding` compiles this file alone, and would do so if it were empty.
    const bare = @import("freestanding.zig");
    _ = .{ &bare.zfsimg_fat, &bare.zfsimg_exfat, &bare.zfsimg_squashfs, &bare.zfsimg_make_squashfs, &bare.zfsimg_iso, &bare.zfsimg_make_iso };
}
