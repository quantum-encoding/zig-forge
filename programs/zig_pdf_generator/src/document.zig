//! PDF Document Builder
//!
//! Low-level PDF-1.4 document writer with support for:
//! - Pages with content streams
//! - Text rendering with built-in fonts
//! - Image embedding (JPEG, PNG via raw embedding)
//! - Vector graphics (lines, rectangles, paths)
//! - Color support (RGB, grayscale)
//!
//! PDF Structure:
//! %PDF-1.4
//! 1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
//! 2 0 obj << /Type /Pages /Kids [...] /Count N >> endobj
//! 3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [...] /Contents X 0 R /Resources << ... >> >> endobj
//! ...
//! xref
//! trailer
//! %%EOF

const std = @import("std");
const warnings = @import("warnings.zig");
const DeflateState = @import("deflate_state.zig").DeflateState;
const pdf_crypt = @import("pdf_crypt.zig");

/// /P permissions: 0xFFFFFFFC — all permissions granted (reserved bits 1–2 = 0).
pub const DEFAULT_PERMS: i32 = -4;

/// Standard-encryption state attached to a PdfDocument (AES-256 /V5 /R6).
pub const Encryption = struct {
    dict: pdf_crypt.EncryptDict,
    doc_id: [16]u8, // trailer /ID (and /ID[1])
    // CSPRNG for per-object IVs, seeded from the caller's seed. Deterministic
    // given the seed (so a fixed seed yields a reproducible file for tests).
    prng: std.Random.DefaultCsprng,
};

// =============================================================================
// Constants
// =============================================================================

/// A4 page dimensions in points (72 points = 1 inch)
pub const A4_WIDTH: f32 = 595.276;
pub const A4_HEIGHT: f32 = 841.890;

/// Largest page side, in points (PDF 32000-1:2008, annex C).
pub const MAX_PAGE_SIDE: f32 = 14_400;

/// Letter page dimensions
pub const LETTER_WIDTH: f32 = 612.0;
pub const LETTER_HEIGHT: f32 = 792.0;

// Bounds on what one document may hold. Going past one is an error, from the
// call that adds the item or from `build`; nothing is dropped or replaced.
const MAX_PAGES = 1024;
const MAX_FONTS = std.enums.values(Font).len;
const MAX_IMAGES = 1024;
const MAX_EXTGSTATES = 128;
const MAX_SHADINGS = 1024;
/// Clickable links. Each costs one object of about 150 bytes, so the bound
/// only stops a hostile body from growing the file without end.
pub const MAX_ANNOTATIONS = 20_000;
/// Every object the bounds above allow, with form fields on top.
const MAX_OBJECTS = 1 << 20;

/// `prefix` followed by 0, 1, 2, … as comptime strings: resource names that
/// stay valid for the life of the program.
fn resourceNames(comptime prefix: []const u8, comptime n: usize) [n][]const u8 {
    @setEvalBranchQuota(n * 400);
    var out: [n][]const u8 = undefined;
    for (&out, 0..) |*name, i| name.* = prefix ++ std.fmt.comptimePrint("{d}", .{i});
    return out;
}
const font_names = resourceNames("F", MAX_FONTS);
const image_names = resourceNames("Im", MAX_IMAGES);
const extgstate_names = resourceNames("G", MAX_EXTGSTATES);
const shading_names = resourceNames("Sh", MAX_SHADINGS);

// =============================================================================
// PDF Object Types
// =============================================================================

pub const PageSize = struct {
    width: f32,
    height: f32,

    pub const a4 = PageSize{ .width = A4_WIDTH, .height = A4_HEIGHT };
    pub const letter = PageSize{ .width = LETTER_WIDTH, .height = LETTER_HEIGHT };
};

pub const Color = struct {
    r: f32, // 0.0 - 1.0
    g: f32,
    b: f32,

    pub const black = Color{ .r = 0, .g = 0, .b = 0 };
    pub const white = Color{ .r = 1, .g = 1, .b = 1 };
    pub const red = Color{ .r = 1, .g = 0, .b = 0 };
    pub const green = Color{ .r = 0, .g = 1, .b = 0 };
    pub const blue = Color{ .r = 0, .g = 0, .b = 1 };

    /// Parse a hex colour: "#b39a7d", "b39a7d" or the short form "#abc"
    /// (each digit doubled). Anything else is black.
    pub fn fromHex(hex: []const u8) Color {
        var start: usize = 0;
        if (hex.len > 0 and hex[0] == '#') {
            start = 1;
        }

        if (hex.len - start == 3) {
            var c: [3]f32 = undefined;
            for (&c, hex[start..]) |*v, digit| {
                const d = std.fmt.charToDigit(digit, 16) catch return Color.black;
                v.* = @as(f32, @floatFromInt(@as(u16, d) * 17)) / 255.0;
            }
            return .{ .r = c[0], .g = c[1], .b = c[2] };
        }
        if (hex.len - start < 6) return Color.black;

        const r = std.fmt.parseInt(u8, hex[start .. start + 2], 16) catch 0;
        const g = std.fmt.parseInt(u8, hex[start + 2 .. start + 4], 16) catch 0;
        const b_val = std.fmt.parseInt(u8, hex[start + 4 .. start + 6], 16) catch 0;

        return Color{
            .r = @as(f32, @floatFromInt(r)) / 255.0,
            .g = @as(f32, @floatFromInt(g)) / 255.0,
            .b = @as(f32, @floatFromInt(b_val)) / 255.0,
        };
    }
};

/// Near-equality for two colours (used to dedup shading registrations).
fn colorEq(a: Color, b: Color) bool {
    return @abs(a.r - b.r) < 0.002 and @abs(a.g - b.g) < 0.002 and @abs(a.b - b.b) < 0.002;
}

/// A registered axial (type-2) gradient — the primitive behind the Liquid
/// Glass wash and panel sheens. Painted with the `sh` operator inside a clip.
/// Coords are absolute user-space points (the renderer never scales the CTM),
/// and both ends extend so the end colours hold beyond the gradient axis.
const Shading = struct {
    c0: Color,
    c1: Color,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
};

/// Decode one printed character from `text` at `*pos` and return the
/// WinAnsiEncoding byte that draws it. Advances `*pos` past the bytes used.
///
/// The fonts hold only the WinAnsi characters, so:
///   - a base letter followed by a combining accent is read as the accented
///     letter ("e" + U+0301 is é), or as the bare letter when WinAnsi has no
///     such letter;
///   - characters that print nothing (zero-width marks, soft hyphens) are
///     skipped along with the character before them;
///   - `nearestWinAnsi` stands in for other characters where there is a close
///     one (− is -, Ł is L);
///   - anything left is '?'.
pub fn utf8ToWinAnsi(text: []const u8, pos: *usize) u8 {
    while (invisibleLen(text, pos.*)) |n| pos.* += n;
    if (pos.* >= text.len) return ' '; // only invisible characters were left
    var c = decodeWinAnsi(text, pos);
    while (pos.* < text.len and text[pos.*] >= 0x80) {
        if (invisibleLen(text, pos.*)) |n| {
            pos.* += n;
        } else if (combiningMark(text, pos.*)) |mark| {
            c = composeWinAnsi(c, mark) orelse c;
            pos.* += 2;
        } else break;
    }
    return c;
}

/// Byte length of the character at `i` when it prints nothing: soft hyphen,
/// zero-width space/joiners, directional marks, word joiner, variation
/// selectors, byte-order mark.
pub fn invisibleLen(text: []const u8, i: usize) ?usize {
    if (i >= text.len or text[i] < 0xC2) return null;
    if (text[i] == 0xC2) return if (i + 1 < text.len and text[i + 1] == 0xAD) 2 else null;
    if (text[i] < 0xE0 or text[i] >= 0xF0 or i + 2 >= text.len) return null;
    const cp = (@as(u21, text[i] & 0x0F) << 12) | (@as(u21, text[i + 1] & 0x3F) << 6) | (text[i + 2] & 0x3F);
    return switch (cp) {
        0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFE00...0xFE0F, 0xFEFF => 3,
        else => null,
    };
}

/// The combining accent (U+0300..U+036F) at `i`, or null.
fn combiningMark(text: []const u8, i: usize) ?u16 {
    if (i + 1 >= text.len or (text[i] != 0xCC and text[i] != 0xCD)) return null;
    const cp = (@as(u16, text[i] & 0x1F) << 6) | (text[i + 1] & 0x3F);
    return if (cp >= 0x0300 and cp <= 0x036F) cp else null;
}

/// The WinAnsi letter for `base` with the combining accent `mark` over it.
fn composeWinAnsi(base: u8, mark: u16) ?u8 {
    // Base letters, and the WinAnsi byte of each with the accent, in order.
    const row: [2][]const u8 = switch (mark) {
        0x0300 => .{ "AEIOUaeiou", "\xC0\xC8\xCC\xD2\xD9\xE0\xE8\xEC\xF2\xF9" }, // grave
        0x0301 => .{ "AEIOUYaeiouy", "\xC1\xC9\xCD\xD3\xDA\xDD\xE1\xE9\xED\xF3\xFA\xFD" }, // acute
        0x0302 => .{ "AEIOUaeiou", "\xC2\xCA\xCE\xD4\xDB\xE2\xEA\xEE\xF4\xFB" }, // circumflex
        0x0303 => .{ "ANOano", "\xC3\xD1\xD5\xE3\xF1\xF5" }, // tilde
        0x0308 => .{ "AEIOUYaeiouy", "\xC4\xCB\xCF\xD6\xDC\x9F\xE4\xEB\xEF\xF6\xFC\xFF" }, // diaeresis
        0x030A => .{ "Aa", "\xC5\xE5" }, // ring
        0x030C => .{ "SZsz", "\x8A\x8E\x9A\x9E" }, // caron
        0x0327 => .{ "Cc", "\xC7\xE7" }, // cedilla
        else => return null,
    };
    const at = std.mem.indexOfScalar(u8, row[0], base) orelse return null;
    return row[1][at];
}

/// The WinAnsi character closest to a code point WinAnsi does not have, or
/// '?'. Letters lose only their accent; punctuation keeps its meaning.
fn nearestWinAnsi(cp: u21) u8 {
    return switch (cp) {
        0x2212, 0x2010, 0x2011, 0x02D7, 0xFE63, 0xFF0D => '-', // minus, hyphens
        0x2012 => 0x96, // figure dash
        0x2015 => 0x97, // horizontal bar
        0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => ' ',
        0x2032, 0x201B, 0x02B9, 0x02BC => '\'',
        0x2033, 0x201F, 0x02BA => '"',
        0x2044, 0x2215 => '/',
        0x2024 => '.',
        0x2219, 0x22C5, 0x2027 => 0xB7, // dot operator
        0x2217 => '*',
        0x223C => '~',
        0x25CF, 0x2043, 0x25E6, 0x25AA => 0x95, // bullets
        0x03BC => 0xB5, // Greek mu as the micro sign
        0x212B => 0xC5, // angstrom sign
        // Latin Extended-A
        0x0100, 0x0102, 0x0104, 0x01CD => 'A',
        0x0101, 0x0103, 0x0105, 0x01CE => 'a',
        0x0106, 0x0108, 0x010A, 0x010C => 'C',
        0x0107, 0x0109, 0x010B, 0x010D => 'c',
        0x010E => 'D',
        0x0110 => 0xD0, // Đ draws like Ð
        0x010F, 0x0111 => 'd',
        0x0112, 0x0114, 0x0116, 0x0118, 0x011A, 0x1EBC => 'E',
        0x0113, 0x0115, 0x0117, 0x0119, 0x011B, 0x1EBD => 'e',
        0x011C, 0x011E, 0x0120, 0x0122 => 'G',
        0x011D, 0x011F, 0x0121, 0x0123 => 'g',
        0x0124, 0x0126 => 'H',
        0x0125, 0x0127 => 'h',
        0x0128, 0x012A, 0x012C, 0x012E, 0x0130 => 'I',
        0x0129, 0x012B, 0x012D, 0x012F, 0x0131 => 'i',
        0x0134 => 'J',
        0x0135 => 'j',
        0x0136 => 'K',
        0x0137 => 'k',
        0x0139, 0x013B, 0x013D, 0x013F, 0x0141 => 'L',
        0x013A, 0x013C, 0x013E, 0x0140, 0x0142 => 'l',
        0x0143, 0x0145, 0x0147 => 'N',
        0x0144, 0x0146, 0x0148 => 'n',
        0x014C, 0x014E => 'O',
        0x0150 => 0xD6, // Ő as Ö
        0x014D, 0x014F => 'o',
        0x0151 => 0xF6, // ő as ö
        0x0154, 0x0156, 0x0158 => 'R',
        0x0155, 0x0157, 0x0159 => 'r',
        0x015A, 0x015C, 0x015E, 0x0218 => 'S',
        0x015B, 0x015D, 0x015F, 0x0219 => 's',
        0x0162, 0x0164, 0x0166, 0x021A => 'T',
        0x0163, 0x0165, 0x0167, 0x021B => 't',
        0x0168, 0x016A, 0x016C, 0x016E, 0x0172 => 'U',
        0x0170 => 0xDC, // Ű as Ü
        0x0169, 0x016B, 0x016D, 0x016F, 0x0173 => 'u',
        0x0171 => 0xFC, // ű as ü
        0x0174 => 'W',
        0x0175 => 'w',
        0x0176 => 'Y',
        0x0177 => 'y',
        0x0179, 0x017B => 'Z',
        0x017A, 0x017C => 'z',
        else => '?',
    };
}

/// The WinAnsi byte for the single code point at `*pos`.
fn decodeWinAnsi(text: []const u8, pos: *usize) u8 {
    const i = pos.*;
    const b0 = text[i];

    // ASCII: 1-byte sequence, pass through directly
    if (b0 < 0x80) {
        pos.* = i + 1;
        return b0;
    }

    // 2-byte sequence: 110xxxxx 10xxxxxx → U+0080..U+07FF
    if (b0 >= 0xC0 and b0 < 0xE0 and i + 1 < text.len) {
        const cp: u16 = (@as(u16, b0 & 0x1F) << 6) | (text[i + 1] & 0x3F);
        pos.* = i + 2;
        // U+00A0..U+00FF map 1:1 to WinAnsiEncoding byte values
        if (cp >= 0x00A0 and cp <= 0x00FF) return @intCast(cp);
        // U+0080..U+009F: Windows-1252 specials (€, smart quotes, etc.)
        return win1252FromCodepoint(cp) orelse nearestWinAnsi(cp);
    }

    // 3-byte sequence: 1110xxxx 10xxxxxx 10xxxxxx → U+0800..U+FFFF
    if (b0 >= 0xE0 and b0 < 0xF0 and i + 2 < text.len) {
        const cp: u21 = (@as(u21, b0 & 0x0F) << 12) |
            (@as(u21, text[i + 1] & 0x3F) << 6) |
            (text[i + 2] & 0x3F);
        pos.* = i + 3;
        // Common Windows-1252 code points in the BMP (€, smart quotes, etc.)
        return win1252FromCodepoint(@intCast(@min(cp, 0xFFFF))) orelse nearestWinAnsi(cp);
    }

    // 4-byte sequence: skip (no WinAnsi mapping for supplementary planes)
    if (b0 >= 0xF0 and i + 3 < text.len) {
        pos.* = i + 4;
        return '?';
    }

    // Invalid/orphan continuation byte — skip one byte
    pos.* = i + 1;
    return '?';
}

