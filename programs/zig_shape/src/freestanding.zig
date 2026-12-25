//! Root for `zig build freestanding`: every public operation is called with runtime values from
//! an exported function, so its code is generated for freestanding targets and an OS call, libc
//! or `std.fs` use in the core fails the build.
const std = @import("std");
const shape = @import("zig_shape");

const Args = struct {
    gpa: std.mem.Allocator,
    cps: []const u32,
    levels: []u8,
    order: []u32,
    sink: usize,
};

export fn zig_shape_freestanding_unicode(ptr: *anyopaque) void {
    const a: *Args = @ptrCast(@alignCast(ptr));
    inline for (.{ shape.segment.Graphemes, shape.segment.Words, shape.segment.Lines, shape.script.Runs }) |Iterator| {
        var it: Iterator = .{ .text = a.cps };
        while (it.next()) |_| a.sink += 1;
    }
    a.sink += shape.bidi.paragraphEnd(a.cps, 0);
    a.sink += shape.bidi.resolve(a.gpa, a.cps, .auto_ltr, a.levels) catch 0;
    shape.bidi.visualOrder(a.levels, a.order);
    const runs = shape.bidi.visualRuns(a.gpa, a.levels) catch return;
    a.sink += runs.len + (shape.bidi.mirror(a.order[0]) orelse 0);
    a.gpa.free(runs);
}

const ShapeArgs = struct {
    gpa: std.mem.Allocator,
    font: []const u8,
    text: []const u32,
    script: shape.Script,
    direction: shape.Direction,
    language: []const u8,
    features: []const shape.Feature,
    settings: []const shape.variations.Setting,
    coords: []i32,
    sink: i64,
};

export fn zig_shape_freestanding_shape(ptr: *anyopaque) void {
    const a: *ShapeArgs = @ptrCast(@alignCast(ptr));
    var items = shape.paragraph.itemize(a.gpa, a.text, .auto_ltr) catch return;
    shape.paragraph.Items.toVisual(items.items);
    items.deinit(a.gpa);
    const face = shape.Face.init(a.font, 0) catch return;
    var font: shape.Font = .init(&face);
    font.coords = shape.variations.normalize(face.table(shape.tag("fvar")), face.table(shape.tag("avar")), a.settings, a.coords);
    var plan = shape.Plan.init(a.gpa, &face, .{ .script = a.script, .direction = a.direction, .language = a.language }, a.features, font.coords) catch return;
    defer plan.deinit();
    var b: shape.Buffer = .init(a.gpa);
    defer b.deinit();
    for (a.text, 0..) |cp, i| b.add(cp, @intCast(i)) catch return;
    b.setContext(a.text, 0, a.text.len);
    shape.shape(&plan, &font, &b) catch {};
    for (b.text(), b.positions()) |g, p| a.sink +%= @as(i64, g.glyph) + p.x_advance;
}
