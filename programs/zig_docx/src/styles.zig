//! DOCX Styles Parser
//!
//! Parses word/styles.xml to map style IDs (e.g. "Heading1") to
//! semantic types used by the document model.

const std = @import("std");
const xml = @import("xml.zig");

pub const StyleType = enum {
    heading1,
    heading2,
    heading3,
    heading4,
    heading5,
    heading6,
    title,
    subtitle,
    list_paragraph,
    normal,
    toc,
    // MD → DOCX styles (also recognized on round-trip DOCX → MD → DOCX)
    code_block,
    blockquote,
    horizontal_rule,
    page_break, // standalone paragraph carrying a hard Word page break
    other,
};

pub const StyleInfo = struct {
    id: []const u8,
    style_type: StyleType,
    is_bold: bool,
    is_italic: bool,
    /// The list the style itself puts its paragraphs in (`w:numPr` in the
    /// style: Word's "List Number", or headings numbered 1, 1.1, …).
    num_id: ?u32 = null,
    num_level: ?u8 = null,
    /// styleId this style builds on; "" for none. Owned.
    based_on: []const u8 = "",
    /// Its place in the list of styles, when `based_on` is one of them.
    base: ?usize = null,
};

/// styleId to place in the list of styles. Of two with one id the first counts.
pub const StyleIndex = std.StringHashMapUnmanaged(usize);

pub fn indexStyles(allocator: std.mem.Allocator, styles: []const StyleInfo) !StyleIndex {
    var index: StyleIndex = .empty;
    errdefer index.deinit(allocator);
    for (styles, 0..) |s, i| {
        const entry = try index.getOrPut(allocator, s.id);
        if (!entry.found_existing) entry.value_ptr.* = i;
    }
    return index;
}

pub fn freeStyles(allocator: std.mem.Allocator, styles: []const StyleInfo) void {
    for (styles) |s| {
        allocator.free(s.id);
        if (s.based_on.len > 0) allocator.free(s.based_on);
    }
    if (styles.len > 0) allocator.free(styles);
}

/// The numbering a style gives its paragraphs, its own or inherited.
pub const StyleNumbering = struct { num_id: u32, level: u8 };

pub fn styleNumbering(styles: []const StyleInfo, style: *const StyleInfo) ?StyleNumbering {
    var level: ?u8 = null;
    var s = style;
    // A chain longer than this is a loop, not a style sheet.
    for (0..16) |_| {
        level = level orelse s.num_level;
        if (s.num_id) |id| return .{ .num_id = id, .level = level orelse 0 };
        s = &styles[s.base orelse return null];
    }
    return null;
}

/// An ST_OnOff attribute: absent means on; "0", "false" and "off" mean off.
pub fn onOffValue(val: ?[]const u8) bool {
    const v = val orelse return true;
    return !(std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "off"));
}

/// Classify a style name to a semantic type
fn classifyStyleName(name: []const u8) StyleType {
    // Case-insensitive matching on common Word style names
    var lower_buf: [64]u8 = undefined;
    const len = @min(name.len, lower_buf.len);
    for (name[0..len], 0..) |c, i| {
        lower_buf[i] = if (c >= 'A' and c <= 'Z') c + 32 else c;
    }
    const lower = lower_buf[0..len];

    if (std.mem.eql(u8, lower, "heading 1") or std.mem.eql(u8, lower, "heading1")) return .heading1;
    if (std.mem.eql(u8, lower, "heading 2") or std.mem.eql(u8, lower, "heading2")) return .heading2;
    if (std.mem.eql(u8, lower, "heading 3") or std.mem.eql(u8, lower, "heading3")) return .heading3;
    if (std.mem.eql(u8, lower, "heading 4") or std.mem.eql(u8, lower, "heading4")) return .heading4;
    if (std.mem.eql(u8, lower, "heading 5") or std.mem.eql(u8, lower, "heading5")) return .heading5;
    if (std.mem.eql(u8, lower, "heading 6") or std.mem.eql(u8, lower, "heading6")) return .heading6;
    if (std.mem.eql(u8, lower, "title")) return .title;
    if (std.mem.eql(u8, lower, "subtitle")) return .subtitle;
    if (std.mem.eql(u8, lower, "list paragraph") or std.mem.eql(u8, lower, "listparagraph")) return .list_paragraph;
    if (std.mem.eql(u8, lower, "normal")) return .normal;
    if (std.mem.startsWith(u8, lower, "toc")) return .toc;

    return .other;
}

