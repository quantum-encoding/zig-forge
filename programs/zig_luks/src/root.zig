//! LUKS2 disk encryption in pure Zig. See README.md for the exact scope.
const std = @import("std");

pub const Storage = @import("storage.zig").Storage;
pub const Entropy = @import("storage.zig").Entropy;
pub const MemoryStorage = @import("storage.zig").MemoryStorage;
pub const SecretKey = @import("secret.zig").SecretKey;
pub const WipingAllocator = @import("secret.zig").WipingAllocator;
pub const Hash = @import("hash.zig").Hash;
pub const xts = @import("xts.zig");
pub const SectorCipher = xts.SectorCipher;
pub const kdf = @import("kdf.zig");
pub const Kdf = kdf.Kdf;
pub const af = @import("af.zig");
pub const header = @import("header.zig");
pub const metadata = @import("metadata.zig");
pub const sector = @import("sector.zig");
pub const BlockDevice = sector.BlockDevice;
pub const StorageDevice = sector.StorageDevice;
pub const CryptDevice = sector.CryptDevice;
pub const Layout = sector.Layout;
pub const volume = @import("volume.zig");
pub const Volume = volume.Volume;
pub const Context = volume.Context;

test {
    _ = @import("secret.zig");
}
