//! What a font can make the shaper do: each test builds a small font that asks for far more
//! work than its text is worth, or for arithmetic past the range of a position, and looks at the
//! budget that was spent, so the answers do not depend on the machine.
const std = @import("std");
const shape = @import("zig_shape");
const testing = std.testing;

const glyphs = 13;

/// Big-endian table writer.
const Table = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn u16s(t: *Table, a: std.mem.Allocator, values: []const u16) !void {
        for (values) |v| try t.bytes.appendSlice(a, &.{ @truncate(v >> 8), @truncate(v) });
    }

    fn u32s(t: *Table, a: std.mem.Allocator, values: []const u32) !void {
        for (values) |v| try t.u16s(a, &.{ @truncate(v >> 16), @truncate(v) });
    }

    fn repeat(t: *Table, a: std.mem.Allocator, v: u16, n: usize) !void {
        for (0..n) |_| try t.u16s(a, &.{v});
    }
};

const Entry = struct { tag: *const [4]u8, data: []const u8 };

/// Letters a, b, c ... are glyphs 1, 2, 3 ..., 500 units wide, all of them bases in GDEF.
fn font(a: std.mem.Allocator, upem: u16, extra: []const Entry) ![]const u8 {
    var cmap: Table = .{};
    try cmap.u16s(a, &.{ 0, 1, 3, 1, 0, 12, 6, 10 + 2 * (glyphs - 1), 0, 'a', glyphs - 1 });
    for (1..glyphs) |g| try cmap.u16s(a, &.{@intCast(g)});
    var head: Table = .{};
    try head.u16s(a, &.{ 1, 0, 1, 0, 0, 0, 0x5F0F, 0x3CF5, 0, upem });
    try head.repeat(a, 0, 17);
    var hhea: Table = .{};
    try hhea.u16s(a, &.{ 1, 0, 800, @bitCast(@as(i16, -200)) });
    try hhea.repeat(a, 0, 13);
    try hhea.u16s(a, &.{glyphs});
    var hmtx: Table = .{};
    for (0..glyphs) |_| try hmtx.u16s(a, &.{ 500, 0 });
    var maxp: Table = .{};
    try maxp.u16s(a, &.{ 0, 0x5000, glyphs });
    const basic = [_]Entry{
        .{ .tag = "cmap", .data = cmap.bytes.items },
        .{ .tag = "head", .data = head.bytes.items },
        .{ .tag = "hhea", .data = hhea.bytes.items },
        .{ .tag = "hmtx", .data = hmtx.bytes.items },
        .{ .tag = "maxp", .data = maxp.bytes.items },
    };
    var out: Table = .{};
    var body: Table = .{};
    const n = basic.len + extra.len;
    try out.u16s(a, &.{ 1, 0, @intCast(n), 0, 0, 0 });
    // Tag order: upper case sorts first.
    for ([_][]const Entry{ extra, &basic }) |set| for (set) |e| {
        try out.bytes.appendSlice(a, e.tag);
        try out.u32s(a, &.{ 0, @intCast(12 + 16 * n + body.bytes.items.len), @intCast(e.data.len) });
        try body.bytes.appendSlice(a, e.data);
        try body.bytes.appendNTimes(a, 0, (4 - e.data.len % 4) % 4);
    };
    try out.bytes.appendSlice(a, body.bytes.items);
    return out.bytes.items;
}

/// GSUB or GPOS: the default script has one feature, whose lookups are given whole.
fn layoutTable(a: std.mem.Allocator, feature: *const [4]u8, lookups: []const []const u8) !Table {
    var t: Table = .{};
    const features = 10 + 20;
    const list = features + 12 + 2 * lookups.len;
    try t.u16s(a, &.{ 1, 0, 10, features, @intCast(list) });
    try t.u16s(a, &.{1});
    try t.bytes.appendSlice(a, "DFLT");
    try t.u16s(a, &.{ 8, 4, 0, 0, 0xFFFF, 1, 0 });
    try t.u16s(a, &.{1});
    try t.bytes.appendSlice(a, feature);
    try t.u16s(a, &.{ 8, 0, @intCast(lookups.len) });
    for (0..lookups.len) |i| try t.u16s(a, &.{@intCast(i)});
    try t.u16s(a, &.{@intCast(lookups.len)});
    var off = 2 + 2 * lookups.len;
    for (lookups) |l| {
        try t.u16s(a, &.{@intCast(off)});
        off += l.len;
    }
    for (lookups) |l| try t.bytes.appendSlice(a, l);
    return t;
}

