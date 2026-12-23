// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! DOCX numbering parser: which lists are numbered and which are bulleted.
//!
//! A list paragraph's `w:numPr` names a `w:numId` and a level (`w:ilvl`).
//! In word/numbering.xml the `w:num` with that id points at a
//! `w:abstractNum`, whose `w:lvl` for that level gives the marker format
//! (`w:numFmt`: "bullet", "decimal", "lowerLetter", "none", …) and the first
//! number (`w:start`). A `w:lvlOverride` inside the `w:num` may replace a
//! level's definition (`w:lvl`) or only its first number
//! (`w:startOverride`); either wins over the abstract definition.
//! numId 0 means "no numbering" (ECMA-376 Part 1, 17.9.18).
//!
//! What a reader sees in front of an item is the level's `w:lvlText` with
//! each `%k` replaced by level k's number in that level's own format: "%1.%2"
//! prints 2.1, "(%1)" over lowerLetter prints (a). `label` builds it.

const std = @import("std");
const xml = @import("xml.zig");
const test_alloc = @import("test_alloc.zig");

pub const LevelFormat = enum {
    /// A visible bullet character.
    bullet,
    /// Any counted format: decimal, letters, roman numerals, ordinals.
    ordered,
    /// No visible marker (`numFmt="none"`).
    none,
};

pub const Level = struct {
    format: LevelFormat = .ordered,
    start: u32 = 1,
};

/// How a level writes its number.
pub const NumFmt = enum { decimal, decimal_zero, lower_letter, upper_letter, lower_roman, upper_roman };

/// A level's `w:lvlText` and number format. `text` is owned by the Numbering;
/// null when the level gives none.
const Marker = struct { fmt: NumFmt = .decimal, text: ?[]const u8 = null };

/// The deepest list level WordprocessingML defines (`w:ilvl` 0-8), plus one.
pub const level_count = 9;

const AbstractLevel = struct {
    abstract_id: u32,
    ilvl: u8,
    level: Level,
    marker: Marker = .{},
};

const NumRef = struct {
    num_id: u32,
    abstract_id: u32,
};

const Override = struct {
    num_id: u32,
    ilvl: u8,
    /// The level redefined by the override; null when only the start changes.
    level: ?Level,
    start: ?u32,
    marker: Marker = .{},
};

pub const Numbering = struct {
    abstract_levels: []AbstractLevel = &.{},
    nums: []NumRef = &.{},
    overrides: []Override = &.{},

    pub fn deinit(self: *Numbering, allocator: std.mem.Allocator) void {
        for (self.abstract_levels) |a| if (a.marker.text) |t| allocator.free(t);
        for (self.overrides) |o| if (o.marker.text) |t| allocator.free(t);
        allocator.free(self.abstract_levels);
        allocator.free(self.nums);
        allocator.free(self.overrides);
        self.* = .{};
    }

    fn marker(self: *const Numbering, num_id: u32, ilvl: u8) ?Marker {
        for (self.overrides) |o| {
            if (o.num_id == num_id and o.ilvl == ilvl and o.level != null) return o.marker;
        }
        const abstract_id = for (self.nums) |n| {
            if (n.num_id == num_id) break n.abstract_id;
        } else return null;
        for (self.abstract_levels) |a| {
            if (a.abstract_id == abstract_id and a.ilvl == ilvl) return a.marker;
        }
        return null;
    }

    /// The text in front of an item at `ilvl`, given each level's current
    /// number (0 for a level not reached yet, which prints its first number).
    /// Null when the level has no `w:lvlText`. Caller frees.
    pub fn label(self: *const Numbering, allocator: std.mem.Allocator, num_id: u32, ilvl: u8, counts: *const [level_count]u32) error{OutOfMemory}!?[]u8 {
        const pattern = (self.marker(num_id, ilvl) orelse return null).text orelse return null;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        var i: usize = 0;
        while (i < pattern.len) : (i += 1) {
            if (pattern[i] == '%' and i + 1 < pattern.len and pattern[i + 1] >= '1' and pattern[i + 1] <= '9') {
                const k: u8 = pattern[i + 1] - '1';
                const first = if (self.level(num_id, k)) |l| l.start else 1;
                const n = if (counts[k] == 0) first else counts[k];
                const fmt = if (self.marker(num_id, k)) |m| m.fmt else .decimal;
                try appendNumber(allocator, &out, fmt, n);
                i += 1;
            } else {
                try out.append(allocator, pattern[i]);
            }
        }
        return try out.toOwnedSlice(allocator);
    }

    /// The level a list paragraph uses, or null when the numbering part does
    /// not define it (the paragraph is then a list item of unknown kind).
    pub fn level(self: *const Numbering, num_id: u32, ilvl: u8) ?Level {
        var start_override: ?u32 = null;
        for (self.overrides) |o| {
            if (o.num_id != num_id or o.ilvl != ilvl) continue;
            if (o.level) |l| return if (o.start) |s| .{ .format = l.format, .start = s } else l;
            start_override = o.start;
        }
        const abstract_id = for (self.nums) |n| {
            if (n.num_id == num_id) break n.abstract_id;
        } else return null;
        for (self.abstract_levels) |a| {
            if (a.abstract_id == abstract_id and a.ilvl == ilvl) {
                return .{ .format = a.level.format, .start = start_override orelse a.level.start };
            }
        }
        return null;
    }
};

