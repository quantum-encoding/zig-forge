//! Terminal cell representation
//!
//! A cell is one terminal column: a base character, up to `max_marks` combining marks drawn
//! on it, its style, and whether it is the left or right half of a two-column character.

const std = @import("std");
const color = @import("color.zig");
const width_mod = @import("width.zig");

pub const Color = color.Color;
pub const Style = color.Style;
pub const Attrs = color.Attrs;

/// A single terminal cell
pub const Cell = struct {
    /// Unicode codepoint (use 0 for empty, ' ' for space)
    char: u21 = ' ',
    /// Cell style
    style: Style = .{},
    /// Wide character flag (second cell of wide char)
    wide: Wide = .narrow,
    /// Combining marks drawn on `char`, in order; 0 ends the list.
    marks: [max_marks]u21 = .{ 0, 0 },

    pub const max_marks = 2;

    pub const Wide = enum(u2) {
        narrow = 0,
        wide = 1,
        wide_spacer = 2, // Placeholder for second cell of wide char
    };

    pub const empty = Cell{};
    pub const space = Cell{ .char = ' ' };

    /// Create cell with character
    pub fn init(char: u21) Cell {
        return .{ .char = char };
    }

    /// Create cell with character and style
    pub fn styled(char: u21, style: Style) Cell {
        return .{ .char = char, .style = style };
    }

    /// Create cell with character and foreground color
    pub fn withFg(char: u21, fg: Color) Cell {
        return .{ .char = char, .style = .{ .fg = fg } };
    }

    /// Create cell with character, foreground, and background
    pub fn withColors(char: u21, fg: Color, bg: Color) Cell {
        return .{ .char = char, .style = .{ .fg = fg, .bg = bg } };
    }

    /// Check if cells are visually equal
    pub fn eql(self: Cell, other: Cell) bool {
        return self.char == other.char and
            self.style.eql(other.style) and
            self.wide == other.wide and
            std.mem.eql(u21, &self.marks, &other.marks);
    }

    /// Check if cell is empty (no visible content)
    pub fn isEmpty(self: Cell) bool {
        return self.char == 0 or self.char == ' ';
    }

    /// Check if cell is a wide character spacer
    pub fn isSpacer(self: Cell) bool {
        return self.wide == .wide_spacer;
    }

    /// Get display width of character (1 or 2)
    pub fn width(self: Cell) u8 {
        return if (self.wide == .wide) 2 else 1;
    }

    /// Add a combining mark; returns false when the cell already holds `max_marks`.
    pub fn addMark(self: *Cell, mark: u21) bool {
        for (&self.marks) |*m| {
            if (m.* == 0) {
                m.* = mark;
                return true;
            }
        }
        return false;
    }

    /// The marks in use.
    pub fn markSlice(self: *const Cell) []const u21 {
        var n: usize = 0;
        while (n < max_marks and self.marks[n] != 0) n += 1;
        return self.marks[0..n];
    }
};

/// Calculate display width of a Unicode codepoint: 0 for controls and combining or
/// format characters, 2 for East Asian Wide/Fullwidth, 1 otherwise. See `width.zig`.
pub const charWidth = width_mod.charWidth;

/// Calculate display width of a string
pub const stringWidth = width_mod.stringWidth;

test "charWidth" {
    try std.testing.expectEqual(@as(u8, 1), charWidth('A'));
    try std.testing.expectEqual(@as(u8, 1), charWidth(' '));
    try std.testing.expectEqual(@as(u8, 0), charWidth(0x0300)); // Combining
    try std.testing.expectEqual(@as(u8, 2), charWidth(0x4E00)); // CJK
}

test "stringWidth" {
    try std.testing.expectEqual(@as(usize, 5), stringWidth("Hello"));
    try std.testing.expectEqual(@as(usize, 0), stringWidth(""));
}

test "Cell.eql" {
    const a = Cell.init('A');
    const b = Cell.init('A');
    const c = Cell.init('B');
    try std.testing.expect(a.eql(b));
    try std.testing.expect(!a.eql(c));
    var d = Cell.init('A');
    try std.testing.expect(d.addMark(0x301));
    try std.testing.expect(!a.eql(d));
}

test "Cell marks fill up to max_marks" {
    var c = Cell.init('e');
    try std.testing.expect(c.addMark(0x301));
    try std.testing.expect(c.addMark(0x302));
    try std.testing.expect(!c.addMark(0x303));
    try std.testing.expectEqualSlices(u21, &.{ 0x301, 0x302 }, c.markSlice());
}

// Audit tests: cases from Unicode 17.0.0 EastAsianWidth.txt and DerivedGeneralCategory.txt.
test "audit: emoji and ideographic space are wide (EAW 1F600..1F64F W, 3000 F)" {
    try std.testing.expectEqual(@as(u8, 2), charWidth(0x1F600));
    try std.testing.expectEqual(@as(u8, 2), charWidth(0x3000));
}

test "audit: Hebrew point and zero width joiner take no cell (gc Mn 05B0, Cf 200D)" {
    try std.testing.expectEqual(@as(u8, 0), charWidth(0x05B0));
    try std.testing.expectEqual(@as(u8, 0), charWidth(0x200D));
}
