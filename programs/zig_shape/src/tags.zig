//! Script and language names, as OpenType spells them.
const std = @import("std");
const data = @import("data.zig");
const Tag = data.Tag;
const tag = data.tag;
const Script = @import("unicode.zig").Script;
const ucd = @import("ucd/languages.zig");

pub const max_scripts = 3;
pub const max_languages = 3;

pub const List = struct {
    items: [3]Tag = undefined,
    len: usize = 0,

    fn add(l: *List, t: Tag) void {
        if (l.len == l.items.len) return;
        l.items[l.len] = t;
        l.len += 1;
    }

    pub fn slice(l: *const List) []const Tag {
        return l.items[0..l.len];
    }
};

fn read(t: [4]u8) Tag {
    return std.mem.readInt(u32, &t, .big);
}

/// Script tags to look for, newest specification first. A `-x-hbsc-` subtag of `language`
/// overrides the script, as in HarfBuzz.
pub fn scripts(s: Script, language: []const u8) List {
    var l: List = .{};
    if (privateUse(language, "-hbsc", std.ascii.toLower)) |t| {
        l.add(t);
        return l;
    }
    const second: Tag = switch (s) {
        .beng => tag("bng2"),
        .deva => tag("dev2"),
        .gujr => tag("gjr2"),
        .guru => tag("gur2"),
        .knda => tag("knd2"),
        .mlym => tag("mlm2"),
        .orya => tag("ory2"),
        .taml => tag("tml2"),
        .telu => tag("tel2"),
        .mymr => tag("mym2"),
        else => 0,
    };
    if (second != 0) {
        if (s != .mymr) l.add(second | '3');
        l.add(second);
    }
    l.add(switch (s) {
        .hira => tag("kana"),
        .laoo => tag("lao "),
        .yiii => tag("yi  "),
        .nkoo => tag("nko "),
        .vaii => tag("vai "),
        else => read(s.tag()) | 0x20000000,
    });
    return l;
}

/// Language system tags for a BCP 47 tag, best first; none when OpenType has no such system.
pub fn languages(bcp47: []const u8) List {
    var l: List = .{};
    if (bcp47.len == 0 or bcp47.len > 256) return l;
    var buf: [256]u8 = undefined;
    const lang = std.ascii.lowerString(&buf, bcp47);
    for (lang) |*c| if (c.* == '_') {
        c.* = '-';
    };
    if (privateUse(lang, "-hbot", std.ascii.toUpper)) |t| {
        l.add(t);
        return l;
    }
    // Extensions and private use say nothing more about the language.
    var end = lang.len;
    if (std.mem.startsWith(u8, lang, "x-")) end = 0;
    var i: usize = 1;
    while (i + 1 < lang.len) : (i += 1) {
        if (lang[i - 1] == '-' and lang[i + 1] == '-') {
            end = @min(end, i - 1);
            break;
        }
    }
    const main = lang[0..end];
    if (main.len == 0) return l;
    for (ucd.complex) |c| {
        if (!complexMatches(c, main)) continue;
        for (c.tags) |t| l.add(read(t));
        return l;
    }
    var parts = std.mem.splitScalar(u8, main, '-');
    var first = parts.next().?;
    // An extended language subtag (zh-yue) says more than the macrolanguage.
    if (parts.next()) |ext| {
        if (main.len >= 6 and ext.len == 3 and std.ascii.isAlphabetic(ext[0])) first = ext;
    }
    const found = std.sort.binarySearch(ucd.Language, &ucd.languages, first, struct {
        fn order(k: []const u8, e: ucd.Language) std.math.Order {
            return std.mem.order(u8, k, e.subtag);
        }
    }.order);
    if (found) |k| {
        for (ucd.languages[k].tags) |t| l.add(read(t));
    } else if (first.len == 3) {
        // Many system tags are the ISO 639-3 code in capitals.
        l.add(read(.{ std.ascii.toUpper(first[0]), std.ascii.toUpper(first[1]), std.ascii.toUpper(first[2]), ' ' }));
    }
    return l;
}

fn complexMatches(c: ucd.Complex, lang: []const u8) bool {
    if (c.whole) return std.mem.eql(u8, lang, c.prefix);
    if (!std.mem.startsWith(u8, lang, c.prefix)) return false;
    if (c.subtag.len == 0) return lang.len == c.prefix.len or lang[c.prefix.len] == '-';
    var it = std.mem.splitScalar(u8, lang, '-');
    _ = it.next();
    while (it.next()) |s| if (std.mem.startsWith(u8, s, c.subtag)) {
        if (s.len == c.subtag.len or !std.ascii.isAlphanumeric(s[c.subtag.len])) return true;
    };
    return false;
}

/// `x-hbscabcd` or `x-hbsc-61626364`.
fn privateUse(lang_: []const u8, prefix: []const u8, comptime case: fn (u8) u8) ?Tag {
    if (lang_.len > 256) return null;
    var buf: [256]u8 = undefined;
    const lang = std.ascii.lowerString(&buf, lang_);
    const x = if (std.mem.startsWith(u8, lang, "x-")) 0 else (std.mem.indexOf(u8, lang, "-x-") orelse return null) + 1;
    const at = std.mem.indexOf(u8, lang[x..], prefix) orelse return null;
    var s = lang[x + at + prefix.len ..];
    var t: [4]u8 = @splat(' ');
    if (s.len > 0 and s[0] == '-') {
        s = s[1..];
        if (s.len < 8) return null;
        return std.fmt.parseInt(u32, s[0..8], 16) catch null;
    }
    var n: usize = 0;
    while (n < 4 and n < s.len and std.ascii.isAlphanumeric(s[n])) : (n += 1) t[n] = case(s[n]);
    if (n == 0) return null;
    const v = read(t);
    // The one tag whose case is fixed.
    return if (v & 0xDFDFDFDF == tag("DFLT")) tag("DFLT") else v;
}