/// Also try to classify by style ID directly (Word often uses IDs like "Heading1")
pub fn classifyStyleId(id: []const u8) StyleType {
    if (std.mem.eql(u8, id, "Heading1")) return .heading1;
    if (std.mem.eql(u8, id, "Heading2")) return .heading2;
    if (std.mem.eql(u8, id, "Heading3")) return .heading3;
    if (std.mem.eql(u8, id, "Heading4")) return .heading4;
    if (std.mem.eql(u8, id, "Heading5")) return .heading5;
    if (std.mem.eql(u8, id, "Heading6")) return .heading6;
    if (std.mem.eql(u8, id, "Title")) return .title;
    if (std.mem.eql(u8, id, "Subtitle")) return .subtitle;
    if (std.mem.eql(u8, id, "ListParagraph")) return .list_paragraph;
    if (std.mem.eql(u8, id, "Normal")) return .normal;
    return .other;
}

pub fn parseStyles(allocator: std.mem.Allocator, xml_data: []const u8) ![]StyleInfo {
    var styles: std.ArrayListUnmanaged(StyleInfo) = .empty;
    errdefer {
        for (styles.items) |s| {
            allocator.free(s.id);
            if (s.based_on.len > 0) allocator.free(s.based_on);
        }
        styles.deinit(allocator);
    }

    var parser = xml.XmlParser.init(xml_data);

    var in_style = false;
    var current_id: []const u8 = "";
    var current_type: StyleType = .other;
    var current_bold = false;
    var current_italic = false;
    var in_rpr = false;
    var in_num_pr = false;
    var current_num_id: ?u32 = null;
    var current_num_level: ?u8 = null;
    var current_based_on: []const u8 = "";

    while (parser.next()) |event| {
        switch (event) {
            .element_start => |es| {
                if (std.mem.eql(u8, es.name, "style")) {
                    in_style = true;
                    current_bold = false;
                    current_italic = false;
                    current_type = .other;
                    current_num_id = null;
                    current_num_level = null;
                    current_based_on = "";
                    current_id = xml.getAttr(es.attrs, "styleId") orelse "";
                    // Pre-classify by ID
                    current_type = classifyStyleId(current_id);
                } else if (in_style and std.mem.eql(u8, es.name, "name")) {
                    const name_val = xml.getAttr(es.attrs, "val") orelse "";
                    const from_name = classifyStyleName(name_val);
                    // Name classification overrides ID if it's more specific
                    if (from_name != .other) current_type = from_name;
                } else if (in_style and std.mem.eql(u8, es.name, "basedOn")) {
                    current_based_on = xml.getAttr(es.attrs, "val") orelse "";
                } else if (in_style and std.mem.eql(u8, es.name, "numPr")) {
                    in_num_pr = true;
                } else if (in_style and in_num_pr and std.mem.eql(u8, es.name, "numId")) {
                    current_num_id = std.fmt.parseInt(u32, xml.getAttr(es.attrs, "val") orelse "", 10) catch null;
                } else if (in_style and in_num_pr and std.mem.eql(u8, es.name, "ilvl")) {
                    current_num_level = std.fmt.parseInt(u8, xml.getAttr(es.attrs, "val") orelse "", 10) catch null;
                } else if (in_style and std.mem.eql(u8, es.name, "rPr")) {
                    in_rpr = true;
                } else if (in_style and in_rpr and std.mem.eql(u8, es.name, "b")) {
                    // <w:b/> means bold (unless val="0")
                    current_bold = onOffValue(xml.getAttr(es.attrs, "val"));
                } else if (in_style and in_rpr and std.mem.eql(u8, es.name, "i")) {
                    current_italic = onOffValue(xml.getAttr(es.attrs, "val"));
                }
            },
            .element_end => |name| {
                if (std.mem.eql(u8, name, "rPr")) {
                    in_rpr = false;
                } else if (std.mem.eql(u8, name, "numPr")) {
                    in_num_pr = false;
                } else if (std.mem.eql(u8, name, "style")) {
                    if (in_style and current_id.len > 0) {
                        const id = try allocator.dupe(u8, current_id);
                        errdefer allocator.free(id);
                        const based_on = if (current_based_on.len > 0) try allocator.dupe(u8, current_based_on) else "";
                        errdefer if (based_on.len > 0) allocator.free(based_on);
                        try styles.append(allocator, .{
                            .id = id,
                            .style_type = current_type,
                            .is_bold = current_bold,
                            .is_italic = current_italic,
                            .num_id = current_num_id,
                            .num_level = current_num_level,
                            .based_on = based_on,
                        });
                    }
                    in_style = false;
                }
            },
            else => {},
        }
    }

    try parser.finish();

    var index = try indexStyles(allocator, styles.items);
    defer index.deinit(allocator);
    for (styles.items) |*s| if (s.based_on.len > 0) {
        s.base = index.get(s.based_on);
    };
    return styles.toOwnedSlice(allocator);
}

