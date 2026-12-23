//! The fonts pages are drawn with (FONTS.md), embedded. Inter Regular and JetBrains Mono
//! Regular come from zfont.
pub const inter_bold: []const u8 = @embedFile("Inter-Bold.ttf");
pub const inter_italic: []const u8 = @embedFile("Inter-Italic.ttf");
pub const inter_bold_italic: []const u8 = @embedFile("Inter-BoldItalic.ttf");
pub const mono_bold: []const u8 = @embedFile("JetBrainsMono-Bold.ttf");
pub const mono_italic: []const u8 = @embedFile("JetBrainsMono-Italic.ttf");
pub const mono_bold_italic: []const u8 = @embedFile("JetBrainsMono-BoldItalic.ttf");
pub const serif_regular: []const u8 = @embedFile("LiberationSerif-Regular.ttf");
pub const serif_bold: []const u8 = @embedFile("LiberationSerif-Bold.ttf");
pub const serif_italic: []const u8 = @embedFile("LiberationSerif-Italic.ttf");
pub const serif_bold_italic: []const u8 = @embedFile("LiberationSerif-BoldItalic.ttf");