fn formatOf(num_fmt: []const u8) LevelFormat {
    if (std.mem.eql(u8, num_fmt, "bullet")) return .bullet;
    if (std.mem.eql(u8, num_fmt, "none")) return .none;
    return .ordered;
}

fn numFmtOf(num_fmt: []const u8) NumFmt {
    const names = [_]struct { []const u8, NumFmt }{
        .{ "decimalZero", .decimal_zero },   .{ "lowerLetter", .lower_letter }, .{ "upperLetter", .upper_letter },
        .{ "lowerRoman", .lower_roman },     .{ "upperRoman", .upper_roman },
    };
    for (names) |n| if (std.mem.eql(u8, num_fmt, n[0])) return n[1];
    return .decimal;
}

fn appendNumber(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), fmt: NumFmt, n: u32) !void {
    switch (fmt) {
        // a … z, aa … zz, aaa …: the letter repeated (ECMA-376 17.18.59).
        .lower_letter, .upper_letter => if (n >= 1 and n <= 26 * 8) {
            const base: u8 = if (fmt == .lower_letter) 'a' else 'A';
            return out.appendNTimes(allocator, base + @as(u8, @intCast((n - 1) % 26)), (n - 1) / 26 + 1);
        },
        .lower_roman, .upper_roman => if (n >= 1 and n < 4000) {
            const values = [_]u32{ 1000, 900, 500, 400, 100, 90, 50, 40, 10, 9, 5, 4, 1 };
            const digits = [_][]const u8{ "m", "cm", "d", "cd", "c", "xc", "l", "xl", "x", "ix", "v", "iv", "i" };
            var rest = n;
            for (values, digits) |v, d| while (rest >= v) : (rest -= v) {
                for (d) |c| try out.append(allocator, if (fmt == .upper_roman) std.ascii.toUpper(c) else c);
            };
            return;
        },
        .decimal, .decimal_zero => {},
    }
    if (fmt == .decimal_zero and n < 10) try out.append(allocator, '0');
    try out.print(allocator, "{d}", .{n});
}

fn parseU32(attrs: []const xml.Attr, name: []const u8) ?u32 {
    const v = xml.getAttr(attrs, name) orelse return null;
    return std.fmt.parseInt(u32, v, 10) catch null;
}

fn parseU8(attrs: []const xml.Attr, name: []const u8) ?u8 {
    const v = xml.getAttr(attrs, name) orelse return null;
    return std.fmt.parseInt(u8, v, 10) catch null;
}

