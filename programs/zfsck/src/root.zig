//! ext2, ext3 and ext4 in pure Zig: a bounded reader, a checker, repair and mkfs, for hosts with or without
//! an operating system. The caller supplies the allocator, the storage (`Device`) and the
//! time; see README.md for the exact scope.

pub const format = @import("format.zig");
pub const device = @import("device.zig");
pub const Device = device.Device;
pub const Overlay = device.Overlay;
pub const Fs = @import("fs.zig").Fs;
pub const reader = @import("fs.zig");
pub const problem = @import("problem.zig");
pub const check = @import("check.zig");
pub const fsck = @import("fsck.zig");
pub const journal = @import("journal.zig");
pub const list = @import("list.zig");
pub const hash = @import("hash.zig");
pub const crc = @import("crc.zig");
pub const edit = @import("edit.zig");
pub const repair = @import("repair.zig");
pub const mkfs = @import("mkfs.zig");
pub const mmp = @import("mmp.zig");
pub const fast_commit = @import("fast_commit.zig");
pub const quota = @import("quota.zig");
pub const boot = @import("boot.zig");
pub const xattr = @import("xattr.zig");

test {
    _ = @import("bitmap.zig");
    _ = @import("check_inodes.zig");
    _ = @import("check_dirs.zig");
    _ = boot;
    _ = crc;
    _ = device;
    _ = hash;
}
