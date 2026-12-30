//! `autocomplete` of a control (HTML §4.10.18.7): what it is worth to a script that reads it.

const std = @import("std");

const Group = enum { off, on, normal, contact, credential };

const normal = [_][]const u8{
    "name",           "honorific-prefix", "given-name",      "additional-name", "family-name",         "honorific-suffix",   "nickname",
    "organization-title", "username",     "new-password",    "current-password", "one-time-code",      "organization",       "street-address",
    "address-line1",  "address-line2",    "address-line3",   "address-level4",  "address-level3",      "address-level2",     "address-level1",
    "country",        "country-name",     "postal-code",     "cc-name",         "cc-given-name",       "cc-additional-name", "cc-family-name",
    "cc-number",      "cc-exp",           "cc-exp-month",    "cc-exp-year",     "cc-csc",              "cc-type",            "transaction-currency",
    "transaction-amount", "language",     "bday",            "bday-day",        "bday-month",          "bday-year",          "sex",
    "url",            "photo",
};
const contact = [_][]const u8{ "tel", "tel-country-code", "tel-national", "tel-area-code", "tel-local", "tel-local-prefix", "tel-local-suffix", "tel-extension", "email", "impp" };

fn in(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

fn groupOf(s: []const u8) ?Group {
    if (std.mem.eql(u8, s, "off")) return .off;
    if (std.mem.eql(u8, s, "on")) return .on;
    if (std.mem.eql(u8, s, "webauthn")) return .credential;
    if (in(&contact, s)) return .contact;
    return if (in(&normal, s)) .normal else null;
}

/// The words of `text` in small letters with one space between them, or "" when they are not what
/// the standard knows. `hidden`: of a control nobody types into.
pub fn read(a: std.mem.Allocator, text: []const u8, hidden: bool) error{OutOfMemory}![]const u8 {
    const low = try std.ascii.allocLowerString(a, text);
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, low, " \t\n\x0c\r");
    while (it.next()) |x| try words.append(a, x);
    const list = words.items;
    if (list.len == 0) return "";
    var i = list.len - 1;
    var group = groupOf(list[i]) orelse return "";
    const most: usize = switch (group) {
        .off, .on => 1,
        .normal => 3,
        .contact => 4,
        .credential => 5,
    };
    if (list.len > most or hidden and (group == .off or group == .on)) return "";
    if (group == .credential and i > 0) {
        i -= 1;
        group = groupOf(list[i]) orelse return "";
        if (group != .normal and group != .contact) return "";
        if (i > @as(usize, if (group == .normal) 2 else 3)) return "";
    }
    if (i > 0 and group == .contact and in(&.{ "home", "work", "mobile", "fax", "pager" }, list[i - 1])) i -= 1;
    if (i > 0 and in(&.{ "shipping", "billing" }, list[i - 1])) i -= 1;
    if (i > 0 and std.mem.startsWith(u8, list[i - 1], "section-")) i -= 1;
    return if (i == 0) std.mem.join(a, " ", list) else "";
}

test "autofill details as a script reads them" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ " ON\t", "on" },            .{ "foo", "" },                  .{ "", "" },
        .{ "foo off", "" },             .{ " HOME\ntel", "home tel" },  .{ "home name", "" },
        .{ "billing  work  email", "billing work email" },               .{ "section-A bday", "section-a bday" },
        .{ "bday section-A", "" },      .{ "name webauthn", "name webauthn" }, .{ "webauthn", "webauthn" },
        .{ "on webauthn", "" },         .{ "section-a shipping work tel webauthn", "section-a shipping work tel webauthn" },
        .{ "x section-a shipping work tel webauthn", "" },
    }) |x| try t.expectEqualStrings(x[1], try read(arena.allocator(), x[0], false));
    try t.expectEqualStrings("", try read(arena.allocator(), "off", true));
    try t.expectEqualStrings("name", try read(arena.allocator(), "name", true));
}
