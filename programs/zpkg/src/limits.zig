//! Every bound on hostile input, in one place.

/// Metadata files, in bytes.
pub const max_root = 512 * 1024;
pub const max_timestamp = 16 * 1024;
pub const max_snapshot = 2 * 1024 * 1024;
pub const max_targets = 8 * 1024 * 1024;
/// Nesting of arrays and objects in any JSON document.
pub const max_json_depth = 24;
/// Keys of one JSON object. Whoever picks keys that share their place in std's hash map pays n, and has the
/// reader pay n squared. So this is also how many packages a targets role can name.
pub const max_json_keys = 8192;
/// Metadata that its parent gives no hashes for is parsed before anything vouches for it, however long.
pub const max_unhashed = 512 * 1024;
/// Root versions followed in one refresh (spec 5.3.3, "Y").
pub const max_root_rotations = 256;
pub const max_keys = 256;
pub const max_keyids_per_role = 64;
pub const max_signatures = 64;
pub const max_delegated_roles = 1024;
/// Delegated roles visited in one search.
pub const max_delegations_visited = 32;
pub const max_role_name = 256;
pub const max_key_id = 256;
/// What a root calls its repository.
pub const max_repository = 256;
pub const max_version: i64 = 1 << 53;

/// Packages.
pub const max_package = 2 * 1024 * 1024 * 1024;
pub const max_manifest = 4 * 1024 * 1024;
pub const max_files = 20_000;
/// A ustar name (100) plus prefix (155) plus the slash between them.
pub const max_path = 255;
pub const max_link = 100;
pub const max_path_depth = 32;
pub const max_name = 64;
pub const max_version_text = 64;
pub const max_description = 512;
pub const max_depends = 128;

/// The client.
pub const max_installed = 4096;
pub const max_db = 16 * 1024 * 1024;
pub const max_plan = 16 * 1024 * 1024;
pub const max_config = 4 * 1024 * 1024;
/// Package versions tried before the resolver gives up.
pub const max_resolver_steps = 100_000;
