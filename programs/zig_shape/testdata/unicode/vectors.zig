//! The Unicode 18.0.0 conformance files, xz-compressed, and how many tests each holds.
pub const grapheme = @embedFile("GraphemeBreakTest.txt.xz");
pub const word = @embedFile("WordBreakTest.txt.xz");
pub const line = @embedFile("LineBreakTest.txt.xz");
pub const bidi = @embedFile("BidiTest.txt.xz");
pub const bidi_character = @embedFile("BidiCharacterTest.txt.xz");

pub const grapheme_lines: usize = 853;
pub const word_lines: usize = 1944;
pub const line_lines: usize = 19346;
pub const bidi_cases: usize = 770241;
pub const bidi_character_lines: usize = 91707;
pub const script_pango = @embedFile("script-pango.txt");
