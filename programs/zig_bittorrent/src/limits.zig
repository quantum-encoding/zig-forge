//! Every bound on hostile input, in one place.

/// Bencoding: nesting of lists and dictionaries, and values in one document.
pub const max_depth = 48;
pub const max_values = 4 << 20;

/// A torrent file, and the info dictionary in it.
pub const max_metainfo = 256 << 20;
pub const max_files = 200_000;
/// Pieces in one torrent.
pub const max_pieces = 1 << 22;
/// A piece is held in memory until its hash has been checked.
pub const max_piece_length = 64 << 20;
/// Bytes of all files together.
pub const max_total = 1 << 50;
pub const max_component = 255;
/// A whole path with its slashes, the torrent's name included.
pub const max_path = 1023;
pub const max_path_depth = 32;
pub const max_trackers = 64;
pub const max_url = 2048;

/// Magnet links.
pub const max_magnet = 16 << 10;
pub const max_magnet_peers = 64;
