//! age-encryption.org/v1. See README.md.

const types = @import("types.zig");
const file = @import("file.zig");

pub const Encryptor = file.Encryptor;
pub const Decryptor = file.Decryptor;
pub const encryptAlloc = file.encryptAlloc;
pub const decryptAlloc = file.decryptAlloc;

pub const Recipient = types.Recipient;
pub const Identity = types.Identity;
pub const Stanza = types.Stanza;
pub const FileKey = types.FileKey;
pub const Entropy = types.Entropy;
pub const WrapError = types.WrapError;
pub const UnwrapError = types.UnwrapError;

pub const x25519 = @import("x25519.zig");
pub const hybrid = @import("hybrid.zig");
pub const scrypt = @import("scrypt.zig");
pub const ssh_ed25519 = @import("ssh_ed25519.zig");

pub const header = @import("header.zig");
pub const armor = @import("armor.zig");
pub const bech32 = @import("bech32.zig");
pub const secret = @import("secret.zig");