/// Map Unicode code points in the Windows-1252 "hole" (U+0080..U+009F are
/// control characters in ISO 8859-1 but printable in Windows-1252) plus
/// common BMP code points (€, smart quotes, em dash, etc.) to their
/// WinAnsiEncoding byte positions.
fn win1252FromCodepoint(cp: u16) ?u8 {
    return switch (cp) {
        0x20AC => 0x80, // €
        0x201A => 0x82, // ‚
        0x0192 => 0x83, // ƒ
        0x201E => 0x84, // „
        0x2026 => 0x85, // …
        0x2020 => 0x86, // †
        0x2021 => 0x87, // ‡
        0x02C6 => 0x88, // ˆ
        0x2030 => 0x89, // ‰
        0x0160 => 0x8A, // Š
        0x2039 => 0x8B, // ‹
        0x0152 => 0x8C, // Œ
        0x017D => 0x8E, // Ž
        0x2018 => 0x91, // '
        0x2019 => 0x92, // '
        0x201C => 0x93, // "
        0x201D => 0x94, // "
        0x2022 => 0x95, // •
        0x2013 => 0x96, // –
        0x2014 => 0x97, // —
        0x02DC => 0x98, // ˜
        0x2122 => 0x99, // ™
        0x0161 => 0x9A, // š
        0x203A => 0x9B, // ›
        0x0153 => 0x9C, // œ
        0x017E => 0x9E, // ž
        0x0178 => 0x9F, // Ÿ
        else => null,
    };
}

const montserrat_metrics = @import("fonts/montserrat_metrics.zig");

pub const Font = enum {
    helvetica,
    helvetica_bold,
    helvetica_oblique,
    helvetica_bold_oblique,
    times_roman,
    times_bold,
    times_italic,
    times_bold_italic,
    courier,
    courier_bold,
    courier_oblique,
    courier_bold_oblique,
    // Custom TrueType — metrics generated by tools/extract_font_metrics.py,
    // TTF bytes embedded at compile time and written into the PDF as
    // /FontFile2 streams with /FlateDecode compression.
    montserrat_regular,
    montserrat_bold,

    pub fn pdfName(self: Font) []const u8 {
        return switch (self) {
            .helvetica => "Helvetica",
            .helvetica_bold => "Helvetica-Bold",
            .helvetica_oblique => "Helvetica-Oblique",
            .helvetica_bold_oblique => "Helvetica-BoldOblique",
            .times_roman => "Times-Roman",
            .times_bold => "Times-Bold",
            .times_italic => "Times-Italic",
            .times_bold_italic => "Times-BoldItalic",
            .courier => "Courier",
            .courier_bold => "Courier-Bold",
            .courier_oblique => "Courier-Oblique",
            .courier_bold_oblique => "Courier-BoldOblique",
            .montserrat_regular => "Montserrat",
            .montserrat_bold => "Montserrat-Bold",
        };
    }

    /// Returns true for fonts that must be embedded as /Subtype /TrueType
    /// with a full /FontDescriptor and /FontFile2. Standard 14 fonts return
    /// false — PDF viewers already know them.
    pub fn isEmbedded(self: Font) bool {
        return switch (self) {
            .montserrat_regular, .montserrat_bold => true,
            else => false,
        };
    }

    /// Returns the raw TTF bytes for embedded fonts, or null for standard fonts.
    /// The bytes are @embedFile'd, so this is a zero-cost lookup.
    pub fn fontFileBytes(self: Font) ?[]const u8 {
        return switch (self) {
            .montserrat_regular => @embedFile("fonts/Montserrat-Regular.ttf"),
            .montserrat_bold    => @embedFile("fonts/Montserrat-Bold.ttf"),
            else => null,
        };
    }

    /// Returns the precomputed PDF-units metrics for embedded fonts, or null
    /// for standard fonts (whose metrics are inline in this enum).
    pub fn embeddedMetrics(self: Font) ?*const montserrat_metrics.FontMetrics {
        return switch (self) {
            .montserrat_regular => &montserrat_metrics.regular,
            .montserrat_bold    => &montserrat_metrics.bold,
            else => null,
        };
    }

    /// Get approximate character width for basic metrics (in 1/1000 of font size)
    pub fn avgCharWidth(self: Font) f32 {
        return switch (self) {
            .helvetica, .helvetica_oblique => 0.52,
            .helvetica_bold, .helvetica_bold_oblique => 0.55,
            .times_roman, .times_italic => 0.45,
            .times_bold, .times_bold_italic => 0.48,
            .courier, .courier_bold, .courier_oblique, .courier_bold_oblique => 0.60,
            .montserrat_regular => 0.55,
            .montserrat_bold => 0.60,
        };
    }

    /// Get WinAnsiEncoding character width in thousandths of an em.
    /// Full 256-entry table from Adobe's AFM metrics for Helvetica.
    pub fn charWidth(self: Font, char: u8) u16 {
        // Helvetica: full WinAnsiEncoding width table (positions 0-255)
        const helvetica_widths = [256]u16{
            // 0-31: control characters (zero width)
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            // 32-47: space ! " # $ % & ' ( ) * + , - . /
            278, 278, 355, 556, 556, 889, 667, 191, 333, 333, 389, 584, 278, 333, 278, 278,
            // 48-63: 0-9 : ; < = > ?
            556, 556, 556, 556, 556, 556, 556, 556, 556, 556, 278, 278, 584, 584, 584, 556,
            // 64-79: @ A-O
            1015, 667, 667, 722, 722, 667, 611, 778, 722, 278, 500, 667, 556, 833, 722, 778,
            // 80-95: P-Z [ \ ] ^ _
            667, 778, 722, 667, 611, 722, 667, 944, 667, 667, 611, 278, 278, 278, 469, 556,
            // 96-111: ` a-o
            333, 556, 556, 500, 556, 556, 278, 556, 556, 222, 222, 500, 222, 833, 556, 556,
            // 112-127: p-~ DEL
            556, 556, 333, 500, 278, 556, 500, 722, 500, 500, 500, 334, 260, 334, 584, 278,
            // 128-143: € . ‚ ƒ „ … † ‡ ˆ ‰ Š ‹ Œ . Ž .
            556, 278, 222, 556, 333, 1000, 556, 556, 333, 1000, 667, 333, 1000, 278, 611, 278,
            // 144-159: . ' ' " " • – — ˜ ™ š › œ . ž Ÿ
            278, 222, 222, 333, 333, 350, 556, 1000, 333, 1000, 500, 333, 944, 278, 500, 667,
            // 160-175: nbsp ¡ ¢ £ ¤ ¥ ¦ § ¨ © ª « ¬ SHY ® ¯
            278, 333, 556, 556, 556, 556, 260, 556, 333, 737, 370, 556, 584, 333, 737, 333,
            // 176-191: ° ± ² ³ ´ µ ¶ · ¸ ¹ º » ¼ ½ ¾ ¿
            400, 584, 333, 333, 333, 556, 537, 278, 333, 333, 365, 556, 834, 834, 834, 611,
            // 192-207: À Á Â Ã Ä Å Æ Ç È É Ê Ë Ì Í Î Ï
            667, 667, 667, 667, 667, 667, 1000, 722, 667, 667, 667, 667, 278, 278, 278, 278,
            // 208-223: Ð Ñ Ò Ó Ô Õ Ö × Ø Ù Ú Û Ü Ý Þ ß
            722, 722, 778, 778, 778, 778, 778, 584, 778, 722, 722, 722, 722, 667, 667, 611,
            // 224-239: à á â ã ä å æ ç è é ê ë ì í î ï
            556, 556, 556, 556, 556, 556, 889, 500, 556, 556, 556, 556, 278, 278, 278, 278,
            // 240-255: ð ñ ò ó ô õ ö ÷ ø ù ú û ü ý þ ÿ
            556, 556, 556, 556, 556, 556, 556, 584, 611, 556, 556, 556, 556, 500, 556, 500,
        };

        const helvetica_bold_widths = [256]u16{
            // 0-31: control characters
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            // 32-47
            278, 333, 474, 556, 556, 889, 722, 238, 333, 333, 389, 584, 278, 333, 278, 278,
            // 48-63
            556, 556, 556, 556, 556, 556, 556, 556, 556, 556, 333, 333, 584, 584, 584, 611,
            // 64-79
            975, 722, 722, 722, 722, 667, 611, 778, 722, 278, 556, 722, 611, 833, 722, 778,
            // 80-95
            667, 778, 722, 667, 611, 722, 667, 944, 667, 667, 611, 333, 278, 333, 584, 556,
            // 96-111
            333, 556, 611, 556, 611, 556, 333, 611, 611, 278, 278, 556, 278, 889, 611, 611,
            // 112-127
            611, 611, 389, 556, 333, 611, 556, 778, 556, 556, 500, 389, 280, 389, 584, 278,
            // 128-143
            556, 278, 278, 556, 389, 1000, 556, 556, 333, 1000, 667, 333, 1000, 278, 611, 278,
            // 144-159
            278, 278, 278, 389, 389, 350, 556, 1000, 333, 1000, 556, 333, 944, 278, 500, 667,
            // 160-175
            278, 333, 556, 556, 556, 556, 280, 556, 333, 737, 370, 556, 584, 333, 737, 333,
            // 176-191
            400, 584, 333, 333, 333, 611, 556, 278, 333, 333, 365, 556, 834, 834, 834, 611,
            // 192-207
            722, 722, 722, 722, 722, 722, 1000, 722, 667, 667, 667, 667, 278, 278, 278, 278,
            // 208-223
            722, 722, 778, 778, 778, 778, 778, 584, 778, 722, 722, 722, 722, 667, 667, 611,
            // 224-239
            556, 556, 556, 556, 556, 556, 889, 556, 556, 556, 556, 556, 278, 278, 278, 278,
            // 240-255
            611, 611, 611, 611, 611, 611, 611, 584, 611, 611, 611, 611, 611, 556, 611, 556,
        };

        const courier_width: u16 = 600;

        // Embedded TrueType fonts read from their generated metrics table.
        if (self.embeddedMetrics()) |m| return m.widths[char];

        return switch (self) {
            .helvetica, .helvetica_oblique => helvetica_widths[char],
            .helvetica_bold, .helvetica_bold_oblique => helvetica_bold_widths[char],
            .times_roman, .times_italic => helvetica_widths[char],
            .times_bold, .times_bold_italic => helvetica_bold_widths[char],
            .courier, .courier_bold, .courier_oblique, .courier_bold_oblique => courier_width,
            .montserrat_regular, .montserrat_bold => unreachable, // handled above
        };
    }

    /// Measure text width in points. Decodes UTF-8 → WinAnsiEncoding.
    pub fn measureText(self: Font, text: []const u8, font_size: f32) f32 {
        var total_width: f32 = 0;
        var i: usize = 0;
        while (i < text.len) {
            const winansi = utf8ToWinAnsi(text, &i);
            total_width += @as(f32, @floatFromInt(self.charWidth(winansi))) * font_size / 1000.0;
        }
        return total_width;
    }

    /// Measure text width in points with character tracking added between glyphs.
    /// Mirrors the PDF `Tc` operator: tracking is added after every glyph
    /// including the last, matching how showText advances the text matrix.
    pub fn measureTracked(self: Font, text: []const u8, font_size: f32, tracking: f32) f32 {
        var total_width: f32 = 0;
        var i: usize = 0;
        var glyph_count: usize = 0;
        while (i < text.len) {
            const winansi = utf8ToWinAnsi(text, &i);
            total_width += @as(f32, @floatFromInt(self.charWidth(winansi))) * font_size / 1000.0;
            glyph_count += 1;
        }
        if (glyph_count > 1) total_width += tracking * @as(f32, @floatFromInt(glyph_count - 1));
        return total_width;
    }
};

// =============================================================================
// Text Wrapping Utilities
// =============================================================================

/// Result of text wrapping - contains lines that fit within max_width
pub const WrappedText = struct {
    lines: [][]const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *WrappedText) void {
        self.allocator.free(self.lines);
    }
};

/// Wrap text to fit within max_width at word boundaries.
/// UTF-8 aware: multi-byte characters are measured as single WinAnsi glyphs.
/// Returns slices into the original UTF-8 text (no string data allocation).
pub fn wrapText(allocator: std.mem.Allocator, text: []const u8, font: Font, font_size: f32, max_width: f32) !WrappedText {
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer lines.deinit(allocator);

    if (text.len == 0) {
        return .{ .lines = try lines.toOwnedSlice(allocator), .allocator = allocator };
    }

    var line_start: usize = 0;
    var last_space: ?usize = null;
    var current_width: f32 = 0;

    var i: usize = 0;
    while (i < text.len) {
        const byte_pos = i;
        const winansi = utf8ToWinAnsi(text, &i);
        // i now points past the consumed UTF-8 bytes
        const char_width = @as(f32, @floatFromInt(font.charWidth(winansi))) * font_size / 1000.0;

        // Track word boundaries (space is always 1 byte in UTF-8)
        if (winansi == ' ') {
            last_space = byte_pos;
        }

        // Check if adding this character exceeds max width
        if (current_width + char_width > max_width and byte_pos > line_start) {
            // Need to wrap
            if (last_space) |space_idx| {
                if (space_idx > line_start) {
                    // Wrap at last space
                    try lines.append(allocator, text[line_start..space_idx]);
                    line_start = space_idx + 1; // Skip the space
                    last_space = null;
                    // Recalculate width from new line start using measureText
                    current_width = font.measureText(text[line_start..i], font_size);
                    continue;
                }
            }
            // No space found - force break at current position (mid-word)
            // Force break at current code point boundary
            try lines.append(allocator, text[line_start..byte_pos]);
            line_start = byte_pos;
            current_width = char_width;
            last_space = null;
        } else {
            current_width += char_width;
        }
    }

    // Add remaining text as final line
    if (line_start < text.len) {
        try lines.append(allocator, text[line_start..]);
    }

    return .{ .lines = try lines.toOwnedSlice(allocator), .allocator = allocator };
}

pub const TextAlign = enum {
    left,
    center,
    right,
};

// =============================================================================
// Image Support
// =============================================================================

pub const ImageFormat = enum {
    jpeg,
    png_rgb,
    png_rgba,
    raw_rgb,
    raw_rgba,
};

pub const Image = struct {
    width: u32,
    height: u32,
    format: ImageFormat,
    data: []const u8,
    object_id: u32 = 0,
    /// Colour components per pixel in a JPEG: 1 grey, 3 colour, 4 CMYK.
    jpeg_components: u8 = 3,
    /// A CMYK JPEG written by Adobe software stores its inks inverted.
    jpeg_inverted: bool = false,
    /// Optional 8-bit alpha plane (width x height bytes, 255 = opaque),
    /// written as the image's /SMask so it composites over what is beneath.
    alpha: ?[]const u8 = null,
};

// =============================================================================
// Content Stream Builder
// =============================================================================