/// Reads word/numbering.xml. Malformed ids or levels are skipped, never fatal:
/// the paragraphs that name them read as list items of unknown kind.
pub fn parseNumbering(allocator: std.mem.Allocator, xml_data: []const u8) !Numbering {
    var abstract_levels: std.ArrayListUnmanaged(AbstractLevel) = .empty;
    errdefer {
        for (abstract_levels.items) |a| if (a.marker.text) |t| allocator.free(t);
        abstract_levels.deinit(allocator);
    }
    var nums: std.ArrayListUnmanaged(NumRef) = .empty;
    errdefer nums.deinit(allocator);
    var overrides: std.ArrayListUnmanaged(Override) = .empty;
    errdefer {
        for (overrides.items) |o| if (o.marker.text) |t| allocator.free(t);
        overrides.deinit(allocator);
    }

    // Where the parser is: inside an abstractNum (its id), a num (its id),
    // a lvlOverride (its level), and the lvl being read.
    var abstract_id: ?u32 = null;
    var num_id: ?u32 = null;
    var override_ilvl: ?u8 = null;
    var override_start: ?u32 = null;
    var override_level: ?Level = null;
    var lvl_ilvl: ?u8 = null;
    var lvl: Level = .{};
    // The marker being read; its text and the override's are slices of
    // xml_data until they are copied into a finished level.
    var mark: Marker = .{};
    var override_mark: Marker = .{};

    var parser = xml.XmlParser.init(xml_data);
    while (parser.next()) |event| {
        switch (event) {
            .element_start => |es| {
                const name = es.name;
                if (std.mem.eql(u8, name, "abstractNum")) {
                    abstract_id = parseU32(es.attrs, "abstractNumId");
                } else if (std.mem.eql(u8, name, "num")) {
                    num_id = parseU32(es.attrs, "numId");
                } else if (std.mem.eql(u8, name, "abstractNumId") and num_id != null) {
                    if (parseU32(es.attrs, "val")) |a| {
                        try nums.append(allocator, .{ .num_id = num_id.?, .abstract_id = a });
                    }
                } else if (std.mem.eql(u8, name, "lvlOverride") and num_id != null) {
                    override_ilvl = parseU8(es.attrs, "ilvl");
                    override_start = null;
                    override_level = null;
                    if (es.self_closing) override_ilvl = null;
                } else if (std.mem.eql(u8, name, "startOverride") and override_ilvl != null) {
                    override_start = parseU32(es.attrs, "val");
                } else if (std.mem.eql(u8, name, "lvl")) {
                    lvl_ilvl = parseU8(es.attrs, "ilvl");
                    lvl = .{};
                    mark = .{};
                } else if (std.mem.eql(u8, name, "lvlText") and lvl_ilvl != null) {
                    mark.text = xml.getAttr(es.attrs, "val");
                } else if (std.mem.eql(u8, name, "numFmt") and lvl_ilvl != null) {
                    if (xml.getAttr(es.attrs, "val")) |v| {
                        lvl.format = formatOf(v);
                        mark.fmt = numFmtOf(v);
                    }
                } else if (std.mem.eql(u8, name, "start") and lvl_ilvl != null) {
                    if (parseU32(es.attrs, "val")) |s| lvl.start = s;
                }
            },
            .element_end => |name| {
                if (std.mem.eql(u8, name, "lvl")) {
                    if (lvl_ilvl) |ilvl| {
                        if (override_ilvl != null) {
                            override_level = lvl;
                            override_mark = mark;
                        } else if (abstract_id) |a| {
                            const text = if (mark.text) |t| try xml.decodeAlloc(allocator, t) else null;
                            errdefer if (text) |t| allocator.free(t);
                            try abstract_levels.append(allocator, .{ .abstract_id = a, .ilvl = ilvl, .level = lvl, .marker = .{ .fmt = mark.fmt, .text = text } });
                        }
                    }
                    lvl_ilvl = null;
                } else if (std.mem.eql(u8, name, "lvlOverride")) {
                    if (override_ilvl) |ilvl| {
                        if (override_level != null or override_start != null) {
                            const text = if (override_level != null) (if (override_mark.text) |t| try xml.decodeAlloc(allocator, t) else null) else null;
                            errdefer if (text) |t| allocator.free(t);
                            try overrides.append(allocator, .{
                                .num_id = num_id.?,
                                .ilvl = ilvl,
                                .level = override_level,
                                .start = override_start,
                                .marker = .{ .fmt = override_mark.fmt, .text = text },
                            });
                        }
                    }
                    override_ilvl = null;
                } else if (std.mem.eql(u8, name, "abstractNum")) {
                    abstract_id = null;
                } else if (std.mem.eql(u8, name, "num")) {
                    num_id = null;
                }
            },
            .text => {},
        }
    }

    const al = try abstract_levels.toOwnedSlice(allocator);
    errdefer {
        for (al) |a| if (a.marker.text) |t| allocator.free(t);
        allocator.free(al);
    }
    const ns = try nums.toOwnedSlice(allocator);
    errdefer allocator.free(ns);
    return .{ .abstract_levels = al, .nums = ns, .overrides = try overrides.toOwnedSlice(allocator) };
}

test "decimal, bullet and none levels, a start, and both kinds of override" {
    const data =
        \\<w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        \\  <w:abstractNum w:abstractNumId="0">
        \\    <w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="decimal"/></w:lvl>
        \\    <w:lvl w:ilvl="1"><w:start w:val="1"/><w:numFmt w:val="bullet"/></w:lvl>
        \\  </w:abstractNum>
        \\  <w:abstractNum w:abstractNumId="1">
        \\    <w:lvl w:ilvl="0"><w:start w:val="4"/><w:numFmt w:val="lowerLetter"/></w:lvl>
        \\    <w:lvl w:ilvl="1"><w:numFmt w:val="none"/></w:lvl>
        \\  </w:abstractNum>
        \\  <w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num>
        \\  <w:num w:numId="2"><w:abstractNumId w:val="1"/></w:num>
        \\  <w:num w:numId="3"><w:abstractNumId w:val="0"/>
        \\    <w:lvlOverride w:ilvl="0"><w:startOverride w:val="7"/></w:lvlOverride>
        \\  </w:num>
        \\  <w:num w:numId="4"><w:abstractNumId w:val="0"/>
        \\    <w:lvlOverride w:ilvl="0"><w:lvl w:ilvl="0"><w:numFmt w:val="bullet"/></w:lvl></w:lvlOverride>
        \\  </w:num>
        \\</w:numbering>
    ;
    var n = try parseNumbering(std.testing.allocator, data);
    defer n.deinit(std.testing.allocator);
    try std.testing.expectEqual(Level{ .format = .ordered, .start = 1 }, n.level(1, 0).?);
    try std.testing.expectEqual(LevelFormat.bullet, n.level(1, 1).?.format);
    try std.testing.expectEqual(Level{ .format = .ordered, .start = 4 }, n.level(2, 0).?);
    try std.testing.expectEqual(LevelFormat.none, n.level(2, 1).?.format);
    try std.testing.expectEqual(Level{ .format = .ordered, .start = 7 }, n.level(3, 0).?);
    try std.testing.expectEqual(LevelFormat.bullet, n.level(4, 0).?.format);
    // Levels and lists the part does not define are unknown, not guessed.
    try std.testing.expectEqual(@as(?Level, null), n.level(1, 5));
    try std.testing.expectEqual(@as(?Level, null), n.level(99, 0));
}