/// An item variation store with two equal rows (glyph 1 takes the second), whose `columns` all name a region that is always 1.
fn variationStore(t: *Table, a: std.mem.Allocator, columns: u16, first: i32) !void {
    try t.u16s(a, &.{ 1, 0, 12, 1, 0, 22 });
    try t.u16s(a, &.{ 1, 1, 0, 0, 0 });
    try t.u16s(a, &.{ 2, 0x8000 | 1, columns });
    try t.repeat(a, 0, columns);
    for (0..2) |_| {
        try t.u32s(a, &.{@bitCast(first)});
        try t.repeat(a, 0, columns - 1);
    }
}

const Result = struct { err: ?shape.ShapeError, spent: i64, glyphs: [8]u32, len: usize, advance: i32 };

fn run(bytes: []const u8, text: []const u8, scale: ?i32) !Result {
    const face: shape.Face = try .init(bytes, 0);
    var f: shape.Font = .init(&face);
    if (scale) |s| f.x_scale = s;
    f.coords = &.{65536};
    var plan: shape.Plan = try .init(testing.allocator, &face, .{ .script = .latn, .direction = .ltr, .language = "" }, &.{}, f.coords);
    defer plan.deinit();
    var b: shape.Buffer = .init(testing.allocator);
    defer b.deinit();
    for (text, 0..) |c, i| try b.add(c, @intCast(i));
    // The allowance before anything is spent.
    b.enter();
    const allowed = b.ops;
    var r: Result = .{ .err = null, .spent = 0, .glyphs = @splat(0), .len = b.len, .advance = 0 };
    shape.shape(&plan, &f, &b) catch |e| {
        r.err = e;
    };
    r.spent = allowed - b.ops;
    r.len = b.len;
    for (r.glyphs[0..@min(8, b.len)], b.text()[0..@min(8, b.len)]) |*o, g| o.* = g.glyph;
    if (b.len > 0) r.advance = b.positions()[0].x_advance;
    return r;
}

const cover_all = [_]u16{ 2, 1, 0, glyphs - 1, 0 };

test "glyphs looked at in a context are paid for" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text: [1000]u8 = @splat('a');
    // Chained context by classes: one rule, any 900 glyphs ahead or behind, and a glyph of class
    // 9 on the other side, which no glyph is.
    for ([_]bool{ true, false }) |ahead| {
        var l: Table = .{};
        try l.u16s(a, &.{ 6, 0, 1, 8 });
        try l.u16s(a, &.{ 2, 14, 24, 32, 40, 1, 48 });
        try l.u16s(a, &cover_all);
        try l.u16s(a, &.{ 1, 1, 1, 0 });
        try l.u16s(a, &.{ 1, 1, 1, 0 });
        try l.u16s(a, &.{ 1, 1, 1, 0 });
        try l.u16s(a, &.{ 1, 4 });
        try l.u16s(a, &.{@as(u16, if (ahead) 1 else 900)});
        if (ahead) try l.u16s(a, &.{9}) else try l.repeat(a, 0, 900);
        try l.u16s(a, &.{1});
        try l.u16s(a, &.{@as(u16, if (ahead) 900 else 0)});
        if (ahead) try l.repeat(a, 0, 900);
        try l.u16s(a, &.{0});
        const gsub = try layoutTable(a, "liga", &.{l.bytes.items});
        const r = try run(try font(a, 1000, &.{.{ .tag = "GSUB", .data = gsub.bytes.items }}), &text, null);
        try testing.expectEqual(null, r.err);
        // About 500 glyphs for each of 1,000 positions.
        try testing.expect(r.spent > 40_000);
    }
}

test "subtables that cannot start at a glyph are paid for" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One lookup: 500 single substitutions of glyph 0, then one of every glyph by itself.
    const n = 500;
    var l: Table = .{};
    const first = 6 + 2 * (n + 1);
    try l.u16s(a, &.{ 1, 0, n + 1 });
    try l.repeat(a, first, n);
    try l.u16s(a, &.{first + 12});
    try l.u16s(a, &.{ 1, 6, 0, 1, 1, 0 });
    try l.u16s(a, &.{ 1, 6, 0 });
    try l.u16s(a, &cover_all);
    const gsub = try layoutTable(a, "liga", &.{l.bytes.items});
    const text: [100]u8 = @splat('a');
    const r = try run(try font(a, 1000, &.{.{ .tag = "GSUB", .data = gsub.bytes.items }}), &text, null);
    try testing.expectEqual(null, r.err);
    try testing.expect(r.spent >= text.len * n);
}