pub const ContentStream = struct {
    buffer: std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) ContentStream {
        return .{
            .buffer = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *ContentStream) void {
        self.buffer.deinit(self.allocator);
    }

    // -------------------------------------------------------------------------
    // Graphics State
    // -------------------------------------------------------------------------

    pub fn saveState(self: *ContentStream) !void {
        try self.buffer.appendSlice(self.allocator, "q\n");
    }

    pub fn restoreState(self: *ContentStream) !void {
        try self.buffer.appendSlice(self.allocator, "Q\n");
    }

    // -------------------------------------------------------------------------
    // Color Operations
    // -------------------------------------------------------------------------

    pub fn setFillColor(self: *ContentStream, color: Color) !void {
        var buf: [64]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "{d:.3} {d:.3} {d:.3} rg\n", .{ color.r, color.g, color.b }) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);
    }

    pub fn setStrokeColor(self: *ContentStream, color: Color) !void {
        var buf: [64]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "{d:.3} {d:.3} {d:.3} RG\n", .{ color.r, color.g, color.b }) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);
    }

    pub fn setLineWidth(self: *ContentStream, width: f32) !void {
        var buf: [32]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "{d:.2} w\n", .{width}) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);
    }

    // -------------------------------------------------------------------------
    // Path Operations
    // -------------------------------------------------------------------------

    pub fn moveTo(self: *ContentStream, x: f32, y: f32) !void {
        var buf: [64]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "{d:.2} {d:.2} m\n", .{ x, y }) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);
    }

    pub fn lineTo(self: *ContentStream, x: f32, y: f32) !void {
        var buf: [64]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "{d:.2} {d:.2} l\n", .{ x, y }) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);
    }

    pub fn rect(self: *ContentStream, x: f32, y: f32, width: f32, height: f32) !void {
        var buf: [128]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "{d:.2} {d:.2} {d:.2} {d:.2} re\n", .{ x, y, width, height }) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);
    }

    pub fn stroke(self: *ContentStream) !void {
        try self.buffer.appendSlice(self.allocator, "S\n");
    }

    pub fn fill(self: *ContentStream) !void {
        try self.buffer.appendSlice(self.allocator, "f\n");
    }

    pub fn fillStroke(self: *ContentStream) !void {
        try self.buffer.appendSlice(self.allocator, "B\n");
    }

    pub fn closePath(self: *ContentStream) !void {
        try self.buffer.appendSlice(self.allocator, "h\n");
    }

    // -------------------------------------------------------------------------
    // Rectangle Helpers
    // -------------------------------------------------------------------------

    pub fn drawRect(self: *ContentStream, x: f32, y: f32, width: f32, height: f32, fill_color: ?Color, stroke_color: ?Color) !void {
        try self.saveState();

        if (fill_color) |fc| {
            try self.setFillColor(fc);
        }
        if (stroke_color) |sc| {
            try self.setStrokeColor(sc);
        }

        try self.rect(x, y, width, height);

        if (fill_color != null and stroke_color != null) {
            try self.fillStroke();
        } else if (fill_color != null) {
            try self.fill();
        } else {
            try self.stroke();
        }

        try self.restoreState();
    }

    pub fn drawLine(self: *ContentStream, x1: f32, y1: f32, x2: f32, y2: f32, color: Color, width: f32) !void {
        try self.saveState();
        try self.setStrokeColor(color);
        try self.setLineWidth(width);
        try self.moveTo(x1, y1);
        try self.lineTo(x2, y2);
        try self.stroke();
        try self.restoreState();
    }

    // -------------------------------------------------------------------------
    // Text Operations
    // -------------------------------------------------------------------------

    pub fn beginText(self: *ContentStream) !void {
        try self.buffer.appendSlice(self.allocator, "BT\n");
    }

    pub fn endText(self: *ContentStream) !void {
        try self.buffer.appendSlice(self.allocator, "ET\n");
    }

    pub fn setFont(self: *ContentStream, font_id: []const u8, size: f32) !void {
        var buf: [64]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "/{s} {d:.1} Tf\n", .{ font_id, size }) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);
    }

    pub fn setTextPosition(self: *ContentStream, x: f32, y: f32) !void {
        var buf: [64]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "{d:.2} {d:.2} Td\n", .{ x, y }) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);
    }

    pub fn showText(self: *ContentStream, text: []const u8) !void {
        try self.buffer.append(self.allocator, '(');
        // Decode UTF-8 → WinAnsiEncoding, escaping PDF special characters.
        // Each Unicode code point becomes exactly one WinAnsi byte.
        var i: usize = 0;
        while (i < text.len) {
            const c = utf8ToWinAnsi(text, &i);
            switch (c) {
                '(' => try self.buffer.appendSlice(self.allocator, "\\("),
                ')' => try self.buffer.appendSlice(self.allocator, "\\)"),
                '\\' => try self.buffer.appendSlice(self.allocator, "\\\\"),
                else => try self.buffer.append(self.allocator, c),
            }
        }
        try self.buffer.appendSlice(self.allocator, ") Tj\n");
    }

    /// Draw text at position with font
    pub fn drawText(self: *ContentStream, text: []const u8, x: f32, y: f32, font_id: []const u8, size: f32, color: Color) !void {
        try self.saveState();
        try self.setFillColor(color);
        try self.beginText();
        try self.setFont(font_id, size);
        try self.setTextPosition(x, y);
        try self.showText(text);
        try self.endText();
        try self.restoreState();
    }

    /// Draw text anchored at its RIGHT edge: the string ends at `right_x` and
    /// grows leftward (|<<<<|), so a long value can't run off the right margin.
    /// `font` must match `font_id` (it's used only to measure the width).
    pub fn drawTextRightAligned(self: *ContentStream, text: []const u8, right_x: f32, y: f32, font_id: []const u8, font: Font, size: f32, color: Color) !void {
        const w = font.measureText(text, size);
        try self.drawText(text, right_x - w, y, font_id, size, color);
    }

    /// Draw text with character tracking (PDF Tc operator). `tracking` is in points
    /// and is added between every pair of consecutive glyphs. Use with
    /// `Font.measureTracked` to position/centre the result correctly.
    pub fn drawTrackedText(self: *ContentStream, text: []const u8, x: f32, y: f32, font_id: []const u8, size: f32, tracking: f32, color: Color) !void {
        try self.saveState();
        try self.setFillColor(color);
        try self.beginText();
        try self.setFont(font_id, size);
        var buf: [32]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "{d:.3} Tc\n", .{tracking}) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);
        try self.setTextPosition(x, y);
        try self.showText(text);
        try self.endText();
        try self.restoreState();
    }

    // -------------------------------------------------------------------------
    // Image Operations
    // -------------------------------------------------------------------------

    pub fn drawImage(self: *ContentStream, image_id: []const u8, x: f32, y: f32, width: f32, height: f32) !void {
        try self.saveState();
        // Transformation matrix: scale and translate
        var buf: [128]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "{d:.2} 0 0 {d:.2} {d:.2} {d:.2} cm\n", .{ width, height, x, y }) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);

        var buf2: [32]u8 = undefined;
        const len2 = std.fmt.bufPrint(&buf2, "/{s} Do\n", .{image_id}) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len2);

        try self.restoreState();
    }

    /// Apply an ExtGState (graphics state) by resource name. Typically used
    /// to set non-stroke alpha for a watermark: pair with `saveState` /
    /// `restoreState` to scope the effect.
    pub fn setExtGState(self: *ContentStream, gs_id: []const u8) !void {
        var buf: [32]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "/{s} gs\n", .{gs_id}) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);
    }

    /// Draw an image with non-stroke alpha. `gs_id` should have been
    /// obtained from `PdfDocument.getOpacityExtGStateId`. The state change
    /// is bracketed by q…Q so later drawing is unaffected.
    pub fn drawImageWithOpacity(
        self: *ContentStream,
        image_id: []const u8,
        gs_id: []const u8,
        x: f32,
        y: f32,
        width: f32,
        height: f32,
    ) !void {
        try self.saveState();
        try self.setExtGState(gs_id);
        var buf: [128]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "{d:.2} 0 0 {d:.2} {d:.2} {d:.2} cm\n", .{ width, height, x, y }) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);
        var buf2: [32]u8 = undefined;
        const len2 = std.fmt.bufPrint(&buf2, "/{s} Do\n", .{image_id}) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len2);
        try self.restoreState();
    }

    // -------------------------------------------------------------------------
    // Clipping & Axial Shading (Liquid Glass materials)
    // -------------------------------------------------------------------------

    /// Intersect the clip region with a rectangle, then discard the path
    /// (`W n`). Scope with saveState/restoreState so the clip is reverted.
    pub fn clipRect(self: *ContentStream, x: f32, y: f32, width: f32, height: f32) !void {
        try self.rect(x, y, width, height);
        try self.buffer.appendSlice(self.allocator, "W n\n");
    }

    /// Intersect the clip region with a rounded rectangle, then discard the
    /// path. Used to confine a wash or sheen to a glass panel's rounded
    /// silhouette. Scope with saveState/restoreState.
    pub fn clipRoundedRect(self: *ContentStream, x: f32, y: f32, width: f32, height: f32, radius: f32) !void {
        try self.roundedRectPath(x, y, width, height, radius);
        try self.buffer.appendSlice(self.allocator, "W n\n");
    }

    /// Paint an axial (type-2) shading across the current clip region. `id`
    /// is a resource name from PdfDocument.getAxialShadingId. Bracket the clip
    /// setup and this call in saveState/restoreState so later drawing (and the
    /// clip) is unaffected.
    pub fn paintShading(self: *ContentStream, id: []const u8) !void {
        var buf: [32]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "/{s} sh\n", .{id}) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);
    }

    // -------------------------------------------------------------------------
    // Button Component (for clickable payment links)
    // -------------------------------------------------------------------------

    /// Draw a styled button with centered text
    /// Returns the button bounds for link annotation: (x1, y1, x2, y2)
    pub fn drawButton(
        self: *ContentStream,
        text: []const u8,
        x: f32,
        y: f32,
        width: f32,
        height: f32,
        font_id: []const u8,
        font_size: f32,
        bg_color: Color,
        text_color: Color,
        border_radius: f32,
    ) !struct { x1: f32, y1: f32, x2: f32, y2: f32 } {
        try self.saveState();

        // Draw button background
        if (border_radius > 0) {
            // Rounded rectangle using bezier curves
            try self.drawRoundedRect(x, y, width, height, border_radius, bg_color);
        } else {
            // Simple rectangle
            try self.setFillColor(bg_color);
            try self.rect(x, y, width, height);
            try self.fill();
        }

        // Calculate text centering
        // Approximate character width: 0.5 * font_size for most fonts
        const text_width = @as(f32, @floatFromInt(text.len)) * font_size * 0.5;
        const text_x = x + (width - text_width) / 2;
        const text_y = y + (height - font_size) / 2 + font_size * 0.2; // Baseline adjustment

        // Draw centered text
        try self.setFillColor(text_color);
        try self.beginText();
        try self.setFont(font_id, font_size);
        try self.setTextPosition(text_x, text_y);
        try self.showText(text);
        try self.endText();

        try self.restoreState();

        // Return bounds for link annotation (PDF coordinates)
        return .{
            .x1 = x,
            .y1 = y,
            .x2 = x + width,
            .y2 = y + height,
        };
    }

    /// Draw a rounded rectangle (filled)
    pub fn drawRoundedRect(self: *ContentStream, x: f32, y: f32, width: f32, height: f32, radius: f32, color: Color) !void {
        try self.drawRoundedRectEx(x, y, width, height, radius, color, null, 1.0);
    }

    /// Rounded rectangle with independent fill and stroke (either optional) —
    /// the "squircle card" primitive: pass fill=null + a light stroke for the
    /// bordered card look, or both for a filled chip with an outline.
    pub fn drawRoundedRectEx(self: *ContentStream, x: f32, y: f32, width: f32, height: f32, radius: f32, fill_color: ?Color, stroke_color: ?Color, stroke_width: f32) !void {
        if (fill_color == null and stroke_color == null) return;
        try self.saveState();
        if (fill_color) |fc| try self.setFillColor(fc);
        if (stroke_color) |sc| {
            try self.setStrokeColor(sc);
            try self.setLineWidth(stroke_width);
        }
        try self.roundedRectPath(x, y, width, height, radius);
        if (fill_color != null and stroke_color != null) {
            try self.fillStroke();
        } else if (fill_color != null) {
            try self.fill();
        } else {
            try self.stroke();
        }
        try self.restoreState();
    }

    /// Emit the rounded-rect bezier path (no paint op).
    fn roundedRectPath(self: *ContentStream, x: f32, y: f32, width: f32, height: f32, radius: f32) !void {
        const r = @min(radius, @min(width, height) / 2);

        // Bezier control point factor for circular arc approximation
        const k: f32 = 0.5522847498; // (4/3) * tan(pi/8)

        // Start at bottom-left corner (after radius)
        try self.moveTo(x + r, y);

        // Bottom edge
        try self.lineTo(x + width - r, y);
        // Bottom-right corner
        try self.curveTo(
            x + width - r + r * k,
            y,
            x + width,
            y + r - r * k,
            x + width,
            y + r,
        );

        // Right edge
        try self.lineTo(x + width, y + height - r);
        // Top-right corner
        try self.curveTo(
            x + width,
            y + height - r + r * k,
            x + width - r + r * k,
            y + height,
            x + width - r,
            y + height,
        );

        // Top edge
        try self.lineTo(x + r, y + height);
        // Top-left corner
        try self.curveTo(
            x + r - r * k,
            y + height,
            x,
            y + height - r + r * k,
            x,
            y + height - r,
        );

        // Left edge
        try self.lineTo(x, y + r);
        // Bottom-left corner
        try self.curveTo(
            x,
            y + r - r * k,
            x + r - r * k,
            y,
            x + r,
            y,
        );

        try self.closePath();
    }

    /// Cubic Bezier curve
    fn curveTo(self: *ContentStream, x1: f32, y1: f32, x2: f32, y2: f32, x3: f32, y3: f32) !void {
        var buf: [128]u8 = undefined;
        const len = std.fmt.bufPrint(&buf, "{d:.2} {d:.2} {d:.2} {d:.2} {d:.2} {d:.2} c\n", .{ x1, y1, x2, y2, x3, y3 }) catch return error.BufferTooSmall;
        try self.buffer.appendSlice(self.allocator, len);
    }

    /// Draw a circle using Bezier curves
    /// center_x, center_y: center of the circle
    /// radius: radius of the circle
    pub fn drawCircle(self: *ContentStream, center_x: f32, center_y: f32, radius: f32, fill_color: ?Color, stroke_color: ?Color) !void {
        try self.saveState();

        if (fill_color) |fc| {
            try self.setFillColor(fc);
        }
        if (stroke_color) |sc| {
            try self.setStrokeColor(sc);
        }

        // Bezier control point factor for circular arc approximation
        // (4/3) * tan(pi/8) gives us a good approximation of a circle with 4 cubic Bezier curves
        const k: f32 = 0.5522847498;
        const k_radius = k * radius;

        // Start at the rightmost point of the circle
        try self.moveTo(center_x + radius, center_y);

        // Top-right arc
        try self.curveTo(
            center_x + radius,
            center_y + k_radius,
            center_x + k_radius,
            center_y + radius,
            center_x,
            center_y + radius,
        );

        // Top-left arc
        try self.curveTo(
            center_x - k_radius,
            center_y + radius,
            center_x - radius,
            center_y + k_radius,
            center_x - radius,
            center_y,
        );

        // Bottom-left arc
        try self.curveTo(
            center_x - radius,
            center_y - k_radius,
            center_x - k_radius,
            center_y - radius,
            center_x,
            center_y - radius,
        );

        // Bottom-right arc
        try self.curveTo(
            center_x + k_radius,
            center_y - radius,
            center_x + radius,
            center_y - k_radius,
            center_x + radius,
            center_y,
        );

        try self.closePath();

        if (fill_color != null and stroke_color != null) {
            try self.fillStroke();
        } else if (fill_color != null) {
            try self.fill();
        } else {
            try self.stroke();
        }

        try self.restoreState();
    }

    pub fn getContent(self: *const ContentStream) []const u8 {
        return self.buffer.items;
    }
};

// =============================================================================
// PDF Document
// =============================================================================

/// Link annotation for clickable URLs in PDF
pub const LinkAnnotation = struct {
    x1: f32,
    y1: f32,
    x2: f32,
    y2: f32,
    url: []const u8,
    /// Zero-based index of the page this annotation belongs to. Set from
    /// `current_annotation_page` at add time so multi-page documents attach
    /// links to the correct page (not always page 0).
    page: u32 = 0,
};

const MAX_CUSTOM_META = 4;

