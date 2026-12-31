//! `Intl`, ECMA-402: its object and constructors. What they format is English.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const setup = @import("../builtins/setup.zig");
const function = @import("../builtins/function.zig");
const common = @import("common.zig");
const number = @import("number.zig");
const date = @import("date.zig");
const words = @import("words.zig");
const collate = @import("collate.zig");
const zone = @import("zone.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Realm = @import("../realm.zig").Realm;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;

const statics = [_]function.Def{
    .{ .name = "getCanonicalLocales", .f = common.locales, .len = 1, .magic = 0 },
    .{ .name = "supportedValuesOf", .f = supportedValues, .len = 1 },
};

pub fn install(rt: *Runtime, r: *Realm) Error!void {
    const intl = try rt.newObject();
    try setup.tag(rt, intl, "Intl");
    try setup.methods(rt, intl, &statics);
    try r.global.put(rt, try setup.keyOf(rt, "Intl"), .{ .object = intl }, .hidden);
    inline for (.{
        .{ "Collator", collate.constructor, 0, Realm.Slot.intl_collator_prototype, &collate.methods },
        .{ "DateTimeFormat", date.constructor, 0, Realm.Slot.intl_date_time_format_prototype, &date.methods },
        .{ "DisplayNames", words.namesConstructor, 2, Realm.Slot.intl_display_names_prototype, &words.names_methods },
        .{ "ListFormat", words.listConstructor, 0, Realm.Slot.intl_list_format_prototype, &words.list_methods },
        .{ "Locale", words.localeConstructor, 1, Realm.Slot.intl_locale_prototype, &words.locale_methods },
        .{ "NumberFormat", number.constructor, 0, Realm.Slot.intl_number_format_prototype, &number.methods },
        .{ "PluralRules", number.pluralConstructor, 0, Realm.Slot.intl_plural_rules_prototype, &number.plural_methods },
        .{ "RelativeTimeFormat", words.relativeConstructor, 0, Realm.Slot.intl_relative_time_format_prototype, &words.relative_methods },
        .{ "Segmenter", words.segmenterConstructor, 0, Realm.Slot.intl_segmenter_prototype, &words.segmenter_methods },
    }) |x| {
        const p = try rt.newObject();
        r.slots.set(x[3], p);
        const c = try function.newNative(rt, x[1], x[0], x[2], 0, &.{});
        c.flags.constructor = true;
        try c.put(rt, rt.key(.prototype), .{ .object = p }, .none);
        try p.put(rt, rt.key(.constructor), .{ .object = c }, .hidden);
        try setup.methods(rt, p, x[4]);
        try setup.tag(rt, p, "Intl." ++ x[0]);
        if (x[3] == .intl_locale_prototype) r.slots.set(.intl_locale, c) else try setup.methods(rt, c, &.{.{ .name = "supportedLocalesOf", .f = common.locales, .len = 1, .magic = 1 }});
        try intl.put(rt, try setup.keyOf(rt, x[0]), .{ .object = c }, .hidden);
    }
    const segments = try rt.newObject();
    r.slots.set(.intl_segments_prototype, segments);
    try setup.methods(rt, segments, &words.segments_methods);
    const it = try Object.create(rt, r.get(.iterator_prototype), .ordinary);
    r.slots.set(.intl_segment_iterator_prototype, it);
    try setup.methods(rt, it, &words.segment_iterator_methods);
    try setup.tag(rt, it, "Segmenter String Iterator");
}

fn supportedValues(rt: *Runtime, c: *const Call) Error!Value {
    var buf: [32]u8 = undefined;
    const s = try common.bytes(rt, c.arg(0), &buf);
    const Key = enum { calendar, collation, currency, numberingSystem, timeZone, unit };
    const k = std.meta.stringToEnum(Key, s) orelse return rt.throwRange("Invalid key : {s}", .{s});
    const out = try rt.newArray(&.{});
    switch (k) {
        .calendar => try item(rt, out, "gregory"),
        .collation => try item(rt, out, "default"),
        .numberingSystem => try item(rt, out, "latn"),
        .currency => for (number.currencyCodes()) |x| try item(rt, out, x),
        .unit => for (number.unitNames()) |x| try item(rt, out, x),
        .timeZone => {
            // In the order of code units, which is not that of the table.
            var list: std.ArrayList([]const u8) = .empty;
            defer list.deinit(rt.gpa);
            var it = zone.names();
            while (it.next()) |line| {
                const n = line[0..std.mem.indexOfScalar(u8, line, ' ').?];
                if ((zone.Zone.find(n) orelse continue) == .named) try list.append(rt.gpa, n);
            }
            try list.append(rt.gpa, "UTC");
            try rt.tick(list.items.len);
            std.mem.sort([]const u8, list.items, {}, struct {
                fn less(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.less);
            for (list.items) |x| try item(rt, out, x);
        },
    }
    return .{ .object = out };
}

fn item(rt: *Runtime, out: *Object, s: []const u8) Error!void {
    const m = rt.heap.mark();
    defer rt.heap.release(m);
    try out.createData(rt, .{ .index = out.array_len }, .{ .string = try string.fromLatin1(rt, s) });
}