test "an empty or junk numbering part reads as no lists" {
    var n = try parseNumbering(std.testing.allocator, "<w:numbering><w:num w:numId=\"x\"/></w:numbering>");
    defer n.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?Level, null), n.level(1, 0));
}

test "no leak when an allocation fails part-way" {
    const data =
        \\<w:numbering><w:abstractNum w:abstractNumId="0"><w:lvl w:ilvl="0"><w:numFmt w:val="decimal"/><w:lvlText w:val="(%1)"/></w:lvl></w:abstractNum>
        \\<w:num w:numId="1"><w:abstractNumId w:val="0"/><w:lvlOverride w:ilvl="0"><w:startOverride w:val="2"/><w:lvl w:ilvl="0"><w:lvlText w:val="%1)"/></w:lvl></w:lvlOverride></w:num></w:numbering>
    ;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(a: std.mem.Allocator, d: []const u8) !void {
            // Every growth a fresh allocation, so each run counts the same.
            var no_in_place: test_alloc.NoInPlace = .{ .child = a };
            const na = no_in_place.allocator();
            var n = try parseNumbering(na, d);
            n.deinit(na);
        }
    }.run, .{data});
}

test "labels: each %k in its own level's format, from the counts" {
    // Formats and examples from ECMA-376 Part 1, 17.9.11 (lvlText) and
    // 17.18.59 (ST_NumberFormat).
    const data =
        \\<w:numbering><w:abstractNum w:abstractNumId="0">
        \\<w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="upperRoman"/><w:lvlText w:val="Article %1."/></w:lvl>
        \\<w:lvl w:ilvl="1"><w:numFmt w:val="decimalZero"/><w:lvlText w:val="%1.%2"/></w:lvl>
        \\<w:lvl w:ilvl="2"><w:numFmt w:val="lowerLetter"/><w:lvlText w:val="(%3) &amp;"/></w:lvl>
        \\<w:lvl w:ilvl="3"><w:start w:val="7"/><w:numFmt w:val="lowerRoman"/><w:lvlText w:val="%4%%9%"/></w:lvl>
        \\<w:lvl w:ilvl="4"><w:numFmt w:val="decimal"/></w:lvl>
        \\</w:abstractNum><w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num></w:numbering>
    ;
    const a = std.testing.allocator;
    var n = try parseNumbering(a, data);
    defer n.deinit(a);
    const cases = [_]struct { u8, [level_count]u32, ?[]const u8 }{
        .{ 0, .{ 4, 0, 0, 0, 0, 0, 0, 0, 0 }, "Article IV." },
        .{ 0, .{ 1999, 0, 0, 0, 0, 0, 0, 0, 0 }, "Article MCMXCIX." },
        .{ 1, .{ 2, 3, 0, 0, 0, 0, 0, 0, 0 }, "II.03" },
        .{ 1, .{ 2, 12, 0, 0, 0, 0, 0, 0, 0 }, "II.12" },
        .{ 2, .{ 1, 1, 27, 0, 0, 0, 0, 0, 0 }, "(aa) &" },
        .{ 3, .{ 1, 1, 1, 0, 0, 0, 0, 0, 0 }, "vii%1%" }, // not reached: its start; %9 undefined: 1
        .{ 4, .{ 1, 1, 1, 1, 1, 0, 0, 0, 0 }, null }, // no lvlText
    };
    for (cases) |c| {
        const got = try n.label(a, 1, c[0], &c[1]);
        defer if (got) |g| a.free(g);
        if (c[2]) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expect(got == null);
    }
    // A count too big for letters or numerals is written in digits.
    const big = (try n.label(a, 1, 2, &.{ 1, 1, 4_000_000_000, 0, 0, 0, 0, 0, 0 })).?;
    defer a.free(big);
    try std.testing.expectEqualStrings("(4000000000) &", big);
}