/// A fillable AcroForm field: a box a reader types into, or a checkbox they
/// tick, in any PDF viewer. `PdfDocument.addFormField` records one; `build`
/// writes it as a merged field + widget annotation on its page, lists it in
/// the catalog's /AcroForm /Fields, and gives it an appearance stream (/AP /N)
/// so the box draws even in a viewer that never generates appearances itself.
pub const FormField = struct {
    pub const Kind = enum { text, checkbox };

    kind: Kind = .text,
    /// Partial field name (/T). Unique in the document, non-empty, and free of
    /// '.', which PDF reserves to join the names of nested fields. A reader
    /// reports the typed value under this name.
    name: []const u8,
    /// Zero-based index of the page the field sits on.
    page: u32 = 0,
    /// Rectangle in PDF user space (origin bottom-left), in points.
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    /// Text field: the value it opens with (/V and /DV); empty is a blank box.
    value: []const u8 = "",
    /// Checkbox: whether it opens ticked.
    checked: bool = false,
    /// Text field: text size in points. 0 lets the viewer fit the text to the
    /// box (/DA "0 Tf"); the appearance stream then sizes it to the height.
    font_size: f32 = 10,
    /// Colour of the typed text, and of a checkbox's tick.
    text_color: Color = Color.black,
    /// Text field: horizontal alignment of the text (/Q).
    text_align: TextAlign = .left,
    /// Text field: accept several lines (field flag Multiline).
    multiline: bool = false,
    /// Text field: maximum number of characters (/MaxLen); 0 is no limit.
    max_length: u32 = 0,
    /// Outline colour (/MK /BC); null draws no outline.
    border_color: ?Color = Color{ .r = 0.4, .g = 0.4, .b = 0.4 },
    border_width: f32 = 1,
    /// Fill behind the field (/MK /BG); null leaves the page showing through.
    background_color: ?Color = null,
    /// Shown by viewers as the field's tooltip and read as its accessible
    /// name (/TU). Empty writes none.
    tooltip: []const u8 = "",
    read_only: bool = false,
    required: bool = false,
};

/// Field flags (/Ff): PDF 32000-1:2008, "Field flags common to all field
/// types" and "Field flags specific to text fields".
const FF_READ_ONLY: u32 = 1 << 0;
const FF_REQUIRED: u32 = 1 << 1;
const FF_MULTILINE: u32 = 1 << 12;

/// Annotation flag Print (/F 4): the widget prints and is not hidden.
const ANNOT_FLAG_PRINT: u32 = 4;

/// PDF /Info dictionary metadata
pub const PdfInfo = struct {
    title: ?[]const u8 = null,
    author: ?[]const u8 = null,
    subject: ?[]const u8 = null,
    keywords: ?[]const u8 = null,
    creator: ?[]const u8 = null,
    producer: ?[]const u8 = null,
    creation_date: ?[]const u8 = null,
    custom_keys: [MAX_CUSTOM_META]struct { key: []const u8, value: []const u8 } = undefined,
    custom_count: u8 = 0,

    pub fn addCustom(self: *PdfInfo, key: []const u8, value: []const u8) void {
        if (self.custom_count < MAX_CUSTOM_META) {
            self.custom_keys[self.custom_count] = .{ .key = key, .value = value };
            self.custom_count += 1;
        }
    }
};

pub const ResourceError = error{ TooManyFonts, TooManyOpacities, TooManyShadings, OutOfMemory };