pub fn findStyleById(styles: []const StyleInfo, id: []const u8) ?*const StyleInfo {
    for (styles) |*s| {
        if (std.mem.eql(u8, s.id, id)) return s;
    }
    return null;
}

test "classify style names" {
    try std.testing.expectEqual(StyleType.heading1, classifyStyleName("heading 1"));
    try std.testing.expectEqual(StyleType.heading1, classifyStyleName("Heading 1"));
    try std.testing.expectEqual(StyleType.list_paragraph, classifyStyleName("List Paragraph"));
    try std.testing.expectEqual(StyleType.normal, classifyStyleName("Normal"));
    try std.testing.expectEqual(StyleType.other, classifyStyleName("MyCustomStyle"));
}

test "classify style IDs" {
    try std.testing.expectEqual(StyleType.heading2, classifyStyleId("Heading2"));
    try std.testing.expectEqual(StyleType.list_paragraph, classifyStyleId("ListParagraph"));
    try std.testing.expectEqual(StyleType.other, classifyStyleId("CustomId"));
}

test "a style's numbering comes from the style or the one it builds on; a loop ends" {
    const a = std.testing.allocator;
    const list = try parseStyles(a,
        \\<w:styles>
        \\<w:style w:styleId="Base"><w:pPr><w:numPr><w:ilvl w:val="1"/><w:numId w:val="5"/></w:numPr></w:pPr></w:style>
        \\<w:style w:styleId="Child"><w:basedOn w:val="Base"/></w:style>
        \\<w:style w:styleId="Deeper"><w:basedOn w:val="Child"/><w:pPr><w:numPr><w:ilvl w:val="2"/></w:numPr></w:pPr></w:style>
        \\<w:style w:styleId="A"><w:basedOn w:val="B"/></w:style><w:style w:styleId="B"><w:basedOn w:val="A"/></w:style>
        \\</w:styles>
    );
    defer {
        for (list) |s| {
            a.free(s.id);
            if (s.based_on.len > 0) a.free(s.based_on);
        }
        a.free(list);
    }
    const of = struct {
        fn of(l: []const StyleInfo, id: []const u8) ?StyleNumbering {
            return styleNumbering(l, findStyleById(l, id).?);
        }
    }.of;
    try std.testing.expectEqual(StyleNumbering{ .num_id = 5, .level = 1 }, of(list, "Child").?);
    try std.testing.expectEqual(StyleNumbering{ .num_id = 5, .level = 2 }, of(list, "Deeper").?);
    try std.testing.expectEqual(@as(?StyleNumbering, null), of(list, "A"));
}
