//! What the programs in tools/ need of the tests.

pub const fat = @import("fat.zig");
pub const exfat = @import("exfat.zig");
pub const model = @import("model.zig");
pub const hostile = @import("hostile.zig");
pub const squashfs_hostile = @import("squashfs_hostile.zig");
pub const squashfs_images = &@import("squashfs_tests.zig").images;
pub const iso_hostile = @import("iso_hostile.zig");
pub const iso_images = &@import("iso_tests.zig").images;