pub const PdfDocument = struct {
    allocator: std.mem.Allocator,
    page_size: PageSize,

    // Object tracking
    objects: std.ArrayListUnmanaged([]u8),
    /// Byte offset of each object, indexed by object number.
    object_offsets: std.ArrayListUnmanaged(u32),
    next_object_id: u32,

    // Fonts
    font_ids: [MAX_FONTS]Font,
    font_count: u8,

    // Images
    images: std.ArrayListUnmanaged(Image) = .empty,
    image_count: u16,

    // ExtGState entries — currently only /ca (non-stroke alpha) is tracked.
    // Each unique opacity value gets its own resource so callers can reference
    // it via "/Gn gs" in a content stream.
    extgstate_opacities: [MAX_EXTGSTATES]f32,
    extgstate_count: u16,

    // Axial shadings (type-2 gradients) — the Liquid Glass wash + panel sheens.
    // Each unique (colours + coords) tuple gets one resource, referenced via
    // "/Shn sh" in a content stream after a clip is set.
    shadings: std.ArrayListUnmanaged(Shading) = .empty,
    shading_count: u16,

    // Pages: each one's content stream and its size.
    page_content_ids: std.ArrayListUnmanaged(u32) = .empty,
    page_sizes: std.ArrayListUnmanaged(PageSize) = .empty,
    page_count: u16,

    // A resource request past its bound, reported by `build`: the lookups that
    // hand out resource names cannot return an error themselves.
    resource_error: ?ResourceError = null,

    // Link annotations (clickable URLs). The URLs are copies owned by
    // `allocator`, freed in deinit.
    annotations: std.ArrayListUnmanaged(LinkAnnotation) = .empty,
    // Page index that subsequent addLinkAnnotation calls attach to. Multi-page
    // renderers bump this as they move to each page; single-page callers leave
    // it at 0.
    current_annotation_page: u32 = 0,

    // Fillable form fields, in the order added. Their name, value and tooltip
    // are copies owned by `allocator`, freed in deinit.
    form_fields: std.ArrayListUnmanaged(FormField) = .empty,

    // PDF metadata (/Info dictionary)
    info: ?PdfInfo = null,

    // Optional standard encryption (AES-256 /V5 /R6). When set, build() emits an
    // /Encrypt dict + /ID and encrypts every stream and string with the file key.
    encryption: ?Encryption = null,

    // Output buffer
    output: std.ArrayListUnmanaged(u8),

    pub fn init(allocator: std.mem.Allocator) PdfDocument {
        warnings.clear();
        return .{
            .allocator = allocator,
            .page_size = PageSize.a4,
            .objects = .empty,
            .object_offsets = .empty,
            .next_object_id = 1,
            .font_ids = undefined,
            .font_count = 0,
            .image_count = 0,
            .extgstate_opacities = undefined,
            .extgstate_count = 0,
            .shading_count = 0,
            .page_count = 0,
            .current_annotation_page = 0,
            .encryption = null,
            .output = .empty,
        };
    }

    /// Enable standard AES-256 (/V5 /R6) encryption. `perms` is the /P bit-field
    /// (default DEFAULT_PERMS allows printing/copying). Random material (file key,
    /// salts) is drawn from the system CSPRNG. Call before `build()`.
    /// `seed` MUST be 32 cryptographically-random bytes in production (the file
    /// key, salts and IVs are derived from it). Tests pass a fixed seed for a
    /// reproducible file. `perms` is the /P bit-field (use DEFAULT_PERMS).
    pub fn enableEncryption(self: *PdfDocument, user_pw: []const u8, owner_pw: []const u8, perms: i32, seed: [32]u8) !void {
        // An all-zero seed yields a predictable file key (the whole point of the
        // CSPRNG seed is to randomize it). Refuse it: this catches both a WASM
        // build with no in-module entropy source (osSeed returns zeros) and a
        // host that forgot to fill its seed buffer. Callers must supply real
        // randomness (native CSPRNG, or the host's crypto.getRandomValues).
        var seed_bits: u8 = 0;
        for (seed) |b| seed_bits |= b;
        if (seed_bits == 0) return error.InsecureSeed;

        var prng = std.Random.DefaultCsprng.init(seed);
        var rnd: pdf_crypt.Randomness = undefined;
        prng.fill(&rnd.file_key);
        prng.fill(&rnd.u_val_salt);
        prng.fill(&rnd.u_key_salt);
        prng.fill(&rnd.o_val_salt);
        prng.fill(&rnd.o_key_salt);
        prng.fill(&rnd.perms_rand);
        const dict = try pdf_crypt.computeEncryptDict(self.allocator, user_pw, owner_pw, perms, true, rnd);
        var id: [16]u8 = undefined;
        prng.fill(&id);
        self.encryption = .{ .dict = dict, .doc_id = id, .prng = prng };
    }

    /// Encrypt a stream/string body for AESV3 (IV ‖ AES-256-CBC) when encryption
    /// is on; otherwise returns the input unchanged. `owned` => caller frees.
    fn encryptBytes(self: *PdfDocument, data: []const u8) !struct { bytes: []const u8, owned: bool } {
        if (self.encryption == null) return .{ .bytes = data, .owned = false };
        var iv: [16]u8 = undefined;
        self.encryption.?.prng.fill(&iv); // unique IV per object
        const out = try pdf_crypt.encryptObject(self.allocator, self.encryption.?.dict.file_key, iv, data);
        return .{ .bytes = out, .owned = true };
    }

    /// Append a PDF string value to `buf`: a literal `(escaped)` normally, or an
    /// encrypted hex string `<…>` (IV‖AES-CBC) when encryption is on. Used for
    /// every dict string except those in the /Encrypt dict and the /ID.
    fn appendEncryptableString(self: *PdfDocument, buf: *std.ArrayListUnmanaged(u8), value: []const u8) !void {
        if (self.encryption != null) {
            const e = try self.encryptBytes(value);
            defer if (e.owned) self.allocator.free(@constCast(e.bytes));
            try buf.append(self.allocator, '<');
            const hex = "0123456789abcdef";
            for (e.bytes) |b| {
                try buf.append(self.allocator, hex[b >> 4]);
                try buf.append(self.allocator, hex[b & 0x0F]);
            }
            try buf.append(self.allocator, '>');
        } else {
            try buf.append(self.allocator, '(');
            try appendPdfString(buf, self.allocator, value);
            try buf.append(self.allocator, ')');
        }
    }

    /// Write the /Encrypt dictionary object (V5/R6). Its own strings are NOT
    /// encrypted. Returns the object id.
    fn writeEncryptObject(self: *PdfDocument, enc: Encryption) !u32 {
        const obj_id = self.next_object_id;
        self.next_object_id += 1;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.allocator);
        try buf.appendSlice(self.allocator, "<< /Filter /Standard /V 5 /R 6 /Length 256 /CF << /StdCF << /CFM /AESV3 /Length 32 /AuthEvent /DocOpen >> >> /StmF /StdCF /StrF /StdCF ");
        try appendHexEntry(&buf, self.allocator, "/U", &enc.dict.u);
        try appendHexEntry(&buf, self.allocator, "/O", &enc.dict.o);
        try appendHexEntry(&buf, self.allocator, "/UE", &enc.dict.ue);
        try appendHexEntry(&buf, self.allocator, "/OE", &enc.dict.oe);
        try appendHexEntry(&buf, self.allocator, "/Perms", &enc.dict.perms);
        var pbuf: [48]u8 = undefined;
        const pstr = std.fmt.bufPrint(&pbuf, "/P {d} /EncryptMetadata true >>", .{enc.dict.p}) catch return error.BufferTooSmall;
        try buf.appendSlice(self.allocator, pstr);
        try self.writeObject(obj_id, buf.items);
        return obj_id;
    }

    pub fn deinit(self: *PdfDocument) void {
        for (self.objects.items) |obj| {
            self.allocator.free(obj);
        }
        self.objects.deinit(self.allocator);
        self.object_offsets.deinit(self.allocator);
        self.images.deinit(self.allocator);
        self.shadings.deinit(self.allocator);
        self.page_content_ids.deinit(self.allocator);
        self.page_sizes.deinit(self.allocator);
        for (self.annotations.items) |a| self.allocator.free(a.url);
        self.annotations.deinit(self.allocator);
        for (self.form_fields.items) |f| self.freeFormFieldStrings(f);
        self.form_fields.deinit(self.allocator);
        self.output.deinit(self.allocator);
    }

    fn freeFormFieldStrings(self: *PdfDocument, f: FormField) void {
        self.allocator.free(f.name);
        self.allocator.free(f.value);
        self.allocator.free(f.tooltip);
    }

    /// Size of the pages `addPage` adds from here on. Pages already added keep
    /// theirs.
    pub fn setPageSize(self: *PdfDocument, size: PageSize) void {
        self.page_size = size;
    }

    // -------------------------------------------------------------------------
    // Font Management
    // -------------------------------------------------------------------------

    pub fn addFont(self: *PdfDocument, font: Font) u8 {
        // Check if already added
        for (0..self.font_count) |i| {
            if (self.font_ids[i] == font) {
                return @intCast(i);
            }
        }

        if (self.font_count >= MAX_FONTS) {
            self.resource_error = error.TooManyFonts;
            return 0;
        }

        self.font_ids[self.font_count] = font;
        const id = self.font_count;
        self.font_count += 1;
        return id;
    }

    pub fn getFontId(self: *PdfDocument, font: Font) []const u8 {
        const idx = self.addFont(font);
        return font_names[idx];
    }

    // -------------------------------------------------------------------------
    // Image Management
    // -------------------------------------------------------------------------

    pub fn addImage(self: *PdfDocument, image: Image) ![]const u8 {
        if (self.image_count >= MAX_IMAGES) return error.TooManyImages;

        try self.images.append(self.allocator, image);
        const id = self.image_count;
        self.image_count += 1;

        return image_names[id];
    }

    // -------------------------------------------------------------------------
    // ExtGState (graphics state — currently just alpha)
    // -------------------------------------------------------------------------

    /// Register (or re-use) an ExtGState that sets non-stroke alpha to
    /// `opacity`. Returns a stable resource name (e.g. "G0") that content
    /// streams can pass to `setExtGState`. Deduplicates — the same opacity
    /// value always maps to the same resource so callers don't have to cache.
    pub fn getOpacityExtGStateId(self: *PdfDocument, opacity: f32) []const u8 {
        for (0..self.extgstate_count) |i| {
            if (@abs(self.extgstate_opacities[i] - opacity) < 0.001) {
                return extgstate_names[i];
            }
        }
        if (self.extgstate_count >= MAX_EXTGSTATES) {
            self.resource_error = error.TooManyOpacities;
            return extgstate_names[0];
        }
        const idx = self.extgstate_count;
        self.extgstate_opacities[idx] = opacity;
        self.extgstate_count += 1;
        return extgstate_names[idx];
    }

    // -------------------------------------------------------------------------
    // Axial Shadings (type-2 gradients — Liquid Glass wash + sheens)
    // -------------------------------------------------------------------------

    /// Register (or re-use) a two-colour axial gradient running from
    /// (x0,y0)=`c0` to (x1,y1)=`c1` in absolute user space, extended at both
    /// ends. Returns a stable resource name (e.g. "Sh0") for `paintShading`.
    /// Deduplicates on colours+coords so redrawing the same wash across page
    /// breaks costs one resource, not one per page.
    pub fn getAxialShadingId(self: *PdfDocument, c0: Color, c1: Color, x0: f32, y0: f32, x1: f32, y1: f32) []const u8 {
        for (0..self.shading_count) |i| {
            const s = self.shadings.items[i];
            if (colorEq(s.c0, c0) and colorEq(s.c1, c1) and
                @abs(s.x0 - x0) < 0.1 and @abs(s.y0 - y0) < 0.1 and
                @abs(s.x1 - x1) < 0.1 and @abs(s.y1 - y1) < 0.1)
            {
                return shading_names[i];
            }
        }
        if (self.shading_count >= MAX_SHADINGS) {
            self.resource_error = error.TooManyShadings;
            return shading_names[0];
        }
        const idx = self.shading_count;
        self.shadings.append(self.allocator, .{ .c0 = c0, .c1 = c1, .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 }) catch {
            self.resource_error = error.OutOfMemory;
            return shading_names[0];
        };
        self.shading_count += 1;
        return shading_names[idx];
    }

    // -------------------------------------------------------------------------
    // Link Annotations (Clickable URLs)
    // -------------------------------------------------------------------------

    /// Add a clickable hyperlink annotation to the current page
    /// Coordinates are in PDF points (0,0 = bottom-left of page). The URL is
    /// copied. One that runs code or opens a local file (see `isSafeLinkUrl`)
    /// is `error.UnsafeLinkUrl`.
    pub fn addLinkAnnotation(self: *PdfDocument, x1: f32, y1: f32, x2: f32, y2: f32, url: []const u8) !void {
        if (!isSafeLinkUrl(url)) return error.UnsafeLinkUrl;
        if (self.annotations.items.len >= MAX_ANNOTATIONS) return error.TooManyAnnotations;

        const owned_url = try encodeUri(self.allocator, url);
        errdefer self.allocator.free(owned_url);
        try self.annotations.append(self.allocator, .{
            .x1 = x1,
            .y1 = y1,
            .x2 = x2,
            .y2 = y2,
            .url = owned_url,
            .page = self.current_annotation_page,
        });
    }

    /// Set the page index that subsequent `addLinkAnnotation` calls attach to.
    /// Multi-page renderers call this as they advance pages; single-page
    /// callers never need it (default 0).
    pub fn setAnnotationPage(self: *PdfDocument, page: u32) void {
        self.current_annotation_page = page;
    }

    // -------------------------------------------------------------------------
    // Form Fields (AcroForm)
    // -------------------------------------------------------------------------

    /// Record a fillable field. The name, value and tooltip are copied, so the
    /// caller's buffers need not outlive `build`. The page index is checked in
    /// `build`, once every page has been added.
    pub fn addFormField(self: *PdfDocument, field: FormField) !void {
        if (field.name.len == 0) return error.FormFieldNameEmpty;
        if (std.mem.indexOfScalar(u8, field.name, '.') != null) return error.FormFieldNameHasPeriod;
        for ([_][]const u8{ field.name, field.value, field.tooltip }) |s| {
            if (!std.unicode.utf8ValidateSlice(s)) return error.FormFieldTextNotUtf8;
        }
        for (self.form_fields.items) |f| {
            if (std.mem.eql(u8, f.name, field.name)) return error.DuplicateFormFieldName;
        }
        const finite = std.math.isFinite(field.x) and std.math.isFinite(field.y) and
            std.math.isFinite(field.width) and std.math.isFinite(field.height);
        if (!finite or field.width <= 0 or field.height <= 0) return error.FormFieldRectInvalid;
        if (!std.math.isFinite(field.font_size) or field.font_size < 0) return error.FormFieldFontSizeInvalid;
        if (!std.math.isFinite(field.border_width) or field.border_width < 0) return error.FormFieldBorderInvalid;

        var copy = field;
        copy.name = try self.allocator.dupe(u8, field.name);
        errdefer self.allocator.free(copy.name);
        copy.value = try self.allocator.dupe(u8, field.value);
        errdefer self.allocator.free(copy.value);
        copy.tooltip = try self.allocator.dupe(u8, field.tooltip);
        errdefer self.allocator.free(copy.tooltip);
        try self.form_fields.append(self.allocator, copy);
    }

    // -------------------------------------------------------------------------
    // PDF Metadata
    // -------------------------------------------------------------------------

    pub fn setInfo(self: *PdfDocument, pdfinfo: PdfInfo) void {
        self.info = pdfinfo;
    }

    pub fn addCustomMetadata(self: *PdfDocument, key: []const u8, value: []const u8) void {
        if (self.info == null) {
            self.info = PdfInfo{};
        }
        if (self.info.?.custom_count < MAX_CUSTOM_META) {
            self.info.?.custom_keys[self.info.?.custom_count] = .{ .key = key, .value = value };
            self.info.?.custom_count += 1;
        }
    }

    // -------------------------------------------------------------------------
    // Page Management
    // -------------------------------------------------------------------------

    pub fn addPage(self: *PdfDocument, content: *ContentStream) !void {
        if (self.page_count >= MAX_PAGES) return error.TooManyPages;

        // Store content stream data for later
        const content_copy = try self.allocator.dupe(u8, content.getContent());
        try self.objects.append(self.allocator, content_copy);

        // Track page content (will be assigned object ID during build)
        try self.page_content_ids.append(self.allocator, @intCast(self.objects.items.len - 1));
        try self.page_sizes.append(self.allocator, self.page_size);
        self.page_count += 1;
    }

    /// Add a page with its own dimensions (width, height in points), whatever
    /// size the other pages have. The size must be positive and at most 14,400
    /// points a side, the largest a PDF viewer has to accept.
    pub fn addPageWithSize(self: *PdfDocument, content: *ContentStream, width: f32, height: f32) !void {
        if (!(width > 0 and width <= MAX_PAGE_SIDE and height > 0 and height <= MAX_PAGE_SIDE)) return error.InvalidPageSize;
        const old_size = self.page_size;
        self.page_size = PageSize{ .width = width, .height = height };
        defer self.page_size = old_size;

        try self.addPage(content);
    }

    // -------------------------------------------------------------------------
    // Build PDF
    // -------------------------------------------------------------------------

    pub fn build(self: *PdfDocument) ![]const u8 {
        if (self.resource_error) |err| return err;
        // A PDF without a page opens in no viewer.
        if (self.page_count == 0) return error.NoPages;
        self.output.clearRetainingCapacity();
        self.object_offsets.clearRetainingCapacity();

        // PDF Header
        try self.output.appendSlice(self.allocator, "%PDF-1.4\n");
        try self.output.appendSlice(self.allocator, "%\xE2\xE3\xCF\xD3\n"); // Binary marker

        for (self.form_fields.items) |f| {
            if (f.page >= self.page_count) return error.FormFieldPageOutOfRange;
        }

        // Object 1: Catalog. Object 2: Pages. A document with form fields
        // takes object 3 for its /AcroForm dictionary, which is written once
        // the widgets' object numbers are known.
        const catalog_id = self.next_object_id;
        self.next_object_id += 1;
        const pages_id = self.next_object_id;
        self.next_object_id += 1;
        var acroform_id: u32 = 0;
        if (self.form_fields.items.len > 0) {
            acroform_id = self.next_object_id;
            self.next_object_id += 1;
            var cbuf: [96]u8 = undefined;
            const cat = std.fmt.bufPrint(&cbuf, "<< /Type /Catalog /Pages {d} 0 R /AcroForm {d} 0 R >>", .{ pages_id, acroform_id }) catch return error.BufferTooSmall;
            try self.writeObject(catalog_id, cat);
        } else {
            try self.writeObject(catalog_id, "<< /Type /Catalog /Pages 2 0 R >>");
        }

        // Reserve object IDs for fonts. Standard Type1 fonts take one object
        // (the font dict). Embedded TrueType fonts take three (dict + descriptor
        // + FontFile2 stream). Compute the dict object ID for each font up
        // front so the resources dictionary can reference them.
        const first_font_obj = self.next_object_id;
        var font_dict_ids: [MAX_FONTS]u32 = undefined;
        var font_total_objs: u32 = 0;
        {
            var cursor: u32 = first_font_obj;
            for (0..self.font_count) |i| {
                font_dict_ids[i] = cursor;
                cursor += if (self.font_ids[i].isEmbedded()) 3 else 1;
            }
            font_total_objs = cursor - first_font_obj;
        }
        self.next_object_id += font_total_objs;

        // Build font resource dictionary (/F0 N 0 R /F1 M 0 R …)
        var font_dict: std.ArrayListUnmanaged(u8) = .empty;
        defer font_dict.deinit(self.allocator);
        try font_dict.appendSlice(self.allocator, "<< ");
        for (0..self.font_count) |i| {
            var buf: [128]u8 = undefined;
            const len = std.fmt.bufPrint(&buf, "/F{d} {d} 0 R ", .{ i, font_dict_ids[i] }) catch continue;
            try font_dict.appendSlice(self.allocator, len);
        }
        try font_dict.appendSlice(self.allocator, ">>");

        // Build image dictionary (if any)
        var xobject_dict: std.ArrayListUnmanaged(u8) = .empty;
        defer xobject_dict.deinit(self.allocator);
        const first_image_obj = self.next_object_id;
        if (self.image_count > 0) {
            try xobject_dict.appendSlice(self.allocator, "<< ");
            for (0..self.image_count) |i| {
                var buf: [128]u8 = undefined;
                const img_obj_id = first_image_obj + @as(u32, @intCast(i));
                const len = std.fmt.bufPrint(&buf, "/Im{d} {d} 0 R ", .{ i, img_obj_id }) catch continue;
                try xobject_dict.appendSlice(self.allocator, len);
            }
            try xobject_dict.appendSlice(self.allocator, ">>");
        }

        // Reserve object IDs for images, then one soft-mask object per image
        // that carries an alpha plane (none reserved when no image does).
        self.next_object_id += self.image_count;
        const first_smask_obj = self.next_object_id;
        for (0..self.image_count) |i| {
            if (self.images.items[i].alpha != null) self.next_object_id += 1;
        }

        // Build ExtGState dictionary (if any) + reserve object IDs
        var extgstate_dict: std.ArrayListUnmanaged(u8) = .empty;
        defer extgstate_dict.deinit(self.allocator);
        const first_extgstate_obj = self.next_object_id;
        if (self.extgstate_count > 0) {
            try extgstate_dict.appendSlice(self.allocator, "<< ");
            for (0..self.extgstate_count) |i| {
                var buf: [64]u8 = undefined;
                const gs_obj_id = first_extgstate_obj + @as(u32, @intCast(i));
                const len = std.fmt.bufPrint(&buf, "/G{d} {d} 0 R ", .{ i, gs_obj_id }) catch continue;
                try extgstate_dict.appendSlice(self.allocator, len);
            }
            try extgstate_dict.appendSlice(self.allocator, ">>");
        }
        self.next_object_id += self.extgstate_count;

        // Build Shading dictionary (axial gradients) + reserve object IDs
        var shading_dict: std.ArrayListUnmanaged(u8) = .empty;
        defer shading_dict.deinit(self.allocator);
        const first_shading_obj = self.next_object_id;
        if (self.shading_count > 0) {
            try shading_dict.appendSlice(self.allocator, "<< ");
            for (0..self.shading_count) |i| {
                var buf: [64]u8 = undefined;
                const sh_obj_id = first_shading_obj + @as(u32, @intCast(i));
                const len = std.fmt.bufPrint(&buf, "/Sh{d} {d} 0 R ", .{ i, sh_obj_id }) catch continue;
                try shading_dict.appendSlice(self.allocator, len);
            }
            try shading_dict.appendSlice(self.allocator, ">>");
        }
        self.next_object_id += self.shading_count;

        // Build page objects
        var page_refs: std.ArrayListUnmanaged(u8) = .empty;
        defer page_refs.deinit(self.allocator);

        const first_page_obj = self.next_object_id;
        for (0..self.page_count) |i| {
            var buf: [32]u8 = undefined;
            const len = std.fmt.bufPrint(&buf, "{d} 0 R ", .{first_page_obj + @as(u32, @intCast(i)) * 2}) catch continue;
            try page_refs.appendSlice(self.allocator, len);
        }

        // Write Pages object (dynamic buffer for large page counts)
        {
            const pages_str = try std.fmt.allocPrint(self.allocator, "<< /Type /Pages /Kids [ {s}] /Count {d} >>", .{ page_refs.items, self.page_count });
            defer self.allocator.free(pages_str);
            try self.writeObject(pages_id, pages_str);
        }

        // Write Font objects — standard fonts as a single Type1 dict,
        // embedded fonts as a three-object chain: TrueType dict, descriptor,
        // and FontFile2 stream.
        for (0..self.font_count) |i| {
            const font = self.font_ids[i];
            const dict_id = font_dict_ids[i];
            if (!font.isEmbedded()) {
                var buf: [256]u8 = undefined;
                const len = std.fmt.bufPrint(&buf, "<< /Type /Font /Subtype /Type1 /BaseFont /{s} /Encoding /WinAnsiEncoding >>", .{font.pdfName()}) catch continue;
                try self.writeObject(dict_id, len);
            } else {
                const descriptor_id = dict_id + 1;
                const fontfile_id = dict_id + 2;
                const m = font.embeddedMetrics().?;
                const ttf = font.fontFileBytes().?;

                // Widths array — 256 entries, space-separated.
                var widths_buf: std.ArrayListUnmanaged(u8) = .empty;
                defer widths_buf.deinit(self.allocator);
                try widths_buf.appendSlice(self.allocator, "[ ");
                for (m.widths) |w| {
                    var nbuf: [8]u8 = undefined;
                    const nlen = std.fmt.bufPrint(&nbuf, "{d} ", .{w}) catch continue;
                    try widths_buf.appendSlice(self.allocator, nlen);
                }
                try widths_buf.appendSlice(self.allocator, "]");

                // Font dictionary
                const font_dict_str = try std.fmt.allocPrint(self.allocator,
                    "<< /Type /Font /Subtype /TrueType /BaseFont /{s} /Encoding /WinAnsiEncoding /FirstChar 0 /LastChar 255 /Widths {s} /FontDescriptor {d} 0 R >>",
                    .{ font.pdfName(), widths_buf.items, descriptor_id },
                );
                defer self.allocator.free(font_dict_str);
                try self.writeObject(dict_id, font_dict_str);

                // Font descriptor
                const descriptor_str = try std.fmt.allocPrint(self.allocator,
                    "<< /Type /FontDescriptor /FontName /{s} /Flags {d} /FontBBox [{d} {d} {d} {d}] /ItalicAngle {d:.1} /Ascent {d} /Descent {d} /CapHeight {d} /XHeight {d} /StemV {d} /FontFile2 {d} 0 R >>",
                    .{
                        font.pdfName(), m.flags,
                        m.bbox_xmin, m.bbox_ymin, m.bbox_xmax, m.bbox_ymax,
                        m.italic_angle,
                        m.ascent, m.descent, m.cap_height, m.x_height, m.stem_v,
                        fontfile_id,
                    },
                );
                defer self.allocator.free(descriptor_str);
                try self.writeObject(descriptor_id, descriptor_str);

                // FontFile2 stream — the raw TTF, FlateDecode-compressed.
                // /Length1 is the uncompressed length (required by the spec
                // so decoders know how much TTF to expect after inflate).
                try self.writeFontFileObject(fontfile_id, ttf);
            }
        }

        // Write Image objects (and their soft masks)
        var next_smask = first_smask_obj;
        for (0..self.image_count) |i| {
            const img = &self.images.items[i];
            var smask: ?u32 = null;
            if (img.alpha) |a| {
                if (a.len != @as(usize, img.width) * img.height) return error.InvalidImage;
                smask = next_smask;
                next_smask += 1;
            }
            try self.writeImageObject(first_image_obj + @as(u32, @intCast(i)), img, smask);
            if (smask) |id| try self.writeSMaskObject(id, img);
        }

        // Write ExtGState objects — each one sets /ca (non-stroke alpha) so
        // watermarks and other faint overlays render at reduced opacity.
        for (0..self.extgstate_count) |i| {
            var buf: [96]u8 = undefined;
            const len = std.fmt.bufPrint(&buf, "<< /Type /ExtGState /ca {d:.3} /CA {d:.3} >>", .{ self.extgstate_opacities[i], self.extgstate_opacities[i] }) catch continue;
            try self.writeObject(first_extgstate_obj + @as(u32, @intCast(i)), len);
        }

        // Write Shading objects — type-2 (axial) gradients with an inline
        // exponential-interpolation function (N=1 → linear). Extend both ends
        // so the wash / sheen holds its end colours beyond the gradient axis.
        for (0..self.shading_count) |i| {
            const s = self.shadings.items[i];
            var buf: [320]u8 = undefined;
            const len = std.fmt.bufPrint(
                &buf,
                "<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [{d:.2} {d:.2} {d:.2} {d:.2}] /Function << /FunctionType 2 /Domain [0 1] /C0 [{d:.4} {d:.4} {d:.4}] /C1 [{d:.4} {d:.4} {d:.4}] /N 1 >> /Extend [true true] >>",
                .{ s.x0, s.y0, s.x1, s.y1, s.c0.r, s.c0.g, s.c0.b, s.c1.r, s.c1.g, s.c1.b },
            ) catch continue;
            try self.writeObject(first_shading_obj + @as(u32, @intCast(i)), len);
        }

        // Calculate annotation object IDs (after pages)
        const first_annot_obj = first_page_obj + @as(u32, @intCast(self.page_count)) * 2;

        // Form objects follow the link annotations: the two /DR fonts (/Helv,
        // /ZaDb), then for each field its widget and appearance stream(s).
        const first_form_obj = first_annot_obj + @as(u32, @intCast(self.annotations.items.len));
        const widget_ids = try self.allocator.alloc(u32, self.form_fields.items.len);
        defer self.allocator.free(widget_ids);
        var form_obj_end: u32 = first_form_obj;
        if (self.form_fields.items.len > 0) {
            form_obj_end += 2;
            for (self.form_fields.items, 0..) |f, k| {
                widget_ids[k] = form_obj_end;
                form_obj_end += formFieldObjectCount(f.kind);
            }
        }

        // Links grouped by page: `link_order` lists the annotations page by
        // page, and page i's are link_order[link_start[i]..link_start[i + 1]].
        const link_start = try self.allocator.alloc(u32, @as(usize, self.page_count) + 1);
        defer self.allocator.free(link_start);
        const link_order = try self.allocator.alloc(u32, self.annotations.items.len);
        defer self.allocator.free(link_order);
        {
            @memset(link_start, 0);
            for (self.annotations.items) |a| {
                if (a.page >= self.page_count) return error.AnnotationPageOutOfRange;
                link_start[a.page + 1] += 1;
            }
            for (1..link_start.len) |i| link_start[i] += link_start[i - 1];
            const next = try self.allocator.dupe(u32, link_start);
            defer self.allocator.free(next);
            for (self.annotations.items, 0..) |a, k| {
                link_order[next[a.page]] = @intCast(k);
                next[a.page] += 1;
            }
        }

        // Write Page and Content Stream objects
        for (0..self.page_count) |i| {
            const page_obj_id = first_page_obj + @as(u32, @intCast(i)) * 2;
            const content_obj_id = page_obj_id + 1;

            // Build resources dictionary
            var resources: std.ArrayListUnmanaged(u8) = .empty;
            defer resources.deinit(self.allocator);
            try resources.appendSlice(self.allocator, "<< /Font ");
            try resources.appendSlice(self.allocator, font_dict.items);
            if (self.image_count > 0) {
                try resources.appendSlice(self.allocator, " /XObject ");
                try resources.appendSlice(self.allocator, xobject_dict.items);
            }
            if (self.extgstate_count > 0) {
                try resources.appendSlice(self.allocator, " /ExtGState ");
                try resources.appendSlice(self.allocator, extgstate_dict.items);
            }
            if (self.shading_count > 0) {
                try resources.appendSlice(self.allocator, " /Shading ");
                try resources.appendSlice(self.allocator, shading_dict.items);
            }
            try resources.appendSlice(self.allocator, " >>");

            // Build annotations array for THIS page — each link annotation and
            // form-field widget is attached to the page it was recorded on.
            var annots_str: std.ArrayListUnmanaged(u8) = .empty;
            defer annots_str.deinit(self.allocator);
            {
                var opened = false;
                for (link_order[link_start[i]..link_start[i + 1]]) |a| {
                    if (!opened) {
                        try annots_str.appendSlice(self.allocator, " /Annots [ ");
                        opened = true;
                    }
                    var abuf: [32]u8 = undefined;
                    const alen = std.fmt.bufPrint(&abuf, "{d} 0 R ", .{first_annot_obj + a}) catch return error.BufferTooSmall;
                    try annots_str.appendSlice(self.allocator, alen);
                }
                for (self.form_fields.items, 0..) |f, k| {
                    if (f.page != i) continue;
                    if (!opened) {
                        try annots_str.appendSlice(self.allocator, " /Annots [ ");
                        opened = true;
                    }
                    var abuf: [32]u8 = undefined;
                    try annots_str.appendSlice(self.allocator, std.fmt.bufPrint(&abuf, "{d} 0 R ", .{widget_ids[k]}) catch return error.BufferTooSmall);
                }
                if (opened) try annots_str.appendSlice(self.allocator, "]");
            }

            // Page object (with optional annotations). Allocated, because the
            // resources and /Annots lists grow with the images and fields.
            const page_str = try std.fmt.allocPrint(self.allocator, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {d:.3} {d:.3}] /Contents {d} 0 R /Resources {s}{s} >>", .{
                self.page_sizes.items[i].width,
                self.page_sizes.items[i].height,
                content_obj_id,
                resources.items,
                annots_str.items,
            });
            defer self.allocator.free(page_str);
            try self.writeObject(page_obj_id, page_str);

            // Content stream object
            const content_data = self.objects.items[self.page_content_ids.items[i]];
            try self.writeStreamObject(content_obj_id, content_data);
        }

        // Write annotation objects (clickable hyperlinks)
        for (self.annotations.items, 0..) |*annot, i| {
            try self.writeAnnotationObject(first_annot_obj + @as(u32, @intCast(i)), annot);
        }

        if (self.form_fields.items.len > 0) {
            try self.writeFormObjects(acroform_id, first_form_obj, widget_ids, first_page_obj);
        }

        // Update next_object_id
        self.next_object_id = form_obj_end;

        // Write /Info dictionary (PDF metadata)
        var info_obj_id: u32 = 0;
        if (self.info) |pdfinfo| {
            info_obj_id = self.next_object_id;
            self.next_object_id += 1;

            var info_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer info_buf.deinit(self.allocator);
            try info_buf.appendSlice(self.allocator, "<< ");

            if (pdfinfo.title) |v| {
                try info_buf.appendSlice(self.allocator, "/Title ");
                try self.appendInfoString(&info_buf, v);
                try info_buf.append(self.allocator, ' ');
            }
            if (pdfinfo.author) |v| {
                try info_buf.appendSlice(self.allocator, "/Author ");
                try self.appendInfoString(&info_buf, v);
                try info_buf.append(self.allocator, ' ');
            }
            if (pdfinfo.subject) |v| {
                try info_buf.appendSlice(self.allocator, "/Subject ");
                try self.appendInfoString(&info_buf, v);
                try info_buf.append(self.allocator, ' ');
            }
            if (pdfinfo.keywords) |v| {
                try info_buf.appendSlice(self.allocator, "/Keywords ");
                try self.appendInfoString(&info_buf, v);
                try info_buf.append(self.allocator, ' ');
            }
            if (pdfinfo.creator) |v| {
                try info_buf.appendSlice(self.allocator, "/Creator ");
                try self.appendInfoString(&info_buf, v);
                try info_buf.append(self.allocator, ' ');
            }
            if (pdfinfo.producer) |v| {
                try info_buf.appendSlice(self.allocator, "/Producer ");
                try self.appendInfoString(&info_buf, v);
                try info_buf.append(self.allocator, ' ');
            }
            if (pdfinfo.creation_date) |v| {
                try info_buf.appendSlice(self.allocator, "/CreationDate ");
                try self.appendInfoString(&info_buf, v);
                try info_buf.append(self.allocator, ' ');
            }
            // Custom keys (non-standard but extractable)
            for (0..pdfinfo.custom_count) |ci| {
                try appendPdfName(&info_buf, self.allocator, pdfinfo.custom_keys[ci].key);
                try info_buf.append(self.allocator, ' ');
                try self.appendInfoString(&info_buf, pdfinfo.custom_keys[ci].value);
                try info_buf.append(self.allocator, ' ');
            }
            try info_buf.appendSlice(self.allocator, ">>");
            try self.writeObject(info_obj_id, info_buf.items);
        }

        // Encryption dictionary — written before the xref so its offset is
        // recorded. Its own strings are unencrypted (hex literals).
        var encrypt_obj_id: u32 = 0;
        if (self.encryption) |enc| {
            encrypt_obj_id = try self.writeEncryptObject(enc);
        }

        // Cross-reference table
        if (self.next_object_id > MAX_OBJECTS) return error.TooManyObjects;
        const xref_offset = self.output.items.len;
        try self.output.appendSlice(self.allocator, "xref\n");
        {
            var buf: [64]u8 = undefined;
            const len = std.fmt.bufPrint(&buf, "0 {d}\n", .{self.next_object_id}) catch return error.BufferTooSmall;
            try self.output.appendSlice(self.allocator, len);
        }
        try self.output.appendSlice(self.allocator, "0000000000 65535 f \n");

        for (1..self.next_object_id) |i| {
            // Every number below next_object_id was written; a zero offset
            // would send a reader to the file header.
            const offset = if (i < self.object_offsets.items.len) self.object_offsets.items[i] else 0;
            if (offset == 0) return error.ObjectNotWritten;
            var buf: [32]u8 = undefined;
            const len = std.fmt.bufPrint(&buf, "{d:0>10} 00000 n \n", .{offset}) catch return error.BufferTooSmall;
            try self.output.appendSlice(self.allocator, len);
        }

        // Trailer
        try self.output.appendSlice(self.allocator, "trailer\n");
        {
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            defer buf.deinit(self.allocator);
            var head: [192]u8 = undefined;
            if (info_obj_id > 0) {
                try buf.appendSlice(self.allocator, std.fmt.bufPrint(&head, "<< /Size {d} /Root 1 0 R /Info {d} 0 R", .{ self.next_object_id, info_obj_id }) catch return error.BufferTooSmall);
            } else {
                try buf.appendSlice(self.allocator, std.fmt.bufPrint(&head, "<< /Size {d} /Root 1 0 R", .{self.next_object_id}) catch return error.BufferTooSmall);
            }
            if (self.encryption) |enc| {
                // /Encrypt ref + /ID (both halves the same random id; /ID is NOT
                // encrypted). Required for an encrypted document.
                var er: [32]u8 = undefined;
                try buf.appendSlice(self.allocator, std.fmt.bufPrint(&er, " /Encrypt {d} 0 R /ID [<", .{encrypt_obj_id}) catch return error.BufferTooSmall);
                const hex = "0123456789abcdef";
                for (enc.doc_id) |b| {
                    try buf.append(self.allocator, hex[b >> 4]);
                    try buf.append(self.allocator, hex[b & 0x0F]);
                }
                try buf.appendSlice(self.allocator, "><");
                for (enc.doc_id) |b| {
                    try buf.append(self.allocator, hex[b >> 4]);
                    try buf.append(self.allocator, hex[b & 0x0F]);
                }
                try buf.appendSlice(self.allocator, ">]");
            }
            try buf.appendSlice(self.allocator, " >>\n");
            try self.output.appendSlice(self.allocator, buf.items);
        }
        try self.output.appendSlice(self.allocator, "startxref\n");
        {
            var buf: [32]u8 = undefined;
            const len = std.fmt.bufPrint(&buf, "{d}\n", .{xref_offset}) catch return error.BufferTooSmall;
            try self.output.appendSlice(self.allocator, len);
        }
        try self.output.appendSlice(self.allocator, "%%EOF\n");

        return self.output.items;
    }

    fn writeObject(self: *PdfDocument, obj_id: u32, content: []const u8) !void {
        try self.markObject(obj_id);

        var buf: [32]u8 = undefined;
        const header = std.fmt.bufPrint(&buf, "{d} 0 obj\n", .{obj_id}) catch return error.BufferTooSmall;
        try self.output.appendSlice(self.allocator, header);
        try self.output.appendSlice(self.allocator, content);
        try self.output.appendSlice(self.allocator, "\nendobj\n");
    }

    fn writeStreamObject(self: *PdfDocument, obj_id: u32, content: []const u8) !void {
        try self.markObject(obj_id);

        var header_buf: [32]u8 = undefined;
        const header = std.fmt.bufPrint(&header_buf, "{d} 0 obj\n", .{obj_id}) catch return error.BufferTooSmall;
        try self.output.appendSlice(self.allocator, header);

        // Compress content stream with FlateDecode (zlib)
        const is_test = @import("builtin").is_test;
        const compressed = if (is_test) null else deflateCompress(self.allocator, content) catch null;
        const stream_data = if (compressed) |c| c else content;
        const is_compressed = compressed != null;
        defer if (compressed) |c| self.allocator.free(c);

        // Encrypt the (compressed) body when encryption is enabled. The /Filter
        // stays /FlateDecode — viewers decrypt first, then inflate.
        const enc = try self.encryptBytes(stream_data);
        defer if (enc.owned) self.allocator.free(@constCast(enc.bytes));
        const final = enc.bytes;

        if (is_compressed) {
            const dict = std.fmt.allocPrint(self.allocator, "<< /Length {d} /Filter /FlateDecode >>\n", .{final.len}) catch return error.BufferTooSmall;
            defer self.allocator.free(dict);
            try self.output.appendSlice(self.allocator, dict);
        } else {
            const dict = std.fmt.allocPrint(self.allocator, "<< /Length {d} >>\n", .{final.len}) catch return error.BufferTooSmall;
            defer self.allocator.free(dict);
            try self.output.appendSlice(self.allocator, dict);
        }

        try self.output.appendSlice(self.allocator, "stream\n");
        try self.output.appendSlice(self.allocator, final);
        try self.output.appendSlice(self.allocator, "\nendstream\nendobj\n");
    }

    /// Write a /FontFile2 stream containing a raw TTF. PDF requires
    /// /Length1 (the uncompressed TTF byte count) so viewers know how much
    /// data to read after inflating. FlateDecode is applied when it actually
    /// shrinks the font — falling back to the uncompressed bytes on failure.
    fn writeFontFileObject(self: *PdfDocument, obj_id: u32, ttf: []const u8) !void {
        try self.markObject(obj_id);

        var header_buf: [32]u8 = undefined;
        const header = std.fmt.bufPrint(&header_buf, "{d} 0 obj\n", .{obj_id}) catch return error.BufferTooSmall;
        try self.output.appendSlice(self.allocator, header);

        const compressed = deflateCompress(self.allocator, ttf) catch null;
        const use_compressed = compressed != null and compressed.?.len < ttf.len;
        const stream_data = if (use_compressed) compressed.? else ttf;
        defer if (compressed) |c| self.allocator.free(c);

        const enc = try self.encryptBytes(stream_data);
        defer if (enc.owned) self.allocator.free(@constCast(enc.bytes));
        const final = enc.bytes;

        // /Length1 stays the UNCOMPRESSED ttf length (post-decrypt+inflate).
        const dict = if (use_compressed)
            try std.fmt.allocPrint(self.allocator, "<< /Length {d} /Length1 {d} /Filter /FlateDecode >>\n", .{ final.len, ttf.len })
        else
            try std.fmt.allocPrint(self.allocator, "<< /Length {d} /Length1 {d} >>\n", .{ final.len, ttf.len });
        defer self.allocator.free(dict);
        try self.output.appendSlice(self.allocator, dict);

        try self.output.appendSlice(self.allocator, "stream\n");
        try self.output.appendSlice(self.allocator, final);
        try self.output.appendSlice(self.allocator, "\nendstream\nendobj\n");
    }

    /// Record where object `obj_id` starts. Refuses ids past MAX_OBJECTS and a
    /// file too long for a 32-bit offset.
    fn markObject(self: *PdfDocument, obj_id: u32) !void {
        if (obj_id >= MAX_OBJECTS) return error.TooManyObjects;
        const offset = std.math.cast(u32, self.output.items.len) orelse return error.DocumentTooLarge;
        if (obj_id >= self.object_offsets.items.len) {
            try self.object_offsets.appendNTimes(self.allocator, 0, obj_id + 1 - self.object_offsets.items.len);
        }
        self.object_offsets.items[obj_id] = offset;
    }

    /// The soft mask for an image with an alpha plane: a DeviceGray image of
    /// the same size, Flate-compressed and encrypted like any other stream.
    fn writeSMaskObject(self: *PdfDocument, obj_id: u32, image: *const Image) !void {
        try self.markObject(obj_id);
        const alpha = image.alpha.?;
        var header_buf: [32]u8 = undefined;
        const header = std.fmt.bufPrint(&header_buf, "{d} 0 obj\n", .{obj_id}) catch return error.BufferTooSmall;
        try self.output.appendSlice(self.allocator, header);

        const compressed = deflateCompress(self.allocator, alpha) catch null;
        defer if (compressed) |c| self.allocator.free(c);
        const stream_data = compressed orelse alpha;
        const enc = try self.encryptBytes(stream_data);
        defer if (enc.owned) self.allocator.free(@constCast(enc.bytes));

        const filter: []const u8 = if (compressed != null) " /Filter /FlateDecode" else "";
        const dict = try std.fmt.allocPrint(self.allocator,
            "<< /Type /XObject /Subtype /Image /Width {d} /Height {d} /ColorSpace /DeviceGray /BitsPerComponent 8{s} /Length {d} >>",
            .{ image.width, image.height, filter, enc.bytes.len },
        );
        defer self.allocator.free(dict);
        try self.output.appendSlice(self.allocator, dict);
        try self.output.appendSlice(self.allocator, "\nstream\n");
        try self.output.appendSlice(self.allocator, enc.bytes);
        try self.output.appendSlice(self.allocator, "\nendstream\nendobj\n");
    }

    fn writeImageObject(self: *PdfDocument, obj_id: u32, image: *const Image, smask: ?u32) !void {
        try self.markObject(obj_id);

        var header_buf: [32]u8 = undefined;
        const header = std.fmt.bufPrint(&header_buf, "{d} 0 obj\n", .{obj_id}) catch return error.BufferTooSmall;
        try self.output.appendSlice(self.allocator, header);

        // Image dictionary
        const color_space: []const u8 = switch (image.format) {
            .jpeg => switch (image.jpeg_components) {
                1 => "/DeviceGray",
                3 => "/DeviceRGB",
                4 => if (image.jpeg_inverted) "/DeviceCMYK /Decode [1 0 1 0 1 0 1 0]" else "/DeviceCMYK",
                else => return error.InvalidImage,
            },
            .png_rgb, .raw_rgb => "/DeviceRGB",
            .png_rgba, .raw_rgba => "/DeviceRGB", // Alpha handled separately
        };

        const filter: []const u8 = switch (image.format) {
            .jpeg => "/DCTDecode",
            else => "", // Raw data, no filter
        };

        // For non-JPEG images, compress raw pixel data with FlateDecode.
        // JPEG data is already compressed (DCTDecode) — write as-is.
        const compressed_img = if (filter.len == 0)
            deflateCompress(self.allocator, image.data) catch null
        else
            null;
        const stream_data = if (compressed_img) |c| c else image.data;
        defer if (compressed_img) |c| self.allocator.free(c);

        const enc = try self.encryptBytes(stream_data);
        defer if (enc.owned) self.allocator.free(@constCast(enc.bytes));
        const final = enc.bytes;

        const actual_filter: []const u8 = if (filter.len > 0) filter else if (compressed_img != null) "/FlateDecode" else "";
        var smask_buf: [32]u8 = undefined;

        if (actual_filter.len > 0) {
            const dict = try std.fmt.allocPrint(self.allocator,
                "<< /Type /XObject /Subtype /Image /Width {d} /Height {d} /ColorSpace {s} /BitsPerComponent 8{s} /Filter {s} /Length {d} >>",
                .{ image.width, image.height, color_space, smaskRef(&smask_buf, smask), actual_filter, final.len },
            );
            defer self.allocator.free(dict);
            try self.output.appendSlice(self.allocator, dict);
        } else {
            const dict = try std.fmt.allocPrint(self.allocator,
                "<< /Type /XObject /Subtype /Image /Width {d} /Height {d} /ColorSpace {s} /BitsPerComponent 8{s} /Length {d} >>",
                .{ image.width, image.height, color_space, smaskRef(&smask_buf, smask), final.len },
            );
            defer self.allocator.free(dict);
            try self.output.appendSlice(self.allocator, dict);
        }

        try self.output.appendSlice(self.allocator, "\nstream\n");
        try self.output.appendSlice(self.allocator, final);
        try self.output.appendSlice(self.allocator, "\nendstream\nendobj\n");
    }

    fn writeAnnotationObject(self: *PdfDocument, obj_id: u32, annot: *const LinkAnnotation) !void {
        try self.markObject(obj_id);

        var header_buf: [32]u8 = undefined;
        const header = std.fmt.bufPrint(&header_buf, "{d} 0 obj\n", .{obj_id}) catch return error.BufferTooSmall;
        try self.output.appendSlice(self.allocator, header);

        // Link annotation dictionary
        // /Type /Annot - annotation object
        // /Subtype /Link - clickable hyperlink
        // /Rect [x1 y1 x2 y2] - clickable region
        // /Border [0 0 0] - no visible border
        // /A << /Type /Action /S /URI /URI (url) >> - action to open URL
        // Build the dict with the URI as an encryptable string (the /URI is a
        // string and must be encrypted in an encrypted document).
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.allocator);
        var head: [256]u8 = undefined;
        try buf.appendSlice(self.allocator, std.fmt.bufPrint(&head, "<< /Type /Annot /Subtype /Link /Rect [{d:.2} {d:.2} {d:.2} {d:.2}] /Border [0 0 0] /A << /Type /Action /S /URI /URI ", .{
            annot.x1,
            annot.y1,
            annot.x2,
            annot.y2,
        }) catch return error.BufferTooSmall);
        try self.appendEncryptableString(&buf, annot.url);
        try buf.appendSlice(self.allocator, " >> >>");
        try self.output.appendSlice(self.allocator, buf.items);
        try self.output.appendSlice(self.allocator, "\nendobj\n");
    }

    // -------------------------------------------------------------------------
    // Form field objects
    // -------------------------------------------------------------------------

    /// Write the /DR fonts, every field's widget and appearance streams, and
    /// the /AcroForm dictionary. Object numbers follow the layout `build`
    /// reserved: /Helv at `first_obj`, /ZaDb after it, then per field its
    /// widget (`widget_ids[k]`) followed by its appearance stream(s).
    fn writeFormObjects(self: *PdfDocument, acroform_id: u32, first_obj: u32, widget_ids: []const u32, first_page_obj: u32) !void {
        const helv_id = first_obj;
        const zadb_id = first_obj + 1;
        try self.writeObject(helv_id, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>");
        try self.writeObject(zadb_id, "<< /Type /Font /Subtype /Type1 /BaseFont /ZapfDingbats >>");

        for (self.form_fields.items, widget_ids) |f, widget_id| {
            const page_obj_id = first_page_obj + f.page * 2;
            switch (f.kind) {
                .text => {
                    const ap_id = widget_id + 1;
                    try self.writeTextWidget(widget_id, f, page_obj_id, ap_id);
                    const ap = try textFieldAppearance(self.allocator, f);
                    defer self.allocator.free(ap);
                    try self.writeFormXObject(ap_id, f.width, f.height, "Helv", helv_id, ap);
                },
                .checkbox => {
                    const on_id = widget_id + 1;
                    const off_id = widget_id + 2;
                    try self.writeCheckboxWidget(widget_id, f, page_obj_id, on_id, off_id);
                    const on = try checkboxAppearance(self.allocator, f, true);
                    defer self.allocator.free(on);
                    try self.writeFormXObject(on_id, f.width, f.height, "ZaDb", zadb_id, on);
                    const off = try checkboxAppearance(self.allocator, f, false);
                    defer self.allocator.free(off);
                    try self.writeFormXObject(off_id, f.width, f.height, "ZaDb", zadb_id, off);
                },
            }
        }

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.allocator);
        try buf.appendSlice(self.allocator, "<< /Fields [ ");
        for (widget_ids) |id| {
            var nbuf: [24]u8 = undefined;
            try buf.appendSlice(self.allocator, std.fmt.bufPrint(&nbuf, "{d} 0 R ", .{id}) catch return error.BufferTooSmall);
        }
        try buf.appendSlice(self.allocator, "] /DA ");
        try self.appendStringBytes(&buf, "/Helv 0 Tf 0 g");
        var tail: [96]u8 = undefined;
        try buf.appendSlice(self.allocator, std.fmt.bufPrint(&tail, " /DR << /Font << /Helv {d} 0 R /ZaDb {d} 0 R >> >> >>", .{ helv_id, zadb_id }) catch return error.BufferTooSmall);
        try self.writeObject(acroform_id, buf.items);
    }

    /// The entries a text field and a checkbox widget share: name, tooltip,
    /// flags, rectangle, print flag, page, and the /MK and /BS that tell a
    /// viewer how to redraw the box when it regenerates the appearance.
    fn appendWidgetCommon(self: *PdfDocument, buf: *std.ArrayListUnmanaged(u8), f: FormField, ff: u32, page_obj_id: u32) !void {
        try buf.appendSlice(self.allocator, " /T ");
        try self.appendTextString(buf, f.name);
        if (f.tooltip.len > 0) {
            try buf.appendSlice(self.allocator, " /TU ");
            try self.appendTextString(buf, f.tooltip);
        }
        var nbuf: [192]u8 = undefined;
        try buf.appendSlice(self.allocator, std.fmt.bufPrint(&nbuf, " /Ff {d} /Rect [{d:.2} {d:.2} {d:.2} {d:.2}] /F {d} /P {d} 0 R", .{
            ff, f.x, f.y, f.x + f.width, f.y + f.height, ANNOT_FLAG_PRINT, page_obj_id,
        }) catch return error.BufferTooSmall);

        try buf.appendSlice(self.allocator, " /MK <<");
        if (f.border_color) |c| try appendColorEntry(buf, self.allocator, " /BC ", c);
        if (f.background_color) |c| try appendColorEntry(buf, self.allocator, " /BG ", c);
        if (f.kind == .checkbox) {
            // /CA: the ZapfDingbats character a viewer draws for "on" (4 = ✔).
            try buf.appendSlice(self.allocator, " /CA ");
            try self.appendStringBytes(buf, "4");
        }
        try buf.appendSlice(self.allocator, " >>");
        const bw = if (f.border_color != null) f.border_width else 0;
        try buf.appendSlice(self.allocator, std.fmt.bufPrint(&nbuf, " /BS << /W {d:.2} /S /S >>", .{bw}) catch return error.BufferTooSmall);
    }

    fn writeTextWidget(self: *PdfDocument, obj_id: u32, f: FormField, page_obj_id: u32, ap_id: u32) !void {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.allocator);
        var ff: u32 = 0;
        if (f.read_only) ff |= FF_READ_ONLY;
        if (f.required) ff |= FF_REQUIRED;
        if (f.multiline) ff |= FF_MULTILINE;

        try buf.appendSlice(self.allocator, "<< /Type /Annot /Subtype /Widget /FT /Tx");
        try self.appendWidgetCommon(&buf, f, ff, page_obj_id);
        if (f.value.len > 0) {
            try buf.appendSlice(self.allocator, " /V ");
            try self.appendTextString(&buf, f.value);
            try buf.appendSlice(self.allocator, " /DV ");
            try self.appendTextString(&buf, f.value);
        }
        var nbuf: [128]u8 = undefined;
        if (f.max_length > 0) {
            try buf.appendSlice(self.allocator, std.fmt.bufPrint(&nbuf, " /MaxLen {d}", .{f.max_length}) catch return error.BufferTooSmall);
        }
        const q: u8 = switch (f.text_align) {
            .left => 0,
            .center => 1,
            .right => 2,
        };
        try buf.appendSlice(self.allocator, std.fmt.bufPrint(&nbuf, " /Q {d} /DA ", .{q}) catch return error.BufferTooSmall);
        const da = std.fmt.bufPrint(&nbuf, "/Helv {d:.2} Tf {d:.3} {d:.3} {d:.3} rg", .{ f.font_size, f.text_color.r, f.text_color.g, f.text_color.b }) catch return error.BufferTooSmall;
        try self.appendStringBytes(&buf, da);
        try buf.appendSlice(self.allocator, std.fmt.bufPrint(&nbuf, " /AP << /N {d} 0 R >> >>", .{ap_id}) catch return error.BufferTooSmall);
        try self.writeObject(obj_id, buf.items);
    }

    fn writeCheckboxWidget(self: *PdfDocument, obj_id: u32, f: FormField, page_obj_id: u32, on_id: u32, off_id: u32) !void {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.allocator);
        var ff: u32 = 0;
        if (f.read_only) ff |= FF_READ_ONLY;
        if (f.required) ff |= FF_REQUIRED;

        // The "on" state is named /Yes, the name Acrobat and most producers use.
        const state: []const u8 = if (f.checked) "/Yes" else "/Off";
        try buf.appendSlice(self.allocator, "<< /Type /Annot /Subtype /Widget /FT /Btn");
        try self.appendWidgetCommon(&buf, f, ff, page_obj_id);
        var nbuf: [160]u8 = undefined;
        try buf.appendSlice(self.allocator, std.fmt.bufPrint(&nbuf, " /V {s} /AS {s} /DA ", .{ state, state }) catch return error.BufferTooSmall);
        const da = std.fmt.bufPrint(&nbuf, "/ZaDb 0 Tf {d:.3} {d:.3} {d:.3} rg", .{ f.text_color.r, f.text_color.g, f.text_color.b }) catch return error.BufferTooSmall;
        try self.appendStringBytes(&buf, da);
        try buf.appendSlice(self.allocator, std.fmt.bufPrint(&nbuf, " /AP << /N << /Yes {d} 0 R /Off {d} 0 R >> >> >>", .{ on_id, off_id }) catch return error.BufferTooSmall);
        try self.writeObject(obj_id, buf.items);
    }

    /// A form XObject (an appearance stream) of `width` x `height` points with
    /// one font resource, compressed and encrypted like a page's content.
    fn writeFormXObject(self: *PdfDocument, obj_id: u32, width: f32, height: f32, font_name: []const u8, font_obj: u32, content: []const u8) !void {
        try self.markObject(obj_id);
        var header_buf: [32]u8 = undefined;
        try self.output.appendSlice(self.allocator, std.fmt.bufPrint(&header_buf, "{d} 0 obj\n", .{obj_id}) catch return error.BufferTooSmall);

        // Same rule as page content: test builds keep streams readable.
        const is_test = @import("builtin").is_test;
        const compressed = if (is_test) null else deflateCompress(self.allocator, content) catch null;
        defer if (compressed) |c| self.allocator.free(c);
        const enc = try self.encryptBytes(compressed orelse content);
        defer if (enc.owned) self.allocator.free(@constCast(enc.bytes));

        const filter: []const u8 = if (compressed != null) " /Filter /FlateDecode" else "";
        const dict = try std.fmt.allocPrint(self.allocator,
            "<< /Type /XObject /Subtype /Form /BBox [0 0 {d:.2} {d:.2}] /Resources << /Font << /{s} {d} 0 R >> >>{s} /Length {d} >>\n",
            .{ width, height, font_name, font_obj, filter, enc.bytes.len },
        );
        defer self.allocator.free(dict);
        try self.output.appendSlice(self.allocator, dict);
        try self.output.appendSlice(self.allocator, "stream\n");
        try self.output.appendSlice(self.allocator, enc.bytes);
        try self.output.appendSlice(self.allocator, "\nendstream\nendobj\n");
    }

    /// Append an /Info value: ASCII as a literal string, other valid UTF-8 as
    /// UTF-16BE, so a title like "Sánchez" reads back as written. Bytes that
    /// are not UTF-8 are written as they are.
    fn appendInfoString(self: *PdfDocument, buf: *std.ArrayListUnmanaged(u8), value: []const u8) !void {
        const ascii = for (value) |c| {
            if (c >= 0x80) break false;
        } else true;
        if (ascii or !std.unicode.utf8ValidateSlice(value)) return self.appendEncryptableString(buf, value);
        return self.appendTextString(buf, value);
    }

    /// Append a PDF text string (/T, /TU, /V, /DV): ASCII as itself (ASCII is
    /// PDFDocEncoding), anything else as UTF-16BE behind a FE FF byte-order
    /// mark. `utf8` is valid UTF-8; addFormField refuses anything else.
    fn appendTextString(self: *PdfDocument, buf: *std.ArrayListUnmanaged(u8), utf8: []const u8) !void {
        const ascii = for (utf8) |c| {
            if (c >= 0x80) break false;
        } else true;
        if (ascii) return self.appendStringBytes(buf, utf8);

        const utf16le = std.unicode.utf8ToUtf16LeAlloc(self.allocator, utf8) catch |err| switch (err) {
            error.InvalidUtf8 => return error.FormFieldTextNotUtf8,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer self.allocator.free(utf16le);
        const bytes = try self.allocator.alloc(u8, 2 + 2 * utf16le.len);
        defer self.allocator.free(bytes);
        bytes[0] = 0xFE;
        bytes[1] = 0xFF;
        for (utf16le, 0..) |unit, k| {
            std.mem.writeInt(u16, bytes[2 + 2 * k ..][0..2], std.mem.littleToNative(u16, unit), .big);
        }
        try self.appendStringBytes(buf, bytes);
    }

    /// Append raw string bytes as a PDF string: encrypted and hex-encoded when
    /// the document is encrypted; otherwise a literal `(…)` when every byte is
    /// ASCII (with the delimiters and control characters escaped), else hex.
    fn appendStringBytes(self: *PdfDocument, buf: *std.ArrayListUnmanaged(u8), bytes: []const u8) !void {
        const hex = "0123456789abcdef";
        if (self.encryption != null) {
            const e = try self.encryptBytes(bytes);
            defer if (e.owned) self.allocator.free(@constCast(e.bytes));
            try buf.append(self.allocator, '<');
            for (e.bytes) |b| try buf.appendSlice(self.allocator, &[_]u8{ hex[b >> 4], hex[b & 0x0F] });
            try buf.append(self.allocator, '>');
            return;
        }
        const ascii = for (bytes) |c| {
            if (c >= 0x80) break false;
        } else true;
        if (!ascii) {
            try buf.append(self.allocator, '<');
            for (bytes) |b| try buf.appendSlice(self.allocator, &[_]u8{ hex[b >> 4], hex[b & 0x0F] });
            try buf.append(self.allocator, '>');
            return;
        }
        try buf.append(self.allocator, '(');
        for (bytes) |c| {
            switch (c) {
                '(' => try buf.appendSlice(self.allocator, "\\("),
                ')' => try buf.appendSlice(self.allocator, "\\)"),
                '\\' => try buf.appendSlice(self.allocator, "\\\\"),
                '\n' => try buf.appendSlice(self.allocator, "\\n"),
                '\r' => try buf.appendSlice(self.allocator, "\\r"),
                '\t' => try buf.appendSlice(self.allocator, "\\t"),
                0x08 => try buf.appendSlice(self.allocator, "\\b"),
                0x0C => try buf.appendSlice(self.allocator, "\\f"),
                0x00...0x07, 0x0B, 0x0E...0x1F, 0x7F => {
                    try buf.appendSlice(self.allocator, &[_]u8{ '\\', '0' + (c >> 6), '0' + ((c >> 3) & 7), '0' + (c & 7) });
                },
                else => try buf.append(self.allocator, c),
            }
        }
        try buf.append(self.allocator, ')');
    }
};