test "variation data read for advances and value records is paid for" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hvar: Table = .{};
    try hvar.u16s(a, &.{ 1, 0, 0, 20, 0, 0, 0, 0, 0, 0 });
    try variationStore(&hvar, a, 30000, 7);
    const advances = try run(try font(a, 1000, &.{.{ .tag = "HVAR", .data = hvar.bytes.items }}), "aaaaaaaaaa", null);
    try testing.expectEqual(507, advances.advance);
    try testing.expect(advances.spent > 10 * 30000 / 16);

    var gdef: Table = .{};
    try gdef.u16s(a, &.{ 1, 3, 0, 0, 0, 0, 0, 0, 18 });
    try variationStore(&gdef, a, 30000, 7);
    var l: Table = .{};
    try l.u16s(a, &.{ 1, 0, 1, 8 });
    // SinglePos: an advance of 0 with a VariationIndex table.
    try l.u16s(a, &.{ 1, 10, 0x0044, 0, 20 });
    try l.u16s(a, &cover_all);
    try l.u16s(a, &.{ 0, 0, 0x8000 });
    const gpos = try layoutTable(a, "kern", &.{l.bytes.items});
    const kerned = try run(try font(a, 1000, &.{ .{ .tag = "GDEF", .data = gdef.bytes.items }, .{ .tag = "GPOS", .data = gpos.bytes.items } }), "aaaaaaaaaa", null);
    try testing.expectEqual(507, kerned.advance);
    try testing.expect(kerned.spent > 10 * 30000 / 16);
}

test "conditions of feature variations share one allowance for the variation data they read" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var store: Table = .{};
    try variationStore(&store, a, 30000, 7);
    // 200 conditions that hold and read 30,000 regions each: more than the allowance.
    for ([_]u32{ 1, 200 }) |n| {
        var t: Table = .{};
        try t.u32s(a, &.{ 0x00010000, 1, 16, 16 + 2 + 4 * n + 8 });
        try t.u16s(a, &.{@intCast(n)});
        for (0..n) |_| try t.u32s(a, &.{2 + 4 * n});
        try t.u16s(a, &.{ 2, 1, 0, 0 });
        try t.u16s(a, &.{ 1, 0, 1, 0, 0, 12, 0xABCD });
        const got = shape.variations.substituteFeature(.{ .b = t.bytes.items }, 0, .{ .b = store.bytes.items }, &.{65536});
        if (n == 1) try testing.expectEqual(0xABCD, got.?.u16At(0)) else try testing.expectEqual(null, got);
    }
}

test "an advance past the range of a position saturates" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hvar: Table = .{};
    try hvar.u16s(a, &.{ 1, 0, 0, 20, 0, 0, 0, 0, 0, 0 });
    try variationStore(&hvar, a, 1, std.math.maxInt(i32));
    const bytes = try font(a, 16, &.{.{ .tag = "HVAR", .data = hvar.bytes.items }});
    try testing.expectEqual(std.math.maxInt(i32), (try run(bytes, "a", std.math.maxInt(i32))).advance);
    try testing.expectEqual(std.math.minInt(i32), (try run(bytes, "a", std.math.minInt(i32))).advance);
}

test "an extension lookup that mixes kinds of subtables is ignored, as in HarfBuzz" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Reverse chaining a to e, and b to c d e.
    var reverse: Table = .{};
    try reverse.u16s(a, &.{ 1, 8, 0, 8, 1, 12, 0, 0, 1, 5, 1, 1, 1 });
    var multiple: Table = .{};
    try multiple.u16s(a, &.{ 1, 2, 0, 8, 1, 8, 1, 14, 1, 1, 2, 3, 3, 4, 5 });
    for ([_][2][]const u8{ .{ reverse.bytes.items, multiple.bytes.items }, .{ multiple.bytes.items, reverse.bytes.items } }) |pair| {
        var l: Table = .{};
        try l.u16s(a, &.{ 7, 0, 2, 10, @intCast(10 + pair[0].len) });
        for (pair) |s| try l.bytes.appendSlice(a, s);
        const gsub = try layoutTable(a, "liga", &.{l.bytes.items});
        const r = try run(try font(a, 1000, &.{.{ .tag = "GSUB", .data = gsub.bytes.items }}), "abab", null);
        try testing.expectEqual(null, r.err);
        // libharfbuzz 15.2.0 leaves the text alone.
        try testing.expectEqualSlices(u32, &.{ 1, 2, 1, 2 }, r.glyphs[0..4]);
    }
}

