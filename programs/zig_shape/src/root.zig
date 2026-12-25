//! zig_shape: Unicode text shaping and bidirectional layout in pure Zig.
pub const bidi = @import("bidi.zig");
pub const segment = @import("segment.zig");
pub const script = @import("script.zig");
pub const paragraph = @import("paragraph.zig");
pub const unicode_version = @import("ucd/trie.zig").unicode_version;

const data = @import("data.zig");
const buffer = @import("buffer.zig");
const face = @import("face.zig");
const plan = @import("plan.zig");
pub const isDefaultIgnorable = @import("unicode.zig").isDefaultIgnorable;
pub const variations = @import("variations.zig");

pub const Script = script.Script;
pub const Tag = data.Tag;
pub const tag = data.tag;
pub const Data = data.Data;
pub const Face = face.Face;
pub const Font = face.Font;
pub const Buffer = buffer.Buffer;
pub const Direction = buffer.Direction;
pub const GlyphFlags = buffer.Flags;
pub const Plan = plan.Plan;
pub const Feature = plan.Feature;
pub const Properties = plan.Properties;
pub const shape = @import("shape.zig").shape;
pub const ShapeError = @import("shape.zig").Error;

test {
    _ = bidi;
    _ = segment;
    _ = script;
    _ = data;
    _ = paragraph;
    _ = @import("layout.zig");
    _ = @import("unicode.zig");
    _ = @import("shape.zig");
}