/// Objects one form field takes after its widget: a text field has one
/// appearance stream, a checkbox one per state (/Yes, /Off).
fn formFieldObjectCount(kind: FormField.Kind) u32 {
    return switch (kind) {
        .text => 2,
        .checkbox => 3,
    };
}

/// ` /Key [r g b]` for an /MK colour entry.
fn appendColorEntry(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, key: []const u8, c: Color) !void {
    var nbuf: [64]u8 = undefined;
    try buf.appendSlice(allocator, key);
    try buf.appendSlice(allocator, std.fmt.bufPrint(&nbuf, "[{d:.3} {d:.3} {d:.3}]", .{ c.r, c.g, c.b }) catch return error.BufferTooSmall);
}

/// The outline width a field draws: its border width, or 0 with no border.
fn fieldBorderWidth(f: FormField) f32 {
    return if (f.border_color != null) f.border_width else 0;
}

/// Background fill and inset outline, shared by every field appearance.
fn drawFieldBox(cs: *ContentStream, f: FormField) !void {
    if (f.background_color) |bg| try cs.drawRect(0, 0, f.width, f.height, bg, null);
    const bw = fieldBorderWidth(f);
    if (f.border_color) |bc| {
        if (bw > 0) {
            try cs.saveState();
            try cs.setStrokeColor(bc);
            try cs.setLineWidth(bw);
            try cs.rect(bw / 2, bw / 2, @max(0, f.width - bw), @max(0, f.height - bw));
            try cs.stroke();
            try cs.restoreState();
        }
    }
}

