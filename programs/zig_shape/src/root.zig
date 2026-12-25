//! zig_shape: Unicode text shaping and bidirectional layout in pure Zig.
pub const bidi = @import("bidi.zig");
pub const segment = @import("segment.zig");
pub const script = @import("script.zig");
pub const unicode_version = @import("ucd/trie.zig").unicode_version;

pub const Script = script.Script;

test {
    _ = bidi;
    _ = segment;
    _ = script;
}
