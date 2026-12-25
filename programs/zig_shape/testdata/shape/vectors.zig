//! Shaping vectors and the fonts they use; tools/pack_vectors.py writes them.
pub const aots = @embedFile("aots.txt");
pub const aots_index = @embedFile("aots.idx");
pub const aots_fonts = @embedFile("aots.fonts.xz");
pub const text_rendering = @embedFile("text-rendering.txt");
pub const text_rendering_index = @embedFile("text-rendering.idx");
pub const text_rendering_fonts = @embedFile("text-rendering.fonts.xz");
pub const noto = @embedFile("noto.txt");
pub const noto_index = @embedFile("noto.idx");
pub const noto_fonts = @embedFile("noto.fonts.xz");
pub const made = @embedFile("made.txt");
pub const made_index = @embedFile("made.idx");
pub const made_fonts = @embedFile("made.fonts.xz");
pub const random = @embedFile("random.txt");
pub const random_index = @embedFile("random.idx");
pub const random_fonts = @embedFile("random.fonts.xz");
/// A few bytes to start the fuzzer from.
pub const aots_seed = "\x00\x01\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00GSUB";