/// Text size the appearance draws at: the field's own, or for 0 (auto) one
/// that fits the box height, kept between 4 and 12 points.
fn appearanceFontSize(f: FormField) f32 {
    if (f.font_size > 0) return f.font_size;
    const pad = fieldBorderWidth(f) + 2;
    const fit = @max(4, @min(12, (f.height - 2 * pad) * 0.8));
    return if (f.multiline) @min(fit, 10) else fit;
}

/// The normal appearance of a text field: its box, then the value inside a
/// `/Tx BMC … EMC` section (the part a viewer replaces when it redraws the
/// typed text), clipped to the inside of the outline. Helvetica, WinAnsi: a
/// character outside WinAnsiEncoding draws as '?', though /V keeps it.
fn textFieldAppearance(allocator: std.mem.Allocator, f: FormField) ![]u8 {
    var cs = ContentStream.init(allocator);
    defer cs.deinit();
    try drawFieldBox(&cs, f);
    try cs.buffer.appendSlice(allocator, "/Tx BMC\n");
    if (f.value.len > 0) {
        const bw = fieldBorderWidth(f);
        const pad = bw + 2;
        const fs = appearanceFontSize(f);
        const inner_w = @max(0, f.width - 2 * pad);
        try cs.saveState();
        try cs.clipRect(bw, bw, @max(0, f.width - 2 * bw), @max(0, f.height - 2 * bw));
        if (f.multiline) {
            const line_step = fs * 1.15;
            var y = f.height - pad - fs * 0.9;
            var paras = std.mem.splitScalar(u8, f.value, '\n');
            outer: while (paras.next()) |raw| {
                const para = std.mem.trimEnd(u8, raw, "\r");
                var wrapped = try wrapText(allocator, para, .helvetica, fs, inner_w);
                defer wrapped.deinit();
                if (wrapped.lines.len == 0) {
                    y -= line_step;
                    continue;
                }
                for (wrapped.lines) |line| {
                    if (y < -fs) break :outer;
                    try cs.drawText(line, alignedX(f, line, fs, pad), y, "Helv", fs, f.text_color);
                    y -= line_step;
                }
            }
        } else {
            // One line: any line break in the value shows as a space.
            const line = try allocator.dupe(u8, f.value);
            defer allocator.free(line);
            for (line) |*c| {
                if (c.* == '\n' or c.* == '\r') c.* = ' ';
            }
            const y = (f.height - fs) / 2 + fs * 0.22;
            try cs.drawText(line, alignedX(f, line, fs, pad), y, "Helv", fs, f.text_color);
        }
        try cs.restoreState();
    }
    try cs.buffer.appendSlice(allocator, "EMC\n");
    return allocator.dupe(u8, cs.getContent());
}