test "a failed run still has widths: varied while the budget lasts, then the default instance's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hvar: Table = .{};
    try hvar.u16s(a, &.{ 1, 0, 0, 20, 0, 0, 0, 0, 0, 0 });
    try variationStore(&hvar, a, 300, 7);
    // A lookup that calls itself runs out of nesting, not of budget.
    var nested: Table = .{};
    try nested.u16s(a, &.{ 5, 0, 1, 8 });
    try nested.u16s(a, &.{ 3, 1, 1, 12, 0, 0 });
    try nested.u16s(a, &cover_all);
    // 10,000 rules a glyph, each wanting a glyph of class 9 before it.
    const rules = 10_000;
    var many: Table = .{};
    try many.u16s(a, &.{ 6, 0, 1, 8 });
    try many.u16s(a, &.{ 2, 14, 24, 24, 24, 1, 32 });
    try many.u16s(a, &cover_all);
    try many.u16s(a, &.{ 1, 1, 1, 0 });
    try many.u16s(a, &.{rules});
    try many.repeat(a, 2 + 2 * rules, rules);
    try many.u16s(a, &.{ 1, 9, 1, 0, 0 });
    const text: [100]u8 = @splat('a');
    for ([_][]const u8{ nested.bytes.items, many.bytes.items }, [_]i32{ 507, 500 }) |l, width| {
        const gsub = try layoutTable(a, "liga", &.{l});
        const r = try run(try font(a, 1000, &.{ .{ .tag = "GSUB", .data = gsub.bytes.items }, .{ .tag = "HVAR", .data = hvar.bytes.items } }), &text, null);
        try testing.expectEqual(error.TooComplex, r.err.?);
        try testing.expectEqual(width, r.advance);
    }
}

test "isolates that never close do not each search the rest of the paragraph" {
    // One look ahead per isolate would be 5 * 10^11 steps here: a failure is a test that hangs.
    const n = 1_000_000;
    const cps = try testing.allocator.alloc(u32, n);
    defer testing.allocator.free(cps);
    @memset(cps, 0x2068);
    cps[0] = 0x5D0;
    const levels = try testing.allocator.alloc(u8, n);
    defer testing.allocator.free(levels);
    try testing.expectEqual(0, try shape.bidi.resolve(testing.allocator, cps, .ltr, levels));
    try testing.expectEqual(1, levels[0]);
    try testing.expectEqual(0, levels[n - 1]);
}

test "vertical advances saturate too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var vhea: Table = .{};
    try vhea.u16s(a, &.{ 1, 0, 500, @bitCast(@as(i16, -500)) });
    try vhea.repeat(a, 0, 13);
    try vhea.u16s(a, &.{glyphs});
    var vmtx: Table = .{};
    for (0..glyphs) |_| try vmtx.u16s(a, &.{ 1000, 0 });
    var vvar: Table = .{};
    try vvar.u16s(a, &.{ 1, 0, 0, 24, 0, 0, 0, 0, 0, 0, 0, 0 });
    try variationStore(&vvar, a, 1, std.math.maxInt(i32));
    const bytes = try font(a, 16, &.{ .{ .tag = "VVAR", .data = vvar.bytes.items }, .{ .tag = "vhea", .data = vhea.bytes.items }, .{ .tag = "vmtx", .data = vmtx.bytes.items } });
    const face: shape.Face = try .init(bytes, 0);
    var f: shape.Font = .init(&face);
    try testing.expectEqual(-1000, f.vAdvance(1));
    f.coords = &.{65536};
    f.y_scale = std.math.maxInt(i32);
    try testing.expectEqual(std.math.minInt(i32), f.vAdvance(1));
}

test "text cannot grow without end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each lookup turns every glyph into 300. The limit for a short text is 65,536 glyphs, checked
    // when the arrays grow, which is by half.
    var l: Table = .{};
    try l.u16s(a, &.{ 2, 0, 1, 8 });
    try l.u16s(a, &.{ 1, 8, 1, 14 });
    try l.u16s(a, &.{ 1, 1, 1 });
    try l.u16s(a, &.{300});
    try l.repeat(a, 1, 300);
    const x = l.bytes.items;
    const gsub = try layoutTable(a, "liga", &.{ x, x, x });
    const r = try run(try font(a, 1000, &.{.{ .tag = "GSUB", .data = gsub.bytes.items }}), "a", null);
    try testing.expectEqual(error.TooComplex, r.err.?);
    try testing.expect(r.len >= 300 and r.len < 100_000);
}