fn alignedX(f: FormField, line: []const u8, fs: f32, pad: f32) f32 {
    const tw = Font.helvetica.measureText(line, fs);
    return switch (f.text_align) {
        .left => pad,
        .center => (f.width - tw) / 2,
        .right => f.width - pad - tw,
    };
}

/// A checkbox appearance: the box, plus for the "on" state a ZapfDingbats
/// tick (character '4', glyph a20: advance 756, bbox 35 -15 721 705 in
/// thousandths of an em) centred in it.
fn checkboxAppearance(allocator: std.mem.Allocator, f: FormField, on: bool) ![]u8 {
    var cs = ContentStream.init(allocator);
    defer cs.deinit();
    try drawFieldBox(&cs, f);
    if (on) {
        const inner = @max(0, @min(f.width, f.height) - 2 * (fieldBorderWidth(f) + 1));
        const fs = inner / 0.72 * 0.8;
        const x = (f.width - 0.686 * fs) / 2 - 0.035 * fs;
        const y = (f.height - 0.72 * fs) / 2 + 0.015 * fs;
        try cs.drawText("4", x, y, "ZaDb", fs, f.text_color);
    }
    return allocator.dupe(u8, cs.getContent());
}

/// " /SMask N 0 R" for an image with a soft mask, else "".
fn smaskRef(buf: *[32]u8, smask: ?u32) []const u8 {
    const id = smask orelse return "";
    return std.fmt.bufPrint(buf, " /SMask {d} 0 R", .{id}) catch "";
}

// =============================================================================
// PDF String Escaping Helper
// =============================================================================

/// Escape parentheses and backslashes for PDF string literals
/// Append ` /Key <hexbytes> ` — used for the binary values in the /Encrypt dict.
fn appendHexEntry(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, key: []const u8, bytes: []const u8) !void {
    try buf.appendSlice(allocator, key);
    try buf.appendSlice(allocator, " <");
    const hex = "0123456789abcdef";
    for (bytes) |b| {
        try buf.append(allocator, hex[b >> 4]);
        try buf.append(allocator, hex[b & 0x0F]);
    }
    try buf.appendSlice(allocator, "> ");
}

fn appendPdfString(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '(' => try buf.appendSlice(allocator, "\\("),
            ')' => try buf.appendSlice(allocator, "\\)"),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            // A reader turns a bare CR in a literal string into LF.
            '\r' => try buf.appendSlice(allocator, "\\r"),
            else => try buf.append(allocator, c),
        }
    }
}

/// Append `/name`, writing every byte that would end the name or start
/// something else as `#xx` (PDF 32000-1:2008, 7.3.5).
fn appendPdfName(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    try buf.append(allocator, '/');
    for (name) |c| {
        const plain = c > ' ' and c < 0x7F and std.mem.indexOfScalar(u8, "()<>[]{}/%#", c) == null;
        if (plain) {
            try buf.append(allocator, c);
        } else {
            const hex = "0123456789ABCDEF";
            try buf.appendSlice(allocator, &.{ '#', hex[c >> 4], hex[c & 0x0F] });
        }
    }
}

/// Whether a URL may become a clickable link: false for the schemes that run
/// code or open local files (`javascript:`, `vbscript:`, `data:`, `file:`),
/// read the way a browser reads them, skipping control characters and the
/// spaces around the URL.
pub fn isSafeLinkUrl(url: []const u8) bool {
    for ([_][]const u8{ "javascript:", "vbscript:", "data:", "file:" }) |scheme| {
        var matched: usize = 0;
        for (url) |c| {
            if (c < 0x20 or c == 0x7F or (c == ' ' and matched == 0)) continue;
            if (std.ascii.toLower(c) != scheme[matched]) break;
            matched += 1;
            if (matched == scheme.len) return false;
        }
    }
    return true;
}

/// A copy of `url` as a PDF /URI, which is 7-bit ASCII (PDF 32000-1:2008,
/// 12.6.4.7): non-ASCII bytes percent-encoded, control characters and the
/// spaces around it left out.
fn encodeUri(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    for (std.mem.trim(u8, url, " \t\r\n")) |c| {
        if (c < 0x20 or c == 0x7F) continue;
        if (c < 0x80) {
            try out.append(allocator, c);
        } else {
            const hex = "0123456789ABCDEF";
            try out.appendSlice(allocator, &.{ '%', hex[c >> 4], hex[c & 0x0F] });
        }
    }
    return out.toOwnedSlice(allocator);
}

// =============================================================================
// Tests
// =============================================================================

// =============================================================================
// FlateDecode (zlib) Compression
// =============================================================================

/// Compress data using deflate with a zlib wrapper. PDF's /FlateDecode filter
/// expects zlib-format data (2-byte header + deflate + adler32 checksum).
/// Returns owned compressed bytes, or error if compression fails.
fn deflateCompress(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    if (data.len == 0) return error.EmptyInput;

    // Compress into a GROWABLE sink, never a fixed buffer. Deflate can expand
    // near-incompressible data (already-compressed JPEG bytes, noisy RGB pixels)
    // slightly past the input length via stored blocks. A `.fixed()` sink that
    // fills mid-stream is fatal: std's flate compressor swallows the resulting
    // NoSpaceLeft and its next drain memcpy's past the buffer end → segfault
    // (not a catchable error). An Allocating sink can't overflow, so the
    // `written_len >= data.len` check below cleanly routes incompressible data
    // to the caller's uncompressed-storage fallback instead of crashing.
    // Preallocate an output buffer: Compress.init asserts the sink buffer is
    // >8 bytes. The Allocating sink grows past this as needed.
    var aw: std.Io.Writer.Allocating = try .initCapacity(allocator, @max(4096, data.len / 2));
    errdefer aw.deinit();

    const state = try allocator.create(DeflateState);
    defer allocator.destroy(state);

    // On every error path, cleanup is handled by `errdefer aw.deinit()` above —
    // do NOT also free explicitly here, or the errdefer double-frees (which
    // crashed the share-certificate image test on a tiny incompressible PNG).
    state.start(&aw.writer, .zlib) catch return error.CompressFailed;

    state.compressor.writer.writeAll(data) catch return error.CompressFailed;
    state.compressor.finish() catch return error.CompressFailed;

    const written_len = aw.written().len;
    if (written_len == 0 or written_len >= data.len) return error.NoSizeReduction;

    return aw.toOwnedSlice();
}

test "create simple PDF" {
    const allocator = std.testing.allocator;

    var doc = PdfDocument.init(allocator);
    defer doc.deinit();

    _ = doc.addFont(.helvetica);
    _ = doc.addFont(.helvetica_bold);

    var content = ContentStream.init(allocator);
    defer content.deinit();

    try content.drawText("Hello, PDF!", 72, 750, "F0", 24, Color.black);
    try content.drawText("Generated with Zig", 72, 720, "F1", 14, Color.blue);
    try content.drawRect(72, 680, 200, 30, Color.fromHex("#f0f0f0"), Color.black);
    try content.drawLine(72, 650, 272, 650, Color.red, 1);

    try doc.addPage(&content);

    const pdf_bytes = try doc.build();
    try std.testing.expect(pdf_bytes.len > 100);
    try std.testing.expect(std.mem.startsWith(u8, pdf_bytes, "%PDF-1.4"));
}

test "color from hex" {
    const color = Color.fromHex("#b39a7d");
    try std.testing.expectApproxEqAbs(@as(f32, 0.702), color.r, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.604), color.g, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.490), color.b, 0.01);
}

test "an image with an alpha plane is written with an /SMask; opaque images are not" {
    const allocator = std.testing.allocator;

    var doc = PdfDocument.init(allocator);
    defer doc.deinit();
    const rgb = [_]u8{ 255, 0, 0, 0, 255, 0 };
    const alpha = [_]u8{ 255, 0 };
    const opaque_id = try doc.addImage(.{ .width = 2, .height = 1, .format = .raw_rgb, .data = &rgb });
    const masked_id = try doc.addImage(.{ .width = 2, .height = 1, .format = .raw_rgb, .data = &rgb, .alpha = &alpha });
    var cs = ContentStream.init(allocator);
    defer cs.deinit();
    try cs.drawImage(opaque_id, 0, 0, 10, 10);
    try cs.drawImage(masked_id, 20, 0, 10, 10);
    try doc.addPage(&cs);
    const pdf = try doc.build();

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, pdf, "/SMask"));
    try std.testing.expect(std.mem.indexOf(u8, pdf, "/ColorSpace /DeviceGray") != null);

    // An alpha plane of the wrong size is refused, not read out of bounds.
    var bad = PdfDocument.init(allocator);
    defer bad.deinit();
    _ = try bad.addImage(.{ .width = 2, .height = 2, .format = .raw_rgb, .data = &rgb, .alpha = &alpha });
    var cs2 = ContentStream.init(allocator);
    defer cs2.deinit();
    try bad.addPage(&cs2);
    try std.testing.expectError(error.InvalidImage, bad.build());
}
